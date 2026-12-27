#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Run in a disposable debian:trixie container: compare the published
# HybridZFS with what Proxmox VE ships now.
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -q >/dev/null && apt-get install -y -q ca-certificates curl >/dev/null || exit 1
curl -fsSL https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg \
    -o /usr/share/keyrings/proxmox-archive-keyring.gpg || exit 1
cat >/etc/apt/sources.list.d/pve.sources <<'EOS'
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOS
cp /src/addon/hybridzfs-archive-keyring.gpg /usr/share/keyrings/
cp /src/addon/hybridzfs.sources /etc/apt/sources.list.d/
apt-get update -q || exit 1

rc=0
pve=$(apt-cache madison pve-manager | awk '{ print $3; exit }')
[ -n "$pve" ] || exit 1
max=$(cat /src/addon/pve-supported)
series=$(echo "$pve" | cut -d. -f1,2)
if [ "$(printf '%s\n' "$max" "$series" | sort -V | tail -1)" = "$max" ]; then
	echo "RESULT ok: pve-manager $pve is supported (up to $max)"
else
	echo "RESULT pve-manager $pve is newer than the supported $max"
	rc=1
fi

cd /tmp && apt-get download hybridzfs-dkms && dpkg-deb -x hybridzfs-dkms_*.deb x || exit 1
apt-get satisfy -y -q --no-install-recommends \
    "$(dpkg-deb -f hybridzfs-dkms_*.deb Depends), libdw1t64, libelf1t64" >/tmp/log 2>&1 ||
    { cat /tmp/log; exit 1; }
cp -a x/usr/src/zfs-* /usr/src/
ver=$(basename /usr/src/zfs-*+hybrid*); ver=${ver#zfs-}
for dir in /lib/modules/*-pve; do
	k=$(basename "$dir")
	if dkms build -m zfs -v "$ver" -k "$k" >/tmp/log 2>&1; then
		echo "RESULT ok: zfs $ver builds for kernel $k"
	else
		cat /tmp/log
		grep -rhiE 'error|not found|cannot' --include='build.log*' \
		    "/var/lib/dkms/zfs/$ver/build/build" | sort | uniq -c | head -n 40
		tail -n 40 "/var/lib/dkms/zfs/$ver/build/make.log"
		echo "RESULT zfs $ver does not build for kernel $k"
		rc=1
	fi
done
exit "$rc"
