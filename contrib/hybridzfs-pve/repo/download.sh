#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Download the packages of the releases: download.sh OUTPUT_DIR
# Every HybridZFS release, but only the newest two with kernel modules.
# Needs GH_REPO, and GH_TOKEN for gh.
set -euo pipefail
out=$1
mkdir -p "$out"
tags=$(gh release list --limit 1000 --exclude-drafts --json tagName --jq '.[].tagName')
{
	grep '^hybridzfs-[0-9]' <<<"$tags"
	grep '^hybridzfs-modules-' <<<"$tags" | sort -V | tail -n 2 || :
} | while read -r tag; do
	gh release download "$tag" --dir "$out/$tag" --pattern '*.deb' \
	    --pattern SHA256SUMS
done
