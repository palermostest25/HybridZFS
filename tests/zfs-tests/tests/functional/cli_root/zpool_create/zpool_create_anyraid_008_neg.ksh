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
# Verify that creating an anyraidz pool with a data width of 0
# produces a clear error and does not crash or create a pool.
# Note: anyraidz1:0 is already tested in 005_neg. This test provides
# additional coverage with different parity levels.
#
# STRATEGY:
# 1. Create sparse file vdevs.
# 2. Attempt to create anyraidz pools with data width of 0 at
#    each valid parity level (1, 2, 3).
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

log_assert "anyraidz with data width of 0 must fail"
log_onexit cleanup

create_sparse_files "disk" 4 $MINVDEVSIZE2

#
# anyraidz1:0 - parity 1 with 0 data width must fail.
#
log_mustnot zpool create $TESTPOOL anyraidz1:0 $disks
log_mustnot poolexists $TESTPOOL

#
# anyraidz2:0 - parity 2 with 0 data width must fail.
#
log_mustnot zpool create $TESTPOOL anyraidz2:0 $disks
log_mustnot poolexists $TESTPOOL

#
# anyraidz3:0 - parity 3 with 0 data width must fail.
#
log_mustnot zpool create $TESTPOOL anyraidz3:0 $disks
log_mustnot poolexists $TESTPOOL

#
# Verify the error output is not a panic or stack trace.
#
errmsg=$(zpool create $TESTPOOL anyraidz2:0 $disks 2>&1)
log_note "DEBUG: error output was: $errmsg"
if echo "$errmsg" | grep -qi "panic\|stack\|dump\|segfault"; then
	log_fail "Error output contains panic/crash indicators: $errmsg"
fi
log_mustnot poolexists $TESTPOOL

log_pass "anyraidz with data width of 0 must fail"
