#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
#
# HybridZFS installer for Proxmox VE 9.  The packages come from the HybridZFS
# repository (install.sh), or are appended to this script (.run).
#
#   bash hybridzfs.sh               install or update
#   bash hybridzfs.sh --check       only look, change nothing
#   bash hybridzfs.sh --uninstall   go back to Proxmox's ZFS
#
# --yes answers the confirmation.

set -uo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8
export DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none

BUNDLE='@BUNDLE@'
PAYLOAD_SHA='@SHA256@'	# empty: use the repository
SITE=${HYBRIDZFS_SITE:-https://palermostest25.github.io/HybridZFS}
LOG=/var/log/hybridzfs-install.log
WORK=/var/cache/hybridzfs
MODE=install
YES=0

if [ -t 1 ]; then
	B=$'\e[1m' R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' N=$'\e[0m'
else
	B='' R='' G='' Y='' N=''
fi
step() { echo; echo "$B==> $*$N"; }
ok() { echo "  ${G}ok$N    $*"; }
warn() { echo "  ${Y}note$N  $*"; }
die() { echo; echo "${R}Stopped:$N $*" >&2; exit 1; }

usage() { sed -n '4,13s/^# \{0,1\}//p' "$0"; exit "${1:-0}"; }

for arg in "$@"; do
	case "$arg" in
	--check) MODE=check ;;
	--uninstall) MODE=uninstall ;;
	-y | --yes) YES=1 ;;
	-h | --help) usage ;;
	*) echo "unknown option: $arg" >&2; usage 1 ;;
	esac
done

confirm() {
	[ "$YES" = 1 ] && return
	[ -t 0 ] || die "no terminal to ask on; add --yes to go ahead"
	local answer
	read -r -p "$1 [y/N] " answer
	[[ "$answer" =~ ^[Yy] ]] || die "nothing was changed"
}

apt_get() {
	apt-get -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef \
	    -o Dpkg::Options::=--force-confold "$@"
}

secure_boot() {
	local var
	for var in /sys/firmware/efi/efivars/SecureBoot-*; do
		[ -e "$var" ] || return 1
		[ "$(od -An -t u1 -j 4 -N 1 "$var" | tr -d ' ')" = 1 ]
		return
	done
}

# The installed packages that Proxmox VE has a version of, too.
zfs_packages() {
	dpkg-query -W -f '${db:Status-Abbrev}${Package}\n' libnvpair3linux \
	    libpam-zfs libzfs7linux libzfsbootenv1linux libzfslinux-dev \
	    libzpool7linux python3-pyzfs zfs-dracut zfs-initramfs zfs-test \
	    zfs-zed zfsutils-linux 2>/dev/null | sed -n 's/^ii //p'
}

pools_with_anyraid() {
	zpool list -Ho name 2>/dev/null | while read -r pool; do
		zpool get -Ho property,value all "$pool" 2>/dev/null |
		    awk -v p="$pool" \
		    '$1 ~ /^feature@any(raid|mirror)/ && $2 == "active" { print p; exit }'
	done
}

preflight() {
	step "Checking this system"
	[ "$(id -u)" = 0 ] || die "run this as root"
	[ "$(dpkg --print-architecture)" = amd64 ] || die "only x86-64 is supported"
	command -v pveversion >/dev/null || die "this is not a Proxmox VE node"
	local pve
	pve=$(dpkg-query -W -f '${Version}' pve-manager)
	case "$pve" in
	9.*) ok "Proxmox VE $pve" ;;
	*) die "Proxmox VE 9 is needed, this is $pve" ;;
	esac
	case "$(uname -r)" in
	*-pve) ok "kernel $(uname -r)" ;;
	*) die "boot a Proxmox kernel first, this is $(uname -r)" ;;
	esac
	[ "$MODE" = uninstall ] && return

	if secure_boot; then
		die "Secure Boot is on, so the kernel would refuse the module.
