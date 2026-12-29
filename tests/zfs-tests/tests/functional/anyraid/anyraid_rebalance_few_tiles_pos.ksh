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
# https://opensource.org/licenses/CDDL-1.0.
#

. $STF_SUITE/include/libtest.shlib
. $STF_SUITE/tests/functional/anyraid/anyraid_common.kshlib

#
# DESCRIPTION:
# A rebalance never suspends the pool, even if the disks hold very few tiles.
#
# STRATEGY:
# 1. Create an anyraidz1:6 pool from 8 disks with only a few tiles each
# 2. Write some data, which needs only the first logical tile
# 3. Attach 2 larger disks and rebalance, while data is being written
# 4. Verify that the pool is not suspended, and that the rebalance ends
# 5. Verify the data and the space of the pool
#

verify_runnable "global"

function stop_writing
{
	rm -f $TEST_BASE_DIR/writing
	wait
}

function cleanup
{
	stop_writing
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	set_tunable64 ANYRAID_MIN_TILE_SIZE 1073741824
	rm -f $TEST_BASE_DIR/vdev_file.{0,1,2,3,4,5,6,7,8,9}
}

log_assert "A rebalance of disks with few tiles does not suspend the pool"
log_onexit cleanup

# 3, 2 and 4 tiles of 256 MiB
log_must truncate -s 1100M $TEST_BASE_DIR/vdev_file.{0,1,2,3}
log_must truncate -s 850M $TEST_BASE_DIR/vdev_file.{4,5,6,7}
log_must truncate -s 1400M $TEST_BASE_DIR/vdev_file.{8,9}
set_tunable64 ANYRAID_MIN_TILE_SIZE 268435456

log_must create_pool $TESTPOOL anyraidz1:6 \
	$TEST_BASE_DIR/vdev_file.{0,1,2,3,4,5,6,7}
log_must file_write -o create -b 1048576 -c 200 -d 'R' -f /$TESTPOOL/file
typeset cksum=$(xxh128digest /$TESTPOOL/file)
log_must zpool sync $TESTPOOL

log_must zpool attach $TESTPOOL anyraidz1-0 $TEST_BASE_DIR/vdev_file.8
log_must zpool attach $TESTPOOL anyraidz1-0 $TEST_BASE_DIR/vdev_file.9

touch $TEST_BASE_DIR/writing
(while [[ -e $TEST_BASE_DIR/writing ]]; do
	file_write -o create -b 1048576 -c 20 -d 'R' -f /$TESTPOOL/churn
	zpool sync $TESTPOOL
done) >/dev/null 2>&1 &

wait_relocated $TESTPOOL "zpool rebalance $TESTPOOL"
stop_writing

log_must zpool export $TESTPOOL
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL
[[ "$(xxh128digest /$TESTPOOL/file)" == "$cksum" ]] || \
	log_fail "The data changed"
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL "errors" "No known data errors"

log_pass "A rebalance of disks with few tiles does not suspend the pool"
