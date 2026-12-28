#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Build the Proxmox-named ZFS packages.  Run as root in a trixie chroot with
# the build dependencies: build-zfs.sh SOURCE_TREE OUTPUT_DIR
set -euo pipefail
SRC=$(realpath "$1"); OUT=$(realpath -m "$2")
W=$(mktemp -d /var/tmp/hzfs.XXXXXX)
mkdir -p "$W/zfs" "$OUT"
git config --global --add safe.directory "$SRC"
git -C "$SRC" ls-files -z --cached --others --exclude-standard |
    tar -C "$SRC" --null --no-recursion -T - -cf - | tar -C "$W/zfs" -xf -
cp -r "$SRC/contrib/hybridzfs-pve/zfs/debian" "$W/zfs/debian"
cp "$SRC"/contrib/hybridzfs-pve/zfs/{kernel-sync,hybridzfs-kernel-sync.service,hybridzfs.pref} "$W/zfs/"
mkdir "$W/zfs/kernel-hook"
cp "$SRC/contrib/hybridzfs-pve/zfs/kernel-hook" "$W/zfs/kernel-hook/hybridzfs"
sed -i 's@^\.\./@@' "$W/zfs/debian/hybridzfs-dkms.install"
cd "$W/zfs"
DEB_BUILD_OPTIONS="parallel=$(nproc) ${DEB_BUILD_OPTIONS:-}" \
    dpkg-buildpackage -b -us -uc
mv "$W"/*.deb "$W"/*.buildinfo "$OUT/"
rm -rf "$W"
