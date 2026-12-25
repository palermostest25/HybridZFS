#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# HybridZFS kernel lab, run inside the disposable TCG guest only.
# Disks are the lab's own sparse files attached as virtio disks:
#   vda 2G, vdb 2G, vdc 3G, vdd 4G  - initial anyraidz1:2 (mixed sizes)
#   vde 4G                          - added later, then rebalance
#   vdf 6G                          - replaces vdc (larger disk)
# The manifest of file checksums lives on the host results share.
# Tiles are 64 MiB, so every disk holds tiles of the ~1.1 GiB of data.
set -euo pipefail
phase=$1
R=/results
M=$R/manifest
P=lab
log() { echo "LAB[$phase] $*"; }
fail() { echo "LAB FAIL[$phase]: $*"; zpool status -v $P || :; exit 1; }

vdev() { zpool status -P $P | awk '$1 ~ /^any(raidz|mirror)/ {print $1; exit}'; }

verify() {
	log "verify $(wc -l <"$M") files"
	(cd /lab && sha256sum --quiet -c "$M") || fail "checksum mismatch"
}

healthy() {
	zpool status -v $P
	local errs
	errs=$(zpool status -p $P | awk 'NF == 5 && $3 ~ /^[0-9]+$/ \
	    {s += $3 + $4 + $5} END {print s + 0}')
	[ "$errs" = 0 ] || fail "error counters $errs"
	zpool status -x $P | grep -q "is healthy" || fail "not healthy"
	zpool status $P | grep -q "No known data errors" || fail "data errors"
}

fill() { # name count sizeMiB
	local i
	for i in $(seq 1 "$2"); do
		head -c "$(($3 * 1048576))" /dev/urandom >"/lab/$1.$i"
		(cd /lab && sha256sum "$1.$i") >>"$M"
	done
	zpool sync $P
}

scrub_check() {
	zpool scrub -w $P
	healthy
	verify
}

waitreloc() {
	zpool wait -t anyraid_relocate,scrub $P
	zpool status $P
}

# Pause the relocation after some bytes so the host's power cut lands in
# the middle of it; fail if it never starts moving data.
PAUSE=/sys/module/zfs/parameters/anyraid_relocate_max_bytes_pause
pause_and_arm() {
	local prev="" same=0 cur i
	for i in $(seq 1 720); do
		zpool status $P | grep -q "in progress since" ||
		    fail "relocation not in progress (nothing to move?)"
		cur=$(zpool status $P | awk '/copied at/ {print $1; exit}')
		if [ -n "$cur" ] && [ "$cur" != 1 ] && [ "$cur" = "$prev" ]; then
			same=$((same + 1))
			[ $same -ge 3 ] && break
		else
			same=0
		fi
		prev=$cur
		sleep 5
	done
	[ $same -ge 3 ] || fail "relocation never paused"
	zpool status $P
	log "relocation paused at $cur"
	echo POWERCUT-ARM
	sleep 3600
	fail "power cut did not happen"
}

# Tiles each child holds, from the on-disk map: tiles_on CHILD_INDEX
tiles_on() {
	zpool sync $P
	zdb -e -p /dev --anyraid-map $P >/tmp/map 2>&1 || :
	log "tiles per disk: $(awk '$1 == "tile" {print $NF}' /tmp/map |
	    sort | uniq -c | tr -s ' \n' ' ')" >&2
	grep -c "disk *$(printf %02x "$1")\$" /tmp/map || :
}

import_all() {
	zpool import -d /dev -o cachefile=none $P
	zpool status -P $P
}

echo 67108864 >/sys/module/zfs/parameters/vdev_anyraid_min_tile_size
zfs version
lsblk -b -d -o NAME,SIZE 2>/dev/null || cat /proc/partitions

case "$phase" in
1)
	: >"$M"
	zpool create -f -o ashift=12 -o cachefile=none -O compression=off \
	    -O mountpoint=/lab $P anyraidz1:2 /dev/vda /dev/vdb /dev/vdc /dev/vdd
	zpool status -P $P
	zpool list -v $P
	zpool get all $P | grep feature@anyraid
	fill a 40 16
	scrub_check

	log "fault: offline vdb, write, online, resilver"
	zpool offline $P /dev/vdb
	fill b 8 16
	zpool online $P /dev/vdb
	zpool wait -t resilver $P
	scrub_check

	log "fault: zero 256 MiB inside vdc's data area while exported"
	zpool export $P
	dd if=/dev/zero of=/dev/vdc bs=1M seek=512 count=256 conv=notrunc \
	    status=none
	sync
	import_all
	verify
	zpool scrub -w $P
	zpool status -v $P
	zpool status $P | grep -q "No known data errors" || fail "data errors"
	zpool clear $P
	scrub_check

	log "add vde and rebalance (power cut armed)"
	zpool attach $P "$(vdev)" /dev/vde
	zpool list -v $P
	fill c 8 16
	echo 100663296 >$PAUSE
	zpool rebalance $P "$(vdev)"
	pause_and_arm
	;;
2)
	log "resume after power cut during rebalance"
	import_all
	waitreloc
	scrub_check
	zpool list -v $P

	n=$(tiles_on 2 | tail -1)
	log "tiles on vdc: $n"
	[ "${n:-0}" -gt 0 ] || fail "vdc holds no tiles"
	log "replace vdc (3G, $n tiles) with vdf (6G)"
	zpool replace $P /dev/vdc /dev/vdf
	zpool wait -t resilver $P
	zpool online -e $P /dev/vdf || :
	zpool list -v $P
	scrub_check
	fill d 8 16
	scrub_check

	# vdd is child 3: refuse a contraction with nothing to move.
	n=$(tiles_on 3 | tail -1)
	log "tiles on vdd: $n"
	[ "${n:-0}" -gt 0 ] || fail "vdd holds no tiles"
	log "contract: remove vdd (power cut armed)"
	echo 100663296 >$PAUSE
	zpool contract $P "$(vdev)" /dev/vdd
	pause_and_arm
	;;
3)
	log "resume after power cut during contraction"
	import_all
	waitreloc
	# The leaf leaves the config once the relocation scrub is done.
	for i in $(seq 1 60); do
		zpool status -P $P | grep -q /dev/vdd || break
		sleep 2
	done
	zpool status -P $P | grep -q /dev/vdd && fail "vdd still in pool"
	scrub_check
	zpool list -v $P
	zpool get all $P | grep feature@anyraid
	fill e 4 16
	scrub_check
	zpool export $P
	log "zdb block accounting (leak check)"
	zdb -e -p /dev -bcc $P || fail "zdb -bcc"
	;;
4)
	log "degraded import with one disk absent"
	zpool import -d /dev -o cachefile=none -o readonly=on $P || \
	    fail "degraded import"
	zpool status -P $P
	zpool status $P | grep -q DEGRADED || fail "expected DEGRADED"
	verify
	zpool export $P
	;;
*)
	fail "unknown phase"
	;;
esac
log "PHASE DONE"
