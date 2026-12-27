#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Print the installer that gets the packages from the APT repository.
set -euo pipefail
here=$(dirname "$(realpath "$0")")
version=$(dpkg-parsechangelog -l "$here/addon/debian/changelog" -S Version)
sed -n '/^__PAYLOAD__$/q;p' "$here/installer.sh" |
    sed -e "s/@BUNDLE@/$version/" -e "s/@SHA256@//" \
    -e "/^@PREF@$/{r $here/zfs/hybridzfs.pref
d}"
echo __KEYRING__
base64 "$here/addon/hybridzfs-archive-keyring.gpg"