Turn Secure Boot off in the BIOS setup, then run this again."
	fi
	ok "Secure Boot is off"
	local free mem
	free=$(df --output=avail -BM / | tail -1 | tr -dc 0-9)
	[ "$free" -ge 2048 ] || die "2 GB of free space on / is needed, there are $free MB"
	ok "$((free / 1024)) GB free on /"
	mem=$(awk '/^MemTotal/ { print int($2 / 1024) }' /proc/meminfo)
	if [ "$mem" -lt 3500 ]; then
		warn "only $mem MB of memory; 4 GB or more is recommended"
	else
		ok "$mem MB of memory"
	fi
	if [ "$(dpkg-query -W -f '${db:Status-Abbrev}' zfs-dkms 2>/dev/null)" = "ii " ]; then
		die "the package zfs-dkms is installed; remove it first"
	fi
	local installed
	installed=$(dpkg-query -W -f '${Version}' hybridzfs-dkms 2>/dev/null) || :
	if [ -n "$installed" ]; then
		ok "HybridZFS $installed is installed, this updates it"
	fi
	if [ "$(dpkg --audit)" ]; then
		warn "a package installation was interrupted; it is finished first"
	fi
}

# A fresh Proxmox VE points at the enterprise repository, which answers only
# with a subscription.  Switch to the free one in that case.
repositories() {
	if [ "$(dpkg --audit)" ]; then
		step "Finishing an interrupted package installation"
		dpkg --force-confdef --force-confold --configure -a ||
		    apt_get -y -f install || die "that failed, see $LOG"
	fi
	step "Checking package repositories"
	local dir=/etc/apt/sources.list.d
	# With pipefail, "command | grep -q" fails at random: grep stops reading at
	# the first match, and the command dies of SIGPIPE.  Hence the $(...).
	if [ -n "$(pvesubscription get 2>/dev/null | grep '^status: *active')" ]; then
		ok "subscription active, repositories left alone"
	else
		local file
		for file in "$dir"/*.sources; do
			grep -qs '^[^#]*enterprise\.proxmox\.com' "$file" || continue
			grep -qsi '^Enabled: *\(no\|false\)' "$file" && continue
			# one file can hold several entries; only switch off
			# those that use the enterprise server
			cp -a "$file" "$file.hybridzfs-save"
			awk 'BEGIN { RS = ""; ORS = "\n\n" }
			    /enterprise\.proxmox\.com/ {
				sub(/\n*Enabled:[^\n]*/, ""); $0 = $0 "\nEnabled: no" }
			    { print }' "$file.hybridzfs-save" >"$file"
			rm -f "$file.hybridzfs-save"
			ok "no subscription: disabled $(basename "$file")"
		done
		for file in /etc/apt/sources.list "$dir"/*.list; do
			[ -e "$file" ] || continue
			sed -i 's@^\( *deb .*enterprise\.proxmox\.com\)@# \1@' "$file"
		done
		if ! grep -rqsE '^[^#]*pve-(no-subscription|test)' \
		    /etc/apt/sources.list "$dir"; then
			cat >"$dir/proxmox.sources" <<-EOF
				Types: deb
				URIs: http://download.proxmox.com/debian/pve
				Suites: trixie
				Components: pve-no-subscription
				Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
			EOF
			ok "added the Proxmox no-subscription repository"
		fi
	fi
	apt_get update || die "apt-get update failed; is the network up?"
	ok "package lists are current"
}

add_repository() {
	step "Adding the HybridZFS repository"
	local keyring=/usr/share/keyrings/hybridzfs-archive-keyring.gpg
	sed '1,/^__KEYRING__$/d' "$SELF" | base64 -d >"$keyring.new" &&
	    [ -s "$keyring.new" ] || die "this file is damaged; download it again"
	mv "$keyring.new" "$keyring"
	chmod 644 "$keyring"
	# hybridzfs-dkms brings this file as well, but the first installation
	# has to prefer this build already
	cat >/etc/apt/preferences.d/hybridzfs.pref <<-'EOF'
@PREF@
	EOF
	cat >/etc/apt/sources.list.d/hybridzfs.sources <<-EOF
		Types: deb
		URIs: $SITE/apt
		Suites: trixie
		Components: main
		Signed-By: $keyring
	EOF
	apt_get update || die "apt-get update failed; is the network up?"
	[ -n "$(apt-cache madison hybridzfs-pve)" ] ||
	    die "the repository at $SITE has no packages"
	ok "updates will come with the other updates of this node"
}

unpack() {
	step "Unpacking"
	local line
	rm -rf "$WORK"
	mkdir -p "$WORK"
	line=$(awk '/^__PAYLOAD__$/ { print NR + 1; exit }' "$SELF")
	tail -n +"$line" "$SELF" >"$WORK/payload.tar"
	[ "$(sha256sum <"$WORK/payload.tar" | cut -d' ' -f1)" = "$PAYLOAD_SHA" ] ||
	    die "this file is damaged; copy or download it again"
	tar -C "$WORK" -xf "$WORK/payload.tar" || die "unpacking failed"
	rm "$WORK/payload.tar"
	ok "HybridZFS $BUNDLE"
}

# The kernels that hybridzfs-modules has a module for.
module_kernels() {
	local deb
	deb=$(find "$WORK/debs" -name 'hybridzfs-modules_*.deb' 2>/dev/null | head -1)
	if [ -n "$deb" ]; then
		dpkg-deb -f "$deb" Provides
	else
		apt-cache show --no-all-versions hybridzfs-modules 2>/dev/null |
		    sed -n 's/^Provides: //p'
	fi | tr ',' '\n' | sed -n 's/^ *hybridzfs-module-\([^ ]*\).*/\1/p' | sort -V
}

