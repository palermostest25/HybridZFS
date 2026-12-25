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
# Verify that 'zpool contract' with incorrect argument counts
# produces an error and does not crash.
#
# STRATEGY:
# 1. Create an anymirror1 pool.
# 2. Attempt 'zpool contract' with 0 arguments (no pool).
# 3. Attempt 'zpool contract' with 1 argument (pool only).
# 4. Attempt 'zpool contract' with 2 arguments (pool + vdev, no leaf).
# 5. Attempt 'zpool contract' with 4 arguments (too many).
# 6. Verify all attempts fail.
# 7. Verify pool is still intact.
#

verify_runnable "global"

function cleanup
{
	log_note "DEBUG: cleanup - destroying pool if it exists"
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	log_note "DEBUG: cleanup - restoring tile size tunable"
	set_tunable64 ANYRAID_MIN_TILE_SIZE 1073741824
	log_note "DEBUG: cleanup - removing vdev files"
	rm -f $TEST_BASE_DIR/vdev_file.*
}

log_assert "'zpool contract' with wrong argument count must fail"
log_onexit cleanup

log_note "DEBUG: creating 3 vdev files (768M each)"
log_must truncate -s 768M $TEST_BASE_DIR/vdev_file.{0,1,2}

log_note "DEBUG: setting tile size tunable to 64MiB"
set_tunable64 ANYRAID_MIN_TILE_SIZE 67108864

log_note "DEBUG: creating anymirror1 pool with 3 disks"
log_must create_pool $TESTPOOL anymirror1 \
	$TEST_BASE_DIR/vdev_file.{0,1,2}

#
# 0 arguments: no pool name at all
#
log_note "DEBUG: testing 'zpool contract' with 0 arguments"
log_mustnot zpool contract

#
# 1 argument: pool name only, missing vdev and leaf
#
log_note "DEBUG: testing 'zpool contract' with 1 argument (pool only)"
log_mustnot zpool contract $TESTPOOL

#
# 2 arguments: pool + vdev, missing leaf
#
log_note "DEBUG: testing 'zpool contract' with 2 arguments (pool + vdev)"
log_mustnot zpool contract $TESTPOOL anymirror1-0

#
# 4 arguments: too many
#
log_note "DEBUG: testing 'zpool contract' with 4 arguments (too many)"
log_mustnot zpool contract $TESTPOOL anymirror1-0 \
	$TEST_BASE_DIR/vdev_file.2 $TEST_BASE_DIR/vdev_file.1

#
# Verify pool is still intact after all failed attempts
#
log_note "DEBUG: verifying pool still exists and is ONLINE"
log_must poolexists $TESTPOOL
log_must check_pool_status $TESTPOOL state ONLINE true

log_pass "'zpool contract' with wrong argument count must fail"
