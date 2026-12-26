#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Build the signed APT repository and its web page:
#   build-site.sh RELEASES_DIR OUTPUT_DIR
# RELEASES_DIR has one directory per release with its .deb files and SHA256SUMS.
# The signing key is the only secret key in $GNUPGHOME.
set -euo pipefail
here=$(dirname "$(realpath "$0")")
in=$(realpath "$1"); out=$(realpath -m "$2")
suite=trixie
keyring=$here/../addon/hybridzfs-archive-keyring.gpg

rm -rf "$out"
mkdir -p "$out/apt/pool/main" "$out/apt/dists/$suite/main/binary-amd64"
for rel in "$in"/*/; do
	(cd "$rel" && sha256sum --quiet --check --ignore-missing SHA256SUMS)
	for deb in "$rel"*.deb; do
		name=$(basename "$deb")
		grep -qF " $name" "$rel/SHA256SUMS" ||
		    { echo "$name has no checksum"; exit 1; }
		# a published file never changes
		if [ -e "$out/apt/pool/main/$name" ]; then
			cmp "$deb" "$out/apt/pool/main/$name"
		else
			cp "$deb" "$out/apt/pool/main/"
		fi
	done
done

cd "$out/apt"
index=dists/$suite/main/binary-amd64/Packages
apt-ftparchive --md5=no --sha1=no --sha512=no packages pool/main >"$index"
gzip -9nk "$index"
xz -k "$index"
mkdir "$(dirname "$index")/by-hash"
mkdir "$(dirname "$index")/by-hash/SHA256"
apt-ftparchive --md5=no --sha1=no --sha512=no \
    -o APT::FTPArchive::Release::Origin=HybridZFS \
    -o APT::FTPArchive::Release::Label=HybridZFS \
    -o APT::FTPArchive::Release::Suite=$suite \
    -o APT::FTPArchive::Release::Codename=$suite \
    -o APT::FTPArchive::Release::Architectures=amd64 \
    -o APT::FTPArchive::Release::Components=main \
    -o APT::FTPArchive::Release::Acquire-By-Hash=yes \
    release "dists/$suite" >"$out/Release"
mv "$out/Release" "dists/$suite/Release"
for f in "$index" "$index.gz" "$index.xz"; do
	cp "$f" "$(dirname "$f")/by-hash/SHA256/$(sha256sum <"$f" | cut -d' ' -f1)"
done
gpg --batch --yes --digest-algo SHA512 --clearsign \
    -o "dists/$suite/InRelease" "dists/$suite/Release"
gpg --batch --yes --digest-algo SHA512 --armor --detach-sign \
    -o "dists/$suite/Release.gpg" "dists/$suite/Release"
gpg --batch --no-default-keyring --keyring "$keyring" --verify \
    "dists/$suite/InRelease"

cp "$keyring" "$out/hybridzfs-archive-keyring.gpg"
cp "$here/../addon/hybridzfs.sources" "$here/../zfs/hybridzfs.pref" "$out/"
"$here/../make-installer.sh" >"$out/install.sh"
version=$(awk '/^Package: / { p = $2 } /^Version: / && p == "hybridzfs-pve" { print $2 }' \
    "$index" | sort -V | tail -1)
zfs=$(awk '/^Package: / { p = $2 } /^Version: / && p == "zfsutils-linux" { print $2 }' \
    "$index" | sort -V | tail -1)
sed -e "s/@ADDON@/$version/" -e "s/@ZFS@/$zfs/" \
    -e "s/@PVE@/$(cat "$here/../addon/pve-supported")/" \
    "$here/index.html" >"$out/index.html"
touch "$out/.nojekyll"
