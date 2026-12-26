# Trying HybridZFS on plain Debian

For Proxmox VE, use [PROXMOX.md](PROXMOX.md) instead: it has an
installer and a web interface.  This page is about the Debian packages
and the command line.

HybridZFS is OpenZFS master plus AnyRAID with parity (`anyraidzP:D`),
adding a disk with rebalance, and removing a disk (contraction).  It is
experimental.  **Use it only on a machine and disks whose data you can
lose.**  See [STATUS.md](STATUS.md) for what has been tested and what is
known not to work yet.

## What you need

- A spare amd64 machine (or VM with passed-through disks) running
  **Debian 13 (trixie)** with its stock kernel.
- **Not a machine with pools you care about.**  The packages replace
  `zfsutils-linux` and the ZFS kernel module.  These packages are not
  for Proxmox VE: apt would remove `proxmox-ve` to make room.
- Several disks, ideally of different sizes, that may be wiped.
- Kernel headers and DKMS, so the module builds for your kernel:

```sh
sudo apt install linux-headers-$(uname -r) dkms build-essential
```

## Install

Copy the `*.deb` files and `SHA256SUMS` to the test machine, then:

```sh
sha256sum -c SHA256SUMS
sudo apt install ./openzfs-libnvpair3_*.deb ./openzfs-libzfs7_*.deb \
    ./openzfs-libzpool7_*.deb ./openzfs-libzfsbootenv1_*.deb \
    ./openzfs-zfsutils_*.deb ./openzfs-zfs-zed_*.deb \
    ./openzfs-zfs-dkms_*.deb
```

Leave out `openzfs-zfs-initramfs` and `openzfs-zfs-dracut` unless you
boot from ZFS (you should not, on a test machine).  `openzfs-zfs-test`
holds the ZFS Test Suite if you want to run it.

The DKMS package builds the module for your running kernel during
install; this takes a few minutes.  Then check:

```sh
sudo modprobe zfs
zfs version              # zfs-2.4.99-1hybridzfs1 and zfs-kmod-2.4.99-1hybridzfs1
zpool upgrade -v | grep anyraid
```

If `dkms status` shows a build failure, keep `/var/lib/dkms/zfs/*/build/make.log`.

## Pool format warning

A pool with an AnyRAID vdev uses the features `com.klarasystems:anyraid`,
`org.hybridzfs:anyraid_raidz` and, during a rebalance or contraction,
`org.hybridzfs:anyraid_relocate`.  **No released OpenZFS can import
such a pool**, and only this fork knows the `org.hybridzfs` features.
Their GUIDs are placeholders and may change before any upstream
release, which would make test pools unimportable by later versions.
Treat every test pool as disposable.

## Trying it

Use `/dev/disk/by-id/` names on real hardware.

```sh
# Parity 1, 2 data columns per stripe, disks of mixed sizes.
sudo zpool create tank anyraidz1:2 /dev/disk/by-id/A /dev/disk/by-id/B \
    /dev/disk/by-id/C /dev/disk/by-id/D
zpool status tank          # the vdev is named anyraidz1:2-0
zpool list -v tank

# Add a disk, then move tiles onto it.
sudo zpool attach tank anyraidz1:2-0 /dev/disk/by-id/E
sudo zpool rebalance tank anyraidz1:2-0
zpool status tank          # "rebalance: ... in progress"
sudo zpool wait -t anyraid_relocate tank   # copy, verifying scrub, done

# Replace a disk with a larger one.
sudo zpool replace tank /dev/disk/by-id/C /dev/disk/by-id/F
sudo zpool wait -t resilver tank
sudo zpool online -e tank /dev/disk/by-id/F

# Remove a disk: its tiles move to the others, then it leaves the pool.
sudo zpool contract tank anyraidz1:2-0 /dev/disk/by-id/D
sudo zpool wait -t anyraid_relocate tank
```

Other layouts: `anymirror1` (two copies), `anyraidz2:4` (parity 2,
4 data columns).  A vdev needs at least parity + data disks
(3 for `anyraidz1:2`), and a contraction cannot take it below that.  The tile size is 1/64 of the smallest disk,
at least 16 GiB (`vdev_anyraid_min_tile_size`), rounded up to a power of
two; every disk must hold at least one tile.

A rebalance or contraction survives export, reboot and power loss; it
resumes on import.  Until the scrub that follows it finishes, the old
copies of moved tiles stay reserved, so free space is lower than the
final value.

## Useful things to test

- Pull a disk (or `zpool offline`) during normal use, during a rebalance
  and during a contraction; put it back or replace it.
- Cut power during a rebalance and during a contraction; import again.
- Fill the pool close to full, then add a disk and rebalance.
- `zpool scrub` after every step; `zpool status -v` must show no errors.
- Keep checksums of your test data (`sha256sum`) and compare after each
  step.

## When something goes wrong

Please keep:

```sh
zpool status -v; zpool events -v; zpool history -il
cat /proc/spl/kstat/zfs/dbgmsg
sudo dmesg
sudo zdb -e --anyraid-map tank      # pool exported
```

## Removing it

```sh
sudo zpool export -a
sudo apt remove 'openzfs-*'
```

Pools created with AnyRAID vdevs cannot then be imported.
