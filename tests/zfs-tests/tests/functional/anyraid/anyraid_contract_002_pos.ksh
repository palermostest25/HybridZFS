#!/bin/ksh -p
# SPDX-License-Identifier: CDDL-1.0
#
# This file and its contents are supplied under the terms of the
# Common Development and Distribution License ("CDDL"), version 1.0.
# You may only use this file in accordance with the terms of version
# 1.0 of the CDDL.
#
# A full copy of the text of the CDDL should have accompanied this
# source.  A copy of the CDDL is also available via the Internet at
# https://opensource.org/license/CDDL-1.0.
#

#
# Copyright (c) 2025, Klara, Inc.
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# Basic contraction on anyraidz1:2 preserves data integrity.
# Removes one disk from a pool with surplus disks and verifies
# all data checksums are unchanged.
#
# STRATEGY:
# 1. Create anyraidz1:2 pool with 5 disks (min width=3, so 2 surplus)
# 2. Write 10 files and record xxh128 checksums
# 3. Record pool capacity before contraction
# 4. Run zpool contract to remove one disk
# 5. Wait for relocation to complete
# 6. Verify pool capacity decreased
# 7. Verify all file checksums are unchanged
# 8. Run scrub, verify no errors
#

verify_runnable "global"

cleanup() {
	log_note "DEBUG: cleanup started"
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	set_tunable64 ANYRAID_MIN_TILE_SIZE 1073741824
	rm -f $TEST_BASE_DIR/vdev_file.{0,1,2,3,4}
}

log_onexit cleanup

log_note "DEBUG: creating sparse files"
log_must truncate -s 768M $TEST_BASE_DIR/vdev_file.{0,1,2,3,4}

log_note "DEBUG: setting tile size to 64MiB"
set_tunable64 ANYRAID_MIN_TILE_SIZE 67108864

log_assert "Basic contraction on anyraidz1:2 preserves data integrity"

log_note "DEBUG: creating anyraidz1:2 pool with 5 disks"
log_must create_pool $TESTPOOL anyraidz1:2 \
	$TEST_BASE_DIR/vdev_file.{0,1,2,3,4}

#
# Write several files and record their checksums.
#
log_note "DEBUG: writing test files and recording checksums"
typeset -i file_count=10
typeset -i idx=0
set -A cksums

while (( idx < file_count )); do
	log_must file_write -o create -b 1048576 -c 1 -d 'R' \
		-f /$TESTPOOL/file.$idx
	cksums[$idx]=$(xxh128digest /$TESTPOOL/file.$idx)
	log_note "DEBUG: file.$idx checksum=${cksums[$idx]}"
	(( idx = idx + 1 ))
done

log_note "DEBUG: recording capacity before contraction"
cap_before=$(zpool get -Hp -o value size $TESTPOOL)
log_note "DEBUG: capacity before=$cap_before"

#
# Get the actual vdev name from zpool status for anyraidz.
# The vdev name includes the full type spec (e.g., anyraidzz1:2-0).
#
log_note "DEBUG: looking up anyraidz vdev name"
vdev_name=$(zpool status $TESTPOOL | awk '/anyraidz/ && /raidz/ {print $1; exit}')
log_note "DEBUG: vdev name=$vdev_name"
[[ -n "$vdev_name" ]] || log_fail "Could not find anyraidz vdev name"

#
# Contract the pool by removing disk 4.
#
log_note "DEBUG: starting contraction to remove vdev_file.4"
vdev_guid=$(zpool get -Hp -o value guid $TESTPOOL $vdev_name)
leaf_guid=$(zpool get -Hp -o value guid $TESTPOOL $TEST_BASE_DIR/vdev_file.4)
log_mustnot zpool contract $TESTPOOL $leaf_guid $leaf_guid
log_must zpool contract $TESTPOOL $vdev_guid $leaf_guid

log_note "DEBUG: waiting for relocation to complete"
log_must zpool wait -t anyraid_relocate $TESTPOOL
log_must zpool sync $TESTPOOL

#
# Verify capacity decreased.
#
log_note "DEBUG: checking capacity after contraction"
cap_after=$(zpool get -Hp -o value size $TESTPOOL)
log_note "DEBUG: capacity after=$cap_after"
[[ "$cap_after" -lt "$cap_before" ]] || \
	log_fail "Capacity did not decrease: before=$cap_before after=$cap_after"

#
# Verify all file checksums are unchanged.
#
log_note "DEBUG: verifying file checksums"
idx=0
while (( idx < file_count )); do
	newcksum=$(xxh128digest /$TESTPOOL/file.$idx)
	[[ "$newcksum" == "${cksums[$idx]}" ]] || \
		log_fail "Checksum mismatch for file.$idx: expected=${cksums[$idx]} got=$newcksum"
	(( idx = idx + 1 ))
done

#
# Verify pool health and no checksum errors.
#
log_note "DEBUG: running scrub"
log_must zpool scrub -w $TESTPOOL

log_note "DEBUG: checking pool status"
log_must check_pool_status $TESTPOOL state ONLINE true
cksum_count=$(zpool status -v $TESTPOOL | grep ONLINE | awk 'NF > 2 && $5 != 0' | wc -l)
[[ "$cksum_count" -eq 0 ]] || log_fail "checksum errors detected"

log_pass "Basic contraction on anyraidz1:2 preserves data integrity"
