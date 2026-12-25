#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Build HybridZFS Debian packages (DKMS + userland) from the fork's working
# tree.  Uses tools extracted into the private scratch prefix; installs
# nothing on this host.
set -euo pipefail
S=/home/t3/HybridZFS-Lab/scratch
SRC=/home/t3/HybridZFS-Lab/zfs
REL=${REL:-1hybridzfs1}
W=$S/pkg/work
OUT=$S/pkg/out
source "$S/env"
rm -rf "$W" "$OUT"
mkdir -p "$W" "$OUT"
# Working-tree export (git archive would omit uncommitted edits).
git -C "$SRC" ls-files -z --cached --others --exclude-standard |
    (cd "$SRC" && tar --null --no-recursion -T - -cf -) | tar -xf - -C "$W"
mkdir -p "$W/zfs"
(cd "$W" && find . -mindepth 1 -maxdepth 1 ! -name zfs -exec mv {} zfs/ \;)
cd "$W/zfs"
sed -i "s/^Release:.*/Release:       $REL/" META
GITREV="$(git -C "$SRC" describe --always --dirty 2>/dev/null || echo unknown)"
echo "#define	ZFS_META_GITREV \"hybridzfs-$GITREV\"" >include/zfs_gitrev.h
./autogen.sh >"$OUT/autogen.log" 2>&1
./configure --with-config=user >"$OUT/configure.log" 2>&1
cp -r contrib/debian debian
chmod +x debian/rules
# Tools live in the private prefix, not /usr: point the steps that
# hardcode /usr/share paths at it (packaging copy only).
# pyzfs HTML docs: sphinx from the prefix does not run here; ship a stub.
python3 - <<'PY'
p = "debian/rules"
s = open(p).read()
i = s.index("\thttp_proxy='127.0.0.1:9' sphinx-build")
j = s.index("\n", i)
d = "debian/openzfs-pyzfs-doc/usr/share/doc/openzfs-pyzfs-doc/html"
s = s[:i] + "\tmkdir -p " + d + " && echo 'See contrib/pyzfs in the source.' >" + d + "/README" + s[j:]
open(p, "w").write(s)
PY
cat >>debian/rules <<RULES

override_dh_update_autotools_config:
	cp -f $U/share/misc/config.guess $U/share/misc/config.sub config/

override_dh_sphinxdoc:
	true
RULES
export PERL5LIB="$U/share/perl5${PERL5LIB:+:$PERL5LIB}"
export DH_AUTOSCRIPTDIR="$U/share/debhelper/autoscripts"
export PYTHONPATH="$U/share/dh-python:$U/lib/python3/dist-packages"
export DEB_BUILD_OPTIONS="parallel=2 nocheck"
export DEB_CPPFLAGS_APPEND="$CPPFLAGS" DEB_LDFLAGS_APPEND="$LDFLAGS"
dpkg-buildpackage -b -rfakeroot -us -uc -d >"$OUT/dpkg-buildpackage.log" 2>&1
mv ../*.deb ../*.buildinfo ../*.changes "$OUT/" 2>/dev/null || :
# Check that the DKMS source tree builds the modules (against the lab's
# kernel headers; the target machine's DKMS builds for its own kernel).
T=$S/pkg/dkmstest
rm -rf "$T"
mkdir -p "$T"
dpkg-deb -x "$OUT"/openzfs-zfs-dkms_*_all.deb "$T"
(cd "$T"/usr/src/zfs-* &&
    ./configure --with-config=kernel --with-linux="${H%-amd64}-common" \
	--with-linux-obj="$H" &&
    make -j2) >"$OUT/dkms-build-check.log" 2>&1
ls "$T"/usr/src/zfs-*/module/zfs.ko "$T"/usr/src/zfs-*/module/spl.ko
(cd "$OUT" && sha256sum ./*.deb >SHA256SUMS)
ls -la "$OUT"
