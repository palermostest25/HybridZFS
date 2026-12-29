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
# https://opensource.org/licenses/CDDL-1.0.
#

. $STF_SUITE/include/libtest.shlib
. $STF_SUITE/tests/functional/anyraid/anyraid_common.kshlib

#
# DESCRIPTION:
# Filling the pool during a rebalance or a contraction fails with ENOSPC and
# never suspends the pool.  All space is available again afterwards.
#
# STRATEGY:
# 1. Fill an anyraidz1:2 pool of 3 disks almost completely
# 2. Attach a disk, so that most of its tiles are taken by the rebalance
# 3. Write until the pool is full, over and over, while it is rebalanced
# 4. Export and import the pool while it is being rebalanced
# 5. Verify that the pool is never suspended, the data, and the space
# 6. Do the same with a contraction of a pool that is not full yet
#

verify_runnable "global"

function cleanup
{
	stop_writing
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	set_tunable64 ANYRAID_MIN_TILE_SIZE 1073741824
	set_tunable64 ANYRAID_RELOCATE_MAX_BYTES_PAUSE 0
	rm -f $TEST_BASE_DIR/vdev_file.{0,1,2,3}
}

# Not enough space is free as long as too much data waits to be written
function retry
{
	typeset -i try
	for (( try = 0; try < 60; try++ )); do
		"$@" && return 0
		sleep 1
	done
	return 1
}

typeset writer=
function start_writing
{
	touch $TEST_BASE_DIR/writing
	while [[ -e $TEST_BASE_DIR/writing ]]; do
		file_write -o create -b 1048576 -c 1500 -d 'R' \
			-f /$TESTPOOL/churn
		zpool sync $TESTPOOL
		rm -f /$TESTPOOL/churn
		sleep 1
	done >/dev/null 2>&1 &
	writer=$!
}

function stop_writing
{
	rm -f $TEST_BASE_DIR/writing
	[[ -n $writer ]] && wait $writer
	writer=
}

function verify_data
{
	typeset -i i
	for (( i = 0; i < files; i++ )); do
		[[ "$(xxh128digest /$TESTPOOL/file.$i)" == "${cksums[$i]}" ]] \
			|| log_fail "file.$i changed"
	done
	log_must zpool scrub -w $TESTPOOL
	log_must check_pool_status $TESTPOOL "errors" "No known data errors"
}

# Available space, after everything that was freed is really free
function space
{
	zpool sync $TESTPOOL
	zpool sync $TESTPOOL
	zpool sync $TESTPOOL
	get_prop available $TESTPOOL
}

# The space must be the same after an import, but for a few MiB
function same_space
{
	typeset -li diff=$(( $1 - $2 ))
	(( diff < 0 )) && diff=$(( -diff ))
	(( diff < 64 * 1048576 )) || log_fail "Space was $1, is now $2"
	log_note "Space $1, after an import $2"
}

log_assert "Filling the pool while tiles are moved does not suspend it"
log_onexit cleanup

log_must truncate -s 1G $TEST_BASE_DIR/vdev_file.{0,1,2,3}
set_tunable64 ANYRAID_MIN_TILE_SIZE 67108864

log_must create_pool $TESTPOOL anyraidz1:2 $TEST_BASE_DIR/vdev_file.{0,1,2}
typeset -i files=0
typeset -a cksums
while (( files < 100 )); do
	typeset -li avail=$(space)
	(( avail < 250 * 1048576 )) && break
	log_must file_write -o create -b 1048576 -c 100 -d 'R' \
		-f /$TESTPOOL/file.$files
	cksums[$files]=$(xxh128digest /$TESTPOOL/file.$files)
	(( files = files + 1 ))
done

log_must zpool attach $TESTPOOL anyraidz1-0 $TEST_BASE_DIR/vdev_file.3
start_writing
wait_relocated $TESTPOOL "retry zpool rebalance $TESTPOOL"
stop_writing
log_must zpool sync $TESTPOOL
verify_data

typeset -li after=$(space)
log_must zpool export $TESTPOOL
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL
same_space $after $(space)
log_must test $after -gt $(( 400 * 1048576 ))

# The same with a disk being removed, which is interrupted by an export.  Tiles
# that were used once are never given back, so this takes a new pool.
log_must destroy_pool $TESTPOOL
log_must create_pool $TESTPOOL anyraidz1:2 $TEST_BASE_DIR/vdev_file.{0,1,2,3}
files=0
while (( files < 10 )); do
	log_must file_write -o create -b 1048576 -c 100 -d 'R' \
		-f /$TESTPOOL/file.$files
	cksums[$files]=$(xxh128digest /$TESTPOOL/file.$files)
	(( files = files + 1 ))
done
log_must zpool sync $TESTPOOL
log_must set_tunable64 ANYRAID_RELOCATE_MAX_BYTES_PAUSE 52428800
log_must zpool contract $TESTPOOL anyraidz1-0 $TEST_BASE_DIR/vdev_file.1
start_writing
sleep 10
stop_writing
[[ "$(get_pool_prop health $TESTPOOL)" == "ONLINE" ]] || \
	log_fail "The pool is $(get_pool_prop health $TESTPOOL)"
log_must set_tunable64 ANYRAID_RELOCATE_MAX_BYTES_PAUSE 0
log_must zpool export $TESTPOOL
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL
start_writing
wait_relocated $TESTPOOL true
stop_writing
log_must zpool sync $TESTPOOL
log_mustnot eval "zpool status $TESTPOOL | grep -q vdev_file.1"
verify_data

after=$(space)
log_must zpool export $TESTPOOL
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL
same_space $after $(space)

log_pass "Filling the pool while tiles are moved does not suspend it"
