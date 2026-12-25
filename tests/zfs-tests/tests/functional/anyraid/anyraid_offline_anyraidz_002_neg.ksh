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

. $STF_SUITE/tests/functional/anyraid/anyraid_common.kshlib

#
# DESCRIPTION:
# Offlining too many disks from an anyraidz1:2 pool is rejected.
# An anyraidz1:2 pool with 3 disks (minimum: parity=1 + data=2)
# can tolerate 1 offline disk, but offlining a second must fail.
# This test is self-contained.
#
# STRATEGY:
# 1. Create an anyraidz1:2 pool with 3 disks (minimum).
# 2. Write data and record xxh128 checksums.
# 3. Offline one disk (succeeds, pool DEGRADED).
# 4. Attempt to offline a second disk (must fail).
# 5. Verify data integrity while degraded.
# 6. Online the first disk back, verify pool returns to ONLINE.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	log_must delete_sparse_files
}

log_onexit cleanup

log_assert "Offlining too many disks from a minimum anyraidz1:2 pool is rejected"

#
# Create sparse disk files and pool with minimum disks.
# anyraidz1:2 needs parity(1) + data(2) = 3 disks minimum.
#
log_must create_sparse_files "disk" 3 $DEVSIZE
log_must zpool create -f $TESTPOOL anyraidz1:2 $disk0 $disk1 $disk2

#
# Write files and record checksums.
#
typeset -i atfile=0
set -A files
set -A cksums
typeset newcksum

while (( atfile < FILE_COUNT )); do
	files[$atfile]=/$TESTPOOL/file.$atfile
	log_must file_write -o create -f ${files[$atfile]} \
		-b $FILE_SIZE -c 1
	cksums[$atfile]=$(xxh128digest ${files[$atfile]})
	(( atfile = atfile + 1 ))
done

log_must zpool sync $TESTPOOL

#
# Offline the first disk. This should succeed because parity=1
# can tolerate 1 offline disk.
#
log_must zpool offline $TESTPOOL $disk0
log_must check_state $TESTPOOL "" "degraded"
log_must check_state $TESTPOOL $disk0 "offline"

#
# Attempt to offline the second disk. This must fail because
# it would exceed the parity tolerance.
#
log_mustnot zpool offline $TESTPOOL $disk1

#
# Verify all file checksums still match while degraded.
#
atfile=0
typeset -i failedcount=0
while (( atfile < FILE_COUNT )); do
	newcksum=$(xxh128digest ${files[$atfile]})
	if [[ $newcksum != ${cksums[$atfile]} ]]; then
		(( failedcount = failedcount + 1 ))
	fi
	(( atfile = atfile + 1 ))
done

if (( failedcount > 0 )); then
	log_fail "$failedcount of $FILE_COUNT files had wrong checksums" \
		"while pool was degraded"
fi

#
# Online the first disk back.
#
log_must zpool online $TESTPOOL $disk0

#
# Wait for resilver to complete.
#
for i in {1..60}; do
	check_state $TESTPOOL "" "online" && break
	sleep 1
done

#
# Verify the pool is back to ONLINE.
#
log_must check_state $TESTPOOL "" "online"

log_pass "Offlining too many disks from a minimum anyraidz1:2 pool is rejected"
