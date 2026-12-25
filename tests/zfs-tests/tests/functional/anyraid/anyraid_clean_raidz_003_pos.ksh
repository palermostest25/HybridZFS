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
# AnyRAID raidz3:3 can survive having 1-3 failed disks. This is the raidz
# equivalent of clean_mirror_003. With parity=3, the pool should tolerate
# up to 3 simultaneous disk failures without data loss.
#
# STRATEGY:
# 1. Create an anyraidz3:3 pool with 7 disks.
# 2. Write files and record xxh128 checksums.
# 3. Punch holes in 1, 2, or 3 disks at a time.
# 4. Export/import, verify all checksums match.
# 5. Scrub and verify no errors.
# 6. Repeat for representative disk failure combinations.
#
# Note: With 7 disks, all combinations would be 63 cases.
# We test representative cases covering first/middle/last positions,
# adjacent/spread patterns for each failure count.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	log_must delete_sparse_files
}

log_onexit cleanup

log_assert "AnyRAID raidz3:3 can survive having 1-3 failed disks"

log_must create_sparse_files "disk" 7 $DEVSIZE

typeset poolspec="anyraidz3:3 $disk0 $disk1 $disk2 $disk3 $disk4 $disk5 $disk6"
typeset diskdir=$(dirname $disk0)

#
# Build representative failure cases.
# Single-disk failures: first, middle, last.
# 2-disk failures: adjacent pair, spread pair, end pair.
# 3-disk failures: first three, spread three, last three.
#
set -A fail_cases
typeset -i case_idx=0

# Single-disk failures (3 representative cases).
fail_cases[$case_idx]="$disk0";                      (( case_idx = case_idx + 1 ))
fail_cases[$case_idx]="$disk3";                      (( case_idx = case_idx + 1 ))
fail_cases[$case_idx]="$disk6";                      (( case_idx = case_idx + 1 ))

# 2-disk failures (4 representative cases).
fail_cases[$case_idx]="$disk0 $disk1";               (( case_idx = case_idx + 1 ))
fail_cases[$case_idx]="$disk0 $disk6";               (( case_idx = case_idx + 1 ))
fail_cases[$case_idx]="$disk2 $disk5";               (( case_idx = case_idx + 1 ))
fail_cases[$case_idx]="$disk5 $disk6";               (( case_idx = case_idx + 1 ))

# 3-disk failures (4 representative cases).
fail_cases[$case_idx]="$disk0 $disk1 $disk2";        (( case_idx = case_idx + 1 ))
fail_cases[$case_idx]="$disk0 $disk3 $disk6";        (( case_idx = case_idx + 1 ))
fail_cases[$case_idx]="$disk1 $disk3 $disk5";        (( case_idx = case_idx + 1 ))
fail_cases[$case_idx]="$disk4 $disk5 $disk6";        (( case_idx = case_idx + 1 ))

log_note "Total failure cases to test: $case_idx"

typeset -i case_num=0
while (( case_num < case_idx )); do
	typeset tcase="${fail_cases[$case_num]}"
	log_note "Test case $(( case_num + 1 ))/$case_idx: failing disks: $tcase"

	log_must zpool create -f $TESTPOOL $poolspec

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

	#
	# Punch holes in the target disk(s) to simulate failure.
	#
	for failed_disk in $tcase; do
		log_must punch_hole $((DD_BLOCK * 8)) \
			$((DD_BLOCK * (DD_COUNT - 128))) $failed_disk
	done

	#
	# Flush out the cache by exporting and re-importing.
	#
	log_must zpool export $TESTPOOL
	log_must zpool import -d $diskdir $TESTPOOL

	#
	# Verify all file checksums match.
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
		log_fail "$failedcount of $FILE_COUNT files had wrong" \
			"checksums after failing disks: $tcase"
	fi

	#
	# Run scrub and verify no errors.
	#
	log_must zpool scrub $TESTPOOL
	log_must wait_scrubbed $TESTPOOL

	#
	# Destroy pool for the next iteration.
	#
	log_must destroy_pool $TESTPOOL

	(( case_num = case_num + 1 ))
done

log_pass "AnyRAID raidz3:3 can survive having 1-3 failed disks"
