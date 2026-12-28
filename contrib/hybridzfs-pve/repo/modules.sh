#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Build the hybridzfs-modules package for the kernels that Proxmox VE ships.
# Run as root in a disposable debian:trixie container:
#   modules.sh RELEASES_DIR OUTPUT_DIR
#
# RELEASES_DIR has one directory per HybridZFS release.  The source is the
# newest hybridzfs-dkms there.  Modules that the newest hybridzfs-modules for
# that source has are taken over, so usually only one kernel is built.  Each
# new module has to pass module-test.sh on its own kernel.
#
# OUTPUT_DIR gets the package, if it is needed, and a file "status":
#   ok ... | new VERSION | current VERSION | problem ...
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
here=$(dirname "$(realpath "$0")")
in=$(realpath "$1"); out=$(realpath -m "$2")
DEFAULT_KERNELS=${DEFAULT_KERNELS:-12}	# of the default series
NEWER_KERNELS=${NEWER_KERNELS:-3}	# of the newest opt-in series
work=$(mktemp -d /var/tmp/hzfs-modules.XXXXXX)
mkdir -p "$out"
status=$out/status
: >"$status"
note() { echo "RESULT $*"; echo "$*" >>"$status"; }
die() { note "problem $*"; exit 1; }
quiet() { "$@" >"$work/log" 2>&1 || { tail -n 60 "$work/log"; return 1; }; }

quiet apt-get update -q && quiet apt-get install -y -q ca-certificates curl xz-utils ||
    die "the Debian packages are not available"
curl -fsSL --retry 5 https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg \
    -o /usr/share/keyrings/proxmox-archive-keyring.gpg || die "no Proxmox key"
cat >/etc/apt/sources.list.d/pve.sources <<'EOS'
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOS
quiet apt-get -o Acquire::Retries=5 -o APT::Update::Error-Mode=any update -q ||
    die "the Proxmox packages are not available"

pve=$(apt-cache madison pve-manager | awk '{ print $3; exit }')
max=$(cat "$here/../addon/pve-supported")
[ -n "$pve" ] || die "no pve-manager in the Proxmox repository"
if [ "$(printf '%s\n' "$max" "$(echo "$pve" | cut -d. -f1,2)" | sort -V | tail -1)" = "$max" ]; then
	note "ok pve-manager $pve is supported (up to $max)"
else
	note "problem pve-manager $pve is newer than the supported $max"
fi

# newest FIELD-VERSION of a package among the releases: prints the file
newest_deb() {
	local deb
	for deb in "$in"/*/"$1"_*.deb; do
		[ -e "$deb" ] && echo "$(dpkg-deb -f "$deb" Version) $deb"
	done | sort -V | tail -1 | cut -d' ' -f2-
}
for rel in "$in"/*/; do
	(cd "$rel" && sha256sum --quiet --check --ignore-missing SHA256SUMS) ||
	    die "damaged release $rel"
done
dkms_deb=$(newest_deb hybridzfs-dkms)
[ -n "$dkms_deb" ] || die "no release has hybridzfs-dkms"
pkgver=$(dpkg-deb -f "$dkms_deb" Version)
ver=${pkgver%-*}
dpkg-deb -x "$dkms_deb" "$work/dkms"
if [ ! -x "$work/dkms/etc/kernel/postinst.d/hybridzfs" ]; then
	note "ok ZFS $pkgver does not use prebuilt modules"
	exit 0
fi

default=$(apt-cache depends proxmox-default-kernel |
    sed -n 's/.*Depends: proxmox-kernel-\([0-9.]*\)$/\1/p' | head -1)
[ -n "$default" ] || die "the default kernel series is unknown"
all=$(apt-cache pkgnames proxmox-kernel- |
    sed -n 's/^proxmox-kernel-\([0-9.]*-[0-9]*-pve\)-signed$/\1/p' | sort -V)
top=$(echo "$all" | tail -1 | cut -d. -f1,2)
want=$(echo "$all" | awk -v p="$default." 'index($0, p) == 1' | tail -n "$DEFAULT_KERNELS")
[ -n "$want" ] || die "no kernels of the series $default"
if [ "$top" != "$default" ] &&
    [ "$(printf '%s\n' "$top" "$default" | sort -V | tail -1)" = "$top" ]; then
	want+=$'\n'$(echo "$all" | awk -v p="$top." 'index($0, p) == 1' |
	    tail -n "$NEWER_KERNELS")
fi
newest_default=$(echo "$want" | awk -v p="$default." 'index($0, p) == 1' | tail -1)

old=$(newest_deb hybridzfs-modules)
mkdir -p "$work/old/usr/lib/hybridzfs" "$work/mod"
: >"$work/old/usr/lib/hybridzfs/kernels"
if [ -n "$old" ] && [[ "$(dpkg-deb -f "$old" Version)" == "$pkgver"+* ]]; then
	dpkg-deb -x "$old" "$work/old"
	tar -C "$work/mod" -xJf "$work/old/usr/lib/hybridzfs/modules.tar.xz" ||
	    die "$old is damaged"
else
	old=
fi
missing=$(echo "$want" | grep -vxFf "$work/old/usr/lib/hybridzfs/kernels")
if [ -z "$missing" ]; then
	note "current $(dpkg-deb -f "$old" Version)"
	exit 0
fi
# the newest default kernel first: it matters most
missing=$({ echo "$missing" | grep -F "$default." | sort -rV
    echo "$missing" | grep -vF "$default." | sort -rV; } | sed '/^$/d')
echo "to build:" $missing

quiet apt-get satisfy -y -q --no-install-recommends "dkms, gcc, make, libc6-dev,
    libdw1t64, libelf1t64, kmod, xz-utils, cpio, busybox-static, zstd,
    qemu-system-x86, libblkid1, libssl3t64, libtirpc3t64, libudev1, libuuid1,
    zlib1g" || die "the build tools do not install"
cp -a "$work/dkms/usr/src/zfs-$ver" /usr/src/ || die "no source in $dkms_deb"
quiet dkms add -m zfs -v "$ver" || die "dkms add"
for deb in "$(dirname "$dkms_deb")"/*.deb; do
	case "$(basename "$deb")" in
	zfsutils-linux_* | lib*linux_*) dpkg-deb -x "$deb" "$work/tools" ;;
	esac
done

build() {
	local k=$1 mod=$work/mod/$1
	quiet apt-get install -y -q --no-install-recommends "proxmox-headers-$k" ||
	    return 1
	if ! dkms build -m zfs -v "$ver" -k "$k" >"$work/log" 2>&1; then
		tail -n 20 "$work/log"
		grep -hiE -A3 'error' "/var/lib/dkms/zfs/$ver/build/make.log" | head -n 60
		return 1
	fi
	mkdir "$mod" || return 1
	cp "/var/lib/dkms/zfs/$ver/$k/x86_64/module/"{spl,zfs}.ko "$mod/" || return 1
	chmod 644 "$mod"/*.ko
	[ "$(modinfo -F version "$mod/zfs.ko")" = "$pkgver" ] || return 1
	[[ "$(modinfo -F vermagic "$mod/zfs.ko")" == "$k "* ]] || return 1
	(cd "$work" && quiet apt-get download "proxmox-kernel-$k-signed") || return 1
	dpkg-deb --fsys-tarfile "$work/proxmox-kernel-$k-signed"_*.deb |
	    tar -C "$work" --transform "s,.*/,," -xf - "./boot/vmlinuz-$k" || return 1
	"$here/module-test.sh" "$work/vmlinuz-$k" "$mod" "$work/tools"
}
built=0
failed=0
for k in $missing; do
	if [ "$built" = 0 ] && [ "$failed" = 2 ]; then
		note "problem stopped after two failures"
		break
	fi
	echo "=== $k"
	if build "$k"; then
		note "ok ZFS $pkgver works with kernel $k"
		built=$((built + 1))
	else
		note "problem ZFS $pkgver does not work with kernel $k"
		failed=$((failed + 1))
		rm -rf "$work/mod/$k"
	fi
	# room on the disk
	rm -rf "$work"/vmlinuz-* "$work"/proxmox-kernel-*.deb "/var/lib/dkms/zfs/$ver/$k"
	apt-get purge -y -q "proxmox-headers-$k" >/dev/null 2>&1
	apt-get clean
