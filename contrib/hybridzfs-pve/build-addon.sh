#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Build the hybridzfs-pve package: build-addon.sh OUTPUT_DIR
set -euo pipefail
SRC=$(dirname "$(realpath "$0")")/addon; OUT=$(realpath -m "$1")
W=$(mktemp -d /var/tmp/hzfs.XXXXXX)
mkdir -p "$OUT"
cp -r "$SRC" "$W/hybridzfs-pve"
chmod -x "$W"/hybridzfs-pve/debian/install
(cd "$W/hybridzfs-pve" && dpkg-buildpackage -b -us -uc)
mv "$W"/*.deb "$OUT/"
rm -rf "$W"
