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
# Offlining a disk from an anyraidz1:2 pool with surplus disks
# preserves data integrity. The pool becomes DEGRADED but all data
# remains readable. After onlining the disk back, the pool returns
# to ONLINE. This test is self-contained.
#
# STRATEGY:
# 1. Create an anyraidz1:2 pool with 4 disks (minimum is 3).
# 2. Write data and record xxh128 checksums.
# 3. Offline one disk.
# 4. Verify pool is DEGRADED and all checksums match.
# 5. Online the disk back.
# 6. Wait for resilver, verify pool returns to ONLINE.
# 7. Scrub and verify no errors.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	log_must delete_sparse_files
}

log_onexit cleanup

log_assert "Offlining a disk from an anyraidz1:2 pool with surplus disks preserves data"

#
# Create sparse disk files and pool.
#
log_must create_sparse_files "disk" 4 $DEVSIZE
log_must zpool create -f $TESTPOOL anyraidz1:2 $disk0 $disk1 $disk2 $disk3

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
# Offline the fourth disk.
#
log_must zpool offline $TESTPOOL $disk3

#
# Verify the pool is DEGRADED.
#
log_must check_state $TESTPOOL "" "degraded"
log_must check_state $TESTPOOL $disk3 "offline"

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
# Online the disk back.
#
log_must zpool online $TESTPOOL $disk3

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

#
# Run scrub and verify no errors.
#
log_must zpool scrub $TESTPOOL
log_must wait_scrubbed $TESTPOOL

log_pass "Offlining a disk from an anyraidz1:2 pool with surplus disks preserves data"
