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
# Verify that 'zpool contract' with a non-existent pool name
# produces an error and does not crash.
#
# STRATEGY:
# 1. Attempt 'zpool contract' with a pool name that does not exist.
# 2. Verify the command fails.
# 3. Verify the error output is meaningful (not a panic).
#

verify_runnable "global"

function cleanup
{
	log_note "DEBUG: cleanup - nothing to clean"
}

log_assert "'zpool contract' with non-existent pool must fail"
log_onexit cleanup

#
# Use a pool name that definitely does not exist
#
log_note "DEBUG: testing 'zpool contract' with non-existent pool"
log_mustnot zpool contract nonexistent_pool_xyz anymirror1-0 /dev/null

#
# Verify the error output is meaningful
#
log_note "DEBUG: verifying error message is meaningful"
errmsg=$(zpool contract nonexistent_pool_xyz anymirror1-0 /dev/null 2>&1)
log_note "DEBUG: error output was: $errmsg"
if echo "$errmsg" | grep -qi "panic\|stack\|dump\|segfault"; then
	log_fail "Error output contains panic/crash indicators: $errmsg"
fi
log_note "DEBUG: error message verified as meaningful (no panic/crash)"

log_pass "'zpool contract' with non-existent pool must fail"
