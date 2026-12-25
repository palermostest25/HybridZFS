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
# Copyright (c) 2026 Klara, Inc.
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# Anyraid rebalance works correctly after attaching multiple new disks
#
# STRATEGY:
# 1. Create an anymirror1 vdev with 3 small disks
# 2. Write data and record checksums
# 3. Attach 2 larger disks
# 4. Rebalance the vdev
# 5. Verify that available space has increased after completion
# 6. Verify all data checksums are unchanged
# 7. Verify that scrub found no errors
#

verify_runnable "global"

cleanup() {
	zpool destroy $TESTPOOL
	set_tunable64 ANYRAID_MIN_TILE_SIZE 1073741824
	rm $TEST_BASE_DIR/vdev_file.{0,1,2,3,4}
}

log_onexit cleanup

log_must truncate -s 768M $TEST_BASE_DIR/vdev_file.{0,1,2}
log_must truncate -s 10G $TEST_BASE_DIR/vdev_file.{3,4}
set_tunable64 ANYRAID_MIN_TILE_SIZE 67108864

log_assert "Anyraid rebalance works correctly after attaching multiple new disks"

log_must create_pool $TESTPOOL anymirror1 $TEST_BASE_DIR/vdev_file.{0,1,2}

#
# Write several files and record their checksums before attaching new disks.
#
typeset -i file_count=10
typeset -i idx=0
set -A cksums

while (( idx < file_count )); do
	log_must file_write -o create -b 1048576 -c 1 -d 'R' \
		-f /$TESTPOOL/file.$idx
	cksums[$idx]=$(xxh128digest /$TESTPOOL/file.$idx)
	(( idx = idx + 1 ))
done

cap_before=$(zpool get -Hp -o value size $TESTPOOL)

#
# Attach two larger disks and then rebalance.
#
log_must zpool attach $TESTPOOL anymirror1-0 $TEST_BASE_DIR/vdev_file.3
log_must zpool attach $TESTPOOL anymirror1-0 $TEST_BASE_DIR/vdev_file.4
log_must zpool rebalance $TESTPOOL anymirror1-0
log_must zpool wait -t anyraid_relocate,scrub $TESTPOOL
log_must zpool sync $TESTPOOL

#
# Verify capacity increased after rebalancing with the new disks.
#
cap_after=$(zpool get -Hp -o value size $TESTPOOL)
[[ "$cap_after" -gt "$cap_before" ]] || \
	log_fail "Capacity did not increase after rebalance: before=$cap_before after=$cap_after"

#
# Verify all file checksums are unchanged.
#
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
log_must check_pool_status $TESTPOOL state ONLINE true
log_must is_pool_scrubbed $TESTPOOL true
cksum_count=$(zpool status -v $TESTPOOL | grep ONLINE | awk 'NF > 2 && $5 != 0' | wc -l)
[[ "$cksum_count" -eq 0 ]] || log_fail "checksum errors detected"

log_pass "Anyraid rebalance works correctly after attaching multiple new disks"
