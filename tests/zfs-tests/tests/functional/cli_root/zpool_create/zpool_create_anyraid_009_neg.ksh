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
# Verify that creating an anyraidz pool with a parity level exceeding
# 3 produces a clear error and does not crash or create a pool.
# Valid anyraidz parity levels are 1, 2, and 3 only.
#
# STRATEGY:
# 1. Create sparse file vdevs.
# 2. Attempt to create anyraidz pools with parity levels 4, 5, 6
#    and other invalid values.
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

log_assert "anyraidz with parity level exceeding 3 must fail"
log_onexit cleanup

create_sparse_files "disk" 7 $MINVDEVSIZE2

#
# anyraidz4:1 - parity 4 is not valid for anyraidz.
#
log_mustnot zpool create $TESTPOOL anyraidz4:1 $disks
log_mustnot poolexists $TESTPOOL

#
# anyraidz5:1 - parity 5 is not valid for anyraidz.
#
log_mustnot zpool create $TESTPOOL anyraidz5:1 $disks
log_mustnot poolexists $TESTPOOL

#
# anyraidz6:1 - parity 6 is not valid for anyraidz.
#
log_mustnot zpool create $TESTPOOL anyraidz6:1 $disks
log_mustnot poolexists $TESTPOOL

#
# anyraidz0:2 - parity 0 is not valid for anyraidz.
#
log_mustnot zpool create $TESTPOOL anyraidz0:2 $disks
log_mustnot poolexists $TESTPOOL

#
# Verify the error output is not a panic or stack trace.
#
errmsg=$(zpool create $TESTPOOL anyraidz4:1 $disks 2>&1)
log_note "DEBUG: error output was: $errmsg"
if echo "$errmsg" | grep -qi "panic\|stack\|dump\|segfault"; then
	log_fail "Error output contains panic/crash indicators: $errmsg"
fi
log_mustnot poolexists $TESTPOOL

log_pass "anyraidz with parity level exceeding 3 must fail"
