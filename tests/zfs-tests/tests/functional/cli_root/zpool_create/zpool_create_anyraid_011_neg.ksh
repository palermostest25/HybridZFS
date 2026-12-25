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
# Verify that creating an anyraid pool with a single disk and
# non-zero parity produces a clear error and does not crash or
# create a pool. A single disk cannot provide redundancy.
#
# STRATEGY:
# 1. Create a single sparse file vdev.
# 2. Attempt to create pools with various non-zero parity levels
#    using only the single disk.
# 3. Verify each attempt fails with log_mustnot.
# 4. Verify no pool was created.
# 5. Verify stderr output is meaningful (not a panic or stack trace).
#

verify_runnable "global"

function cleanup
{
	log_note "DEBUG: cleanup - destroying pool if it exists"
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	log_note "DEBUG: cleanup - deleting sparse files"
	delete_sparse_files
}

log_assert "Single disk with non-zero parity must fail"
log_onexit cleanup

create_sparse_files "disk" 1 $MINVDEVSIZE2

#
# anymirror1 with 1 disk - needs at least 2 disks for parity 1.
#
log_mustnot zpool create $TESTPOOL anymirror1 $disk0
log_mustnot poolexists $TESTPOOL

#
# anymirror2 with 1 disk - needs at least 3 disks for parity 2.
#
log_mustnot zpool create $TESTPOOL anymirror2 $disk0
log_mustnot poolexists $TESTPOOL

#
# anymirror3 with 1 disk - needs at least 4 disks for parity 3.
#
log_mustnot zpool create $TESTPOOL anymirror3 $disk0
log_mustnot poolexists $TESTPOOL

#
# anymirror6 with 1 disk - needs at least 7 disks for parity 6.
#
log_mustnot zpool create $TESTPOOL anymirror6 $disk0
log_mustnot poolexists $TESTPOOL

#
# anyraidz1:1 with 1 disk - needs at least 2 disks (1 parity + 1 data).
#
log_mustnot zpool create $TESTPOOL anyraidz1:1 $disk0
log_mustnot poolexists $TESTPOOL

#
# Verify the error output is not a panic or stack trace.
#
log_note "DEBUG: verifying error message is meaningful for anymirror1 with 1 disk"
errmsg=$(zpool create $TESTPOOL anymirror1 $disk0 2>&1)
log_note "DEBUG: error output was: $errmsg"
if echo "$errmsg" | grep -qi "panic\|stack\|dump\|segfault"; then
	log_fail "Error output contains panic/crash indicators: $errmsg"
fi
log_mustnot poolexists $TESTPOOL

log_pass "Single disk with non-zero parity must fail"
