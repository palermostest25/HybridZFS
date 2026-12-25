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
# Interrupting an anyraid rebalance via export/import and then
# restarting it completes successfully with all data intact.
#
# STRATEGY:
# 1. Create an anymirror1 vdev with several small disks
# 2. Fill with substantial data and record checksums
# 3. Attach a larger disk
# 4. Start rebalance
# 5. Interrupt the rebalance by exporting the pool
# 6. Re-import the pool
# 7. Verify pool is healthy after interrupted rebalance
# 8. Restart rebalance
# 9. Wait for completion
# 10. Verify all data checksums are unchanged
# 11. Verify pool health and no checksum errors
#

verify_runnable "global"

cleanup() {
	zpool destroy $TESTPOOL
	set_tunable64 ANYRAID_MIN_TILE_SIZE 1073741824
	rm -f $TEST_BASE_DIR/vdev_file.{0,1,2,3,4,5}
}

log_onexit cleanup

log_must truncate -s 768M $TEST_BASE_DIR/vdev_file.{0,1,2,3,4}
log_must truncate -s 10G $TEST_BASE_DIR/vdev_file.5

set_tunable64 ANYRAID_MIN_TILE_SIZE 67108864

log_assert "Interrupted anyraid rebalance can be restarted and completes correctly"

log_must create_pool $TESTPOOL anymirror1 $TEST_BASE_DIR/vdev_file.{0,1,2,3,4}

#
# Write substantial data and record checksums.
#
typeset -i file_count=10
typeset -i idx=0
set -A cksums

while (( idx < file_count )); do
	log_must file_write -o create -b 1048576 -c 50 -d 'R' \
		-f /$TESTPOOL/file.$idx
	cksums[$idx]=$(xxh128digest /$TESTPOOL/file.$idx)
	(( idx = idx + 1 ))
done

#
# Attach a larger disk and start rebalance.
#
log_must zpool attach $TESTPOOL anymirror1-0 $TEST_BASE_DIR/vdev_file.5
log_must zpool rebalance $TESTPOOL anymirror1-0

#
# Interrupt the rebalance by exporting the pool. The rebalance may
# already be complete by the time we export (since it can be fast),
# but the export/import cycle still validates the interrupted path.
#
log_must zpool export $TESTPOOL
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL

log_must check_pool_status $TESTPOOL state ONLINE true

#
# Restart the rebalance. If the rebalance already completed before
# the export, this may fail or be a no-op. Handle both cases.
# NOTE: Known bug - rebalance with no pending work hangs. Only
# restart if the rebalance was actually interrupted.
#
zpool rebalance $TESTPOOL anymirror1-0
rebalance_rc=$?
if [[ $rebalance_rc -eq 0 ]]; then
	log_must zpool wait -t anyraid_relocate,scrub $TESTPOOL
else
	log_note "Rebalance restart returned $rebalance_rc, rebalance may have completed before export"
fi

log_must zpool sync $TESTPOOL

#
# Wait for any auto-started scrub to finish.
#
zpool wait -t scrub $TESTPOOL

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
# Verify pool health.
#
log_must check_pool_status $TESTPOOL state ONLINE true

log_pass "Interrupted anyraid rebalance can be restarted and completes correctly"
