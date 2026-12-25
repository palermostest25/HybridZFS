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
# Verify that specifying a leaf vdev that is not a child of the
# anyraid vdev fails with ENXIO.
#
# STRATEGY:
# 1. Create pool with anymirror1 vdev (3 disks) + traditional mirror (2 disks)
# 2. Attempt contraction specifying a disk from the mirror vdev
# 3. Verify command fails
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

log_assert "Contraction with wrong leaf vdev is rejected"

log_note "DEBUG: creating pool with anymirror1 + traditional mirror"
log_must zpool create -f $TESTPOOL \
	anymirror1 $TEST_BASE_DIR/vdev_file.{0,1,2} \
	mirror $TEST_BASE_DIR/vdev_file.{3,4}

log_note "DEBUG: pool status"
zpool status $TESTPOOL

log_note "DEBUG: attempting contraction with disk from mirror vdev"
log_mustnot zpool contract $TESTPOOL anymirror1-0 \
	$TEST_BASE_DIR/vdev_file.3
log_note "DEBUG: contraction correctly rejected (wrong leaf)"

log_note "DEBUG: verifying pool still ONLINE"
log_must check_pool_status $TESTPOOL state ONLINE true

log_pass "Contraction with wrong leaf vdev is rejected"
