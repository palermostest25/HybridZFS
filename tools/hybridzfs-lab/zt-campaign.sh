#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Disposable userspace ztest campaign; all state under scratch/zt.
cd /home/t3/HybridZFS-Lab/scratch
run() { # name args...
	local n=$1; shift
	local Z=$PWD/zt/$n
	rm -rf "$Z"; mkdir -p "$Z"
	local rc=0
	(cd "$Z" && ulimit -c 0 && timeout 2400 ../../anyraid/ztest -VV "$@" -f "$Z" > "$Z/out.txt" 2>&1) || rc=$?
	echo "$n rc=$rc"
	grep -E "scrub check complete|child died|ASSERT|VERIFY|kill rate" "$Z/out.txt" | head -4
	if [ $rc = 0 ]; then cp "$Z/out.txt" "zt/$n.out.txt"; rm -rf "$Z"; fi
}
lane1() { for i in 1 2; do run c$i -c -T 300; done; run am1 -K anymirror -T 300; }
lane2() { run c3 -c -T 300; run am2 -K anymirror -T 300; run b1 -b -T 300; }
lane1 > zt/lane1.log 2>&1 &
lane2 > zt/lane2.log 2>&1 &
wait
echo CAMPAIGN DONE
cat zt/lane1.log zt/lane2.log
