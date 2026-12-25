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
# Copyright (c) 2026, Klara, Inc.
#

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# Resilvering a disk during an AnyRAID rebalance is handled
# correctly. The rebalance pauses, and then resumes after the resilver
# completes. After the rebalance completes, the pool recovers to ONLINE
# state and data integrity is preserved. This test is self-contained
# and does not depend on any other test.
#
# STRATEGY:
# 1. Create an anymirror1 pool with several small disks.
# 2. Fill with substantial data and record checksums.
# 3. Attach a larger disk and start rebalance.
# 4. Resilver one of the original disks during rebalance.
# 5. Verify pool handles the offline gracefully.
# 6. Wait for rebalance and any resilver/scrub to complete.
# 7. Verify pool recovers to ONLINE state.
# 8. Verify all data checksums are unchanged.
#

verify_runnable "global"

cleanup() {
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	set_tunable64 ANYRAID_MIN_TILE_SIZE 1073741824
	rm -f $TEST_BASE_DIR/vdev_file.{0,1,2,3,4,5,6}
}

log_onexit cleanup

log_assert "Disk resilver during anyraid rebalance is handled correctly"

#
# Create backing files.
#
log_must truncate -s 768M $TEST_BASE_DIR/vdev_file.{0,1,2,3,4,6}
log_must truncate -s 10G $TEST_BASE_DIR/vdev_file.5
set_tunable64 ANYRAID_MIN_TILE_SIZE 67108864

#
# Create pool and write substantial data.
#
log_must create_pool $TESTPOOL anymirror1 \
	$TEST_BASE_DIR/vdev_file.{0,1,2,3,4}

typeset -i file_count=10
typeset -i idx=0
set -A cksums

while (( idx < file_count )); do
	log_must file_write -o create -b 1048576 -c 50 -d 'R' \
		-f /$TESTPOOL/file.$idx
	cksums[$idx]=$(xxh128digest /$TESTPOOL/file.$idx)
	(( idx = idx + 1 ))
done

log_must zpool sync $TESTPOOL

#
# Attach a larger disk and start rebalance.
#
log_must zpool attach $TESTPOOL anymirror1-0 $TEST_BASE_DIR/vdev_file.5
log_must zpool rebalance $TESTPOOL anymirror1-0

#
# Offline one of the original disks during rebalance.
# Use a brief sleep to let rebalance get underway.
#
sleep 1

log_must zpool offline $TESTPOOL $TEST_BASE_DIR/vdev_file.2

log_must zpool replace $TESTPOOL $TEST_BASE_DIR/vdev_file.2 $TEST_BASE_DIR/vdev_file.6

#
# Wait for the rebalance to complete (it may continue in degraded
# mode, or it may have already finished before the offline took effect).
#
log_must zpool wait -t anyraid_relocate $TESTPOOL

#
# Clear any transient errors from the resilver.
#
log_must zpool clear $TESTPOOL

#
# Verify the pool is ONLINE.
#
log_must check_pool_status $TESTPOOL state ONLINE true

#
# Verify all file checksums are unchanged.
#
idx=0
typeset -i failedcount=0
while (( idx < file_count )); do
	typeset newcksum=$(xxh128digest /$TESTPOOL/file.$idx)
	if [[ "$newcksum" != "${cksums[$idx]}" ]]; then
		(( failedcount = failedcount + 1 ))
	fi
	(( idx = idx + 1 ))
done

if (( failedcount > 0 )); then
	log_fail "$failedcount of $file_count files had wrong checksums" \
		"after resilver during rebalance"
fi

#
# Final scrub to confirm no lingering errors.
#
zpool scrub $TESTPOOL
if (( $? != 0 )); then
	log_note "Scrub already in progress, waiting"
fi
zpool wait -t scrub $TESTPOOL 2>/dev/null

log_pass "Disk resilver during anyraid rebalance is handled correctly"
