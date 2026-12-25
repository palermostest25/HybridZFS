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
# Verify that creating an anyraidz pool where the data width exceeds
# the available disk count produces a clear error and does not crash
# or create a pool.
#
# STRATEGY:
# 1. Create sparse file vdevs.
# 2. Attempt to create anyraidz pools where parity + data width
#    exceeds the number of disks provided.
# 3. Verify each attempt fails with log_mustnot.
# 4. Verify no pool was created.
# 5. Verify stderr output is meaningful (not a panic or stack trace).
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	delete_sparse_files
}

log_assert "anyraidz with data width larger than disk count must fail"
log_onexit cleanup

create_sparse_files "disk" 3 $MINVDEVSIZE2

#
# anyraidz1:4 requires 1 parity + 4 data = 5 disks minimum.
# With only 3 disks it must fail.
#
log_mustnot zpool create $TESTPOOL anyraidz1:4 $disk0 $disk1 $disk2
log_note "DEBUG: anyraidz1:4 with 3 disks failed as expected"

#
# anyraidz1:3 requires 1 parity + 3 data = 4 disks minimum.
# With only 3 disks it must fail.
#
log_mustnot zpool create $TESTPOOL anyraidz1:3 $disk0 $disk1 $disk2
log_mustnot poolexists $TESTPOOL

#
# anyraidz2:3 requires 2 parity + 3 data = 5 disks minimum.
# With only 3 disks it must fail.
#
log_mustnot zpool create $TESTPOOL anyraidz2:3 $disk0 $disk1 $disk2
log_mustnot poolexists $TESTPOOL

#
# anyraidz3:2 requires 3 parity + 2 data = 5 disks minimum.
# With only 3 disks it must fail.
#
log_mustnot zpool create $TESTPOOL anyraidz3:2 $disk0 $disk1 $disk2
log_mustnot poolexists $TESTPOOL

#
# Verify the error output is not a panic or stack trace.
#
log_note "DEBUG: verifying error message is meaningful for anyraidz1:4 with 3 disks"
errmsg=$(zpool create $TESTPOOL anyraidz1:4 $disk0 $disk1 $disk2 2>&1)
log_note "DEBUG: error output was: $errmsg"
if echo "$errmsg" | grep -qi "panic\|stack\|dump\|segfault"; then
	log_fail "Error output contains panic/crash indicators: $errmsg"
fi
log_mustnot poolexists $TESTPOOL

log_pass "anyraidz with data width larger than disk count must fail"
