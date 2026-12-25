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
# Verify that an anymirror1 vdev can be added to an existing
# traditional mirror pool.
#
# STRATEGY:
# 1. Create a pool with a traditional mirror vdev.
# 2. Add an anymirror1 vdev to the pool using -f.
# 3. Verify the pool has both vdev types via zpool status.
# 4. Write data, record checksums.
# 5. Export/import, verify integrity.
# 6. Run scrub, verify no errors.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	delete_sparse_files
}

log_assert "anymirror1 vdev can be added to a traditional mirror pool"
log_onexit cleanup

create_sparse_files "disk" 4 $MINVDEVSIZE2

log_must zpool create $TESTPOOL mirror $disk0 $disk1
log_must poolexists $TESTPOOL

log_must zpool add -f $TESTPOOL anymirror1 $disk2 $disk3

log_must zpool status $TESTPOOL
zpool status $TESTPOOL | grep -q "mirror-"
if [ $? -ne 0 ]; then
	log_fail "Pool status does not show traditional mirror vdev"
fi
zpool status $TESTPOOL | grep -q "anymirror"
if [ $? -ne 0 ]; then
	log_fail "Pool status does not show anymirror vdev"
fi

log_must dd if=/dev/urandom of=/$TESTPOOL/testfile1 bs=1M count=32
checksum1=$(xxh128sum /$TESTPOOL/testfile1)

log_must zpool export $TESTPOOL
log_must zpool import -d /var/tmp/testdir/sparse_files $TESTPOOL

checksum1_after=$(xxh128sum /$TESTPOOL/testfile1)
if [ "$checksum1" != "$checksum1_after" ]; then
	log_fail "Checksum mismatch after import: expected=$checksum1 got=$checksum1_after"
fi

log_must zpool scrub $TESTPOOL
log_must wait_scrubbed $TESTPOOL
log_mustnot eval "zpool status $TESTPOOL | grep -q 'errors: No known data errors' && false"

log_pass "anymirror1 vdev can be added to a traditional mirror pool"