install_packages() {
	local running newest loaded debs=() deb name kernel='' series
	running=$(uname -r)
	step "Checking the kernel"
	newest=$(for deb in /boot/vmlinuz-*-pve; do echo "${deb#/boot/vmlinuz-}"; done |
	    sort -V | tail -1)
	if [ -n "$(module_kernels | grep -xF -- "$newest")" ]; then
		ok "there is a module for kernel $newest"
	else
		series=$(apt-cache depends proxmox-default-kernel 2>/dev/null |
		    sed -n 's/.*Depends: proxmox-kernel-\([0-9.]*\)$/\1/p' | head -1)
		for name in $(module_kernels); do
			case "$name" in "$series".*) ;; *) continue ;; esac
			apt-cache show "proxmox-kernel-$name-signed" >/dev/null 2>&1 &&
			    kernel=$name
		done
		[ -n "$kernel" ] || die "there is no module for kernel $newest yet.
Nothing was installed.  Try again in a few hours."
		ok "kernel $newest has no module; kernel $kernel is installed as well"
	fi

	step "Installing HybridZFS"
	[ -n "$kernel" ] && debs+=("proxmox-kernel-$kernel-signed")
	if [ -z "$PAYLOAD_SHA" ]; then
		debs+=(hybridzfs-pve)
		for name in $(zfs_packages); do
			debs+=("$name")
		done
	fi
	for deb in "$WORK"/debs/*.deb; do
		[ -e "$deb" ] || continue
		name=$(dpkg-deb -f "$deb" Package)
		case "$name" in
		libpam-zfs | zfs-dracut | libzfslinux-dev | zfs-test | python3-pyzfs)
			# only when already there, to stay in step
			[ "$(dpkg-query -W -f '${db:Status-Abbrev}' "$name" \
			    2>/dev/null)" = "ii " ] || continue ;;
		esac
		debs+=("$deb")
	done
	apt_get -y --no-install-recommends --allow-downgrades install "${debs[@]}" ||
	    die "the installation failed, see $LOG"
	/usr/libexec/hybridzfs/kernel-sync

	step "Checking the result"
	newest=$(tail -1 /var/lib/hybridzfs/kernel-status)
	if ! grep -q ' ready$' /var/lib/hybridzfs/kernel-status; then
		cat /var/lib/hybridzfs/kernel-status
		die "no kernel got the module.  The node still boots with Proxmox's own
ZFS.  Please keep $LOG."
	fi
	while read -r name deb; do
		if [ "$deb" = ready ]; then
			ok "module ready for kernel $name"
		else
			warn "kernel $name: $deb"
		fi
	done </var/lib/hybridzfs/kernel-status
	case "$newest" in
	*" ready") ;;
	*) warn "the newest kernel is not ready, so the last good one stays selected" ;;
	esac
	if systemctl is-active --quiet smbd; then
		ok "SMB service is running"
	else
		warn "the SMB service is not running, see: journalctl -u smbd"
	fi
	if [ -n "$(dpkg --verify pve-manager proxmox-widget-toolkit \
	    libpve-storage-perl | grep -v ' c /')" ]; then
		warn "files of Proxmox packages were changed by something else on this node"
	fi
	rm -rf "$WORK"

	echo
	BUNDLE=$(dpkg-query -W -f '${Version}' hybridzfs-pve)
	loaded=$(cat /sys/module/zfs/version 2>/dev/null)
	if [[ "$loaded" == *+hybrid* ]] &&
	    [ "$loaded" = "$(modinfo -k "$running" -F version zfs 2>/dev/null)" ]; then
		echo "${G}${B}HybridZFS $BUNDLE is installed and active.$N"
	else
		echo "${G}${B}HybridZFS $BUNDLE is installed. Reboot to activate it.$N"
	fi
	cat <<-EOF

	Then reload the web interface (Ctrl+Shift+R) and open the node:
	  Disks > ZFS     create a pool: choose one of the "Mixed sizes" levels
	  File Shares     share folders over SMB and NFS

	Do not run "zpool upgrade" on the pool Proxmox VE boots from.
	EOF
}

uninstall() {
	local pools packages=() name
	pools=$(pools_with_anyraid | paste -sd' ')
	if [ -n "$pools" ]; then
		die "these pools have mixed-size vdevs that only HybridZFS can read: $pools
Move the data elsewhere and destroy or export them first."
	fi
	confirm "Remove HybridZFS and its file shares (the files are kept)?"
	step "Going back to the ZFS packages of Proxmox VE"
	if [ "$(dpkg --audit)" ]; then
		dpkg --force-confdef --force-confold --configure -a || :
	fi
	rm -f /etc/apt/preferences.d/hybridzfs.pref
	apt_get update || die "apt-get update failed; is the network up?"
	for name in $(zfs_packages); do
		local version
		version=$(apt-cache madison "$name" |
		    awk '$3 !~ /hybrid/ { print $3; exit }')
		[ -n "$version" ] || die "no version of $name in the repositories"
		packages+=("$name=$version")
	done
	apt_get -y --allow-downgrades --no-install-recommends install \
	    "${packages[@]}" hybridzfs-pve- hybridzfs-dkms- ||
	    die "going back failed, see $LOG"
	apt_get -y purge hybridzfs-dkms || :
	if dpkg-query -W hybridzfs-modules >/dev/null 2>&1; then
		apt_get -y purge hybridzfs-modules || :
	fi
	update-initramfs -u -k all || die "updating the initramfs failed"
	echo
	echo "${G}${B}Done. Reboot to load the ZFS module of Proxmox VE.$N"
	echo "Samba and NFS stay installed; the list of shares is kept in /etc/hybridzfs."
}

main() {
	preflight
	case "$MODE" in
	check)
		echo
		echo "${G}This node can run HybridZFS $BUNDLE. Nothing was changed.$N" ;;
	uninstall)
		uninstall ;;
	install)
		echo
		cat <<-EOF
		This installs HybridZFS $BUNDLE:
		  - replaces the ZFS packages of this node with the HybridZFS build
		  - adds its kernel module, and a newer Proxmox kernel if needed
		  - adds mixed-size pools, SMB and NFS shares to the web interface
		  - installs Samba and the NFS server

		${Y}HybridZFS is experimental. Use it for data you have elsewhere.$N
		EOF
		confirm "Continue?"
		repositories
		if [ -n "$PAYLOAD_SHA" ]; then unpack; else add_repository; fi
		install_packages ;;
	esac
}

SELF=$(realpath "$0")
if [ "$MODE" = check ]; then
	main
else
	[ "$(id -u)" = 0 ] || die "run this as root"
	# Keep going when the connection drops, and keep a log.
	trap '' HUP
	main 2>&1 | tee -a -p "$LOG"
	exit "${PIPESTATUS[0]}"
fi
exit 0
__PAYLOAD__
