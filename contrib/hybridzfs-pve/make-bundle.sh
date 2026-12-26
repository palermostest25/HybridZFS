#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Assemble the installer: make-bundle.sh ZFS_DEBS_DIR ADDON_DEBS_DIR OUTPUT_DIR
set -euo pipefail
here=$(dirname "$(realpath "$0")")
zfs=$1; addon=$2; out=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/debs" "$out"
for deb in "$zfs"/*.deb "$addon"/*.deb; do
	case "$(basename "$deb")" in
	*-dbgsym_* | pyzfs-doc_* | zfs-test_*) continue ;;
	esac
	cp "$deb" "$work/debs/"
done
zv=$(dpkg-deb -f "$work"/debs/zfsutils-linux_*.deb Version)
av=$(dpkg-deb -f "$work"/debs/hybridzfs-pve_*.deb Version)
bundle="${zv%-*}-$av"
tar -C "$work" --sort=name --owner=0 --group=0 --mode=a+rX -cf "$work/payload.tar" debs
sha=$(sha256sum <"$work/payload.tar" | cut -d' ' -f1)
run="$out/hybridzfs-pve-$bundle.run"
sed -e "s/@BUNDLE@/$bundle/" -e "s/@SHA256@/$sha/" "$here/installer.sh" >"$run"
cat "$work/payload.tar" >>"$run"
chmod 755 "$run"
echo "$run"
