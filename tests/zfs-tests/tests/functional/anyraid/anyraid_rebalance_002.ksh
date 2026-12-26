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
# Copyright (c) 2025 Klara, Inc.
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# Anyraid rebalance works correctly when paused and resumed
#
# STRATEGY:
# 1. Create an anymirror1 vdev with several small disks
# 2. Fill the small disks
# 3. Attach a larger disk
# 4. Rebalance the vdev
# 5. Pause the rebalance
# 6. Export and import the pool
# 7. Resume the rebalance
# 8. Verify that available space has increased after completion
# 9. Verify that scrub found no errors
#

verify_runnable "global"

cleanup() {
	zpool destroy $TESTPOOL
	set_tunable64 ANYRAID_MIN_TILE_SIZE 1073741824
	restore_tunable ANYRAID_RELOCATE_MAX_BYTES_PAUSE
	rm $TEST_BASE_DIR/vdev_file.{0,1,2,3,4,5}
}

log_onexit cleanup

# Each child keeps 4 x (1M + 64M) for maps and 4.5M for labels, so
# 779M holds 8 tiles of 64M and 1088M holds 12.
log_must truncate -s 779M $TEST_BASE_DIR/vdev_file.{0,1,2,3,4}
log_must truncate -s 1088M $TEST_BASE_DIR/vdev_file.5
set_tunable64 ANYRAID_MIN_TILE_SIZE 67108864
save_tunable ANYRAID_RELOCATE_MAX_BYTES_PAUSE
set_tunable64 ANYRAID_RELOCATE_MAX_BYTES_PAUSE $((16 * 1024 * 1024))

log_assert "Anyraid rebalance works correctly when paused and resumed"

log_must create_pool $TESTPOOL anymirror1 $TEST_BASE_DIR/vdev_file.{0,1,2,3,4}

log_must file_write -o create -b 1048576 -c 600 -d 'R' -f /$TESTPOOL/f1

cap=$(zpool get -Hp -o value size $TESTPOOL)
[[ "$cap" -eq $((20 * 64 * 1024 * 1024)) ]] || \
	log_fail "Incorrect space for anyraid vdev: $cap"

log_must zpool attach $TESTPOOL anymirror1-0 $TEST_BASE_DIR/vdev_file.5
log_must file_write -o create -b 1048576 -c 240 -d 'R' -f /$TESTPOOL/f2


# Vdevs can be given by GUID as well as by name.
guid=$(zpool get -Hp -o value guid $TESTPOOL anymirror1-0)
log_must zpool rebalance $TESTPOOL $guid
cap=$(zpool get -Hp -o value size $TESTPOOL)
[[ "$cap" -eq $((26 * 64 * 1024 * 1024)) ]] || \
	log_fail "Incorrect space for anyraid vdev: $cap"

log_must sleep 1
log_must zpool export $TESTPOOL
log_must zpool import $TESTPOOL -d $TEST_BASE_DIR

set_tunable64 ANYRAID_RELOCATE_MAX_BYTES_PAUSE 0

log_must zpool wait -t anyraid_relocate,scrub $TESTPOOL
log_must zpool sync $TESTPOOL

cap=$(zpool get -Hp -o value size $TESTPOOL)
[[ "$cap" -eq $((26 * 64 * 1024 * 1024)) ]] || \
	log_fail "Incorrect space for anyraid vdev: $cap"

log_must check_pool_status $TESTPOOL state ONLINE true
log_must is_pool_scrubbed $TESTPOOL true
cksum_count=$(zpool status -v $TESTPOOL | grep ONLINE | awk 'NF > 2 && $5 != 0' | wc -l)
[[ "$cksum_count" -eq 0 ]] || log_fail "checksum errors detected"

log_pass "Anyraid rebalance works correctly"