done
if [ "$built" = 0 ]; then
	[ -n "$old" ] || exit 1
	note "current $(dpkg-deb -f "$old" Version)"
	exit 0
fi

# Drop what is no longer wanted, but only when the newest default kernel is in.
if [ -d "$work/mod/$newest_default" ]; then
	for dir in "$work"/mod/*/; do
		k=$(basename "$dir")
		grep -qxF -- "$k" <<<"$want" || rm -rf "$dir"
	done
fi
kernels=$(ls "$work/mod" | sort -V)
version=$pkgver+k$(date -u +%Y%m%d%H%M)
pkg=$work/pkg
mkdir -p "$pkg/DEBIAN" "$pkg/usr/lib/hybridzfs" "$pkg/usr/share/doc/hybridzfs-modules"
echo "$kernels" >"$pkg/usr/lib/hybridzfs/kernels"
# in version order, so that similar files are near each other
(cd "$work/mod" && tar --owner=0 --group=0 --numeric-owner --mode=u=rwX,go=rX \
    -cf - $kernels) | xz -T1 --lzma2=preset=6,dict=64MiB \
    >"$pkg/usr/lib/hybridzfs/modules.tar.xz" || die "packing failed"
cp "$work/dkms/usr/share/doc/hybridzfs-dkms/copyright" \
    "$pkg/usr/share/doc/hybridzfs-modules/" || die "no copyright file"
cat >"$pkg/DEBIAN/control" <<EOC
Package: hybridzfs-modules
Source: zfs-linux ($pkgver)
Version: $version
Architecture: amd64
Maintainer: HybridZFS <117061771+palermostest25@users.noreply.github.com>
Installed-Size: $(du -sk "$pkg/usr" | cut -f1)
Section: contrib/kernel
Priority: optional
Homepage: https://github.com/palermostest25/HybridZFS
Breaks: hybridzfs-dkms (<< $pkgver)
Provides: $(echo "$kernels" | sed 's/^/hybridzfs-module-/' | paste -sd, | sed 's/,/, /g')
Description: prebuilt HybridZFS modules for Proxmox VE kernels
 The ZFS kernel modules of HybridZFS, compiled for the kernels that
 Proxmox VE ships.  hybridzfs-dkms puts them in place.
EOC
(cd "$pkg" && find usr -type f -print0 | xargs -0 md5sum >DEBIAN/md5sums)
chmod -R u=rwX,go=rX "$pkg"
dpkg-deb --root-owner-group -Znone -b "$pkg" "$out/hybridzfs-modules_${version}_amd64.deb" ||
    die "packing failed"
(cd "$out" && sha256sum ./*.deb | sed 's, \./, ,' >SHA256SUMS)
note "new $version"
rm -rf "$work"
exit 0
