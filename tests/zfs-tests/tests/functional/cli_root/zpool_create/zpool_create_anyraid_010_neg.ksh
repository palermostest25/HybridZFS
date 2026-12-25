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
# Verify that mixing anymirror and anyraidz keywords in the same
# vdev group produces a clear error and does not crash or create
# a pool. Each anyraid vdev group must use a single type.
#
# STRATEGY:
# 1. Create sparse file vdevs.
# 2. Attempt to create pools that combine anymirror and anyraidz
#    in a single vdev specification (not as separate top-level vdevs).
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

log_assert "Mixing anymirror and anyraidz in the same vdev group must fail"
log_onexit cleanup

create_sparse_files "disk" 6 $MINVDEVSIZE2

#
# Attempt to specify both anymirror and anyraidz as if they were
# the same vdev group by placing them adjacent without separation.
# The parser should reject this.
#
log_mustnot zpool create $TESTPOOL anymirror1 anyraidz1:1 $disks
log_mustnot poolexists $TESTPOOL

#
# Attempt with anyraidz first, then anymirror.
#
log_mustnot zpool create $TESTPOOL anyraidz1:1 anymirror1 $disks
log_mustnot poolexists $TESTPOOL

#
# Attempt with both keywords back-to-back before disks, reversed order.
#
log_mustnot zpool create $TESTPOOL anyraidz1:2 anymirror1 $disks
log_mustnot poolexists $TESTPOOL

#
# Attempt with both keywords back-to-back, different parity.
#
log_mustnot zpool create $TESTPOOL anymirror2 anyraidz2:1 $disks
log_mustnot poolexists $TESTPOOL

#
# Verify the error output is not a panic or stack trace for one
# of the clearly invalid cases.
#
log_note "DEBUG: verifying error message is meaningful"
errmsg=$(zpool create $TESTPOOL anymirror1 anyraidz1:1 $disks 2>&1)
log_note "DEBUG: error output was: $errmsg"
if echo "$errmsg" | grep -qi "panic\|stack\|dump\|segfault"; then
	log_fail "Error output contains panic/crash indicators: $errmsg"
fi
log_mustnot poolexists $TESTPOOL

log_pass "Mixing anymirror and anyraidz in the same vdev group must fail"
