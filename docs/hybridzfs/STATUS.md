# HybridZFS status

Branch `hybridzfs/pve`, based on OpenZFS master 8596f6343.

| Target | Packages |
| --- | --- |
| Proxmox VE 9 | `2.4.99+hybrid6-1` and `hybridzfs-pve` 1.4.0, see [PROXMOX.md](PROXMOX.md) |
| Debian 13 | `2.4.99-1hybridzfs1`, see [TEST-NAS.md](TEST-NAS.md); built before the `hybridzfs/pve` changes |

**Experimental.  Not reviewed by anyone but its author.  Do not put data
you cannot lose on it.**  An independent review of the on-disk format
and the relocation code is required before any real-data use.

## What it does

| Capability | Command | Source |
| --- | --- | --- |
| Mixed-size mirror tiles | `zpool create P anymirror1 d1 d2 d3` | upstream master (AnyRAID) |
| Mixed-size parity | `zpool create P anyraidz1:2 d1 d2 d3 d4` | port of upstream PR #18406 (Paul Dagnelie) |
| Add a disk and spread data onto it | `zpool attach P anyraidz1-0 d5; zpool rebalance P` | PR #18406 + fixes here |
| Replace a disk (also with a larger one) | `zpool replace P d3 d6` | existing ZFS replace on AnyRAID children |
| Remove a disk (shrink the vdev) | `zpool contract P anyraidz1-0 d4` | PR #18406 + fixes here |
| Wait for relocation to finish | `zpool wait -t anyraid_relocate P` | added here |

Rebalance and contraction move tiles in the background, survive export
and power loss (the task list is in the MOS), and finish with a scrub of
the moved data before the old locations are released.

## Changes on top of the PR #18406 port

- `dsl_scan`: initialise the relocation setup argument; run the done
  callback exactly once.
- Rebalance and contraction: allow new allocations only in tiles that can
  still be mapped, take the space that cannot be used out of what the
  pool offers, and refuse to start when too little is left to write to.
  Up to `hybrid5`, a rebalance could suspend a pool with few tiles in
  use, because all space outside the tile being moved was blocked.  The
  pool then hung until a reset, without losing data.
- Import a pool that was filled up while a disk was being removed.
- No I/O with a lock held that the I/O itself needs, and no waiting for
  trim or initialize: both could hang a relocation, though never seen.
- Rebalance: move the fewest tiles that even out the free space.
- Contraction: free the space maps and flush-log entries of metaslabs
  beyond the new size; skip stale log entries on import (also in `zdb`).
- Relocation setup takes the vdev locks, looks up vdevs by guid inside
  the sync task, and disables metaslabs past the projected size before
  the contraction starts; `zpool attach` returns EBUSY during
  relocation.
- `zpool wait -t anyraid_relocate` waits through the final scrub; the
  start time is set when a relocation starts.
- `zpool status` tells a contraction from a rebalance, and shows tiles
  and progress, also as JSON.  The start time survives an import.
- `zpool rebalance`, `contract` and `online` accept vdev GUIDs.
- `zpool create` reports a disk that cannot be opened as such, not as
  too small.
- A disk replaced while a rebalance pauses can no longer leave the
  rebalance waiting forever.
- Relocation no longer makes the kernel log "Large kmem_alloc".
- `ztest` exercises anyraidz, attach/contract on AnyRAID, and scrubs
  after each relocation to check for errors.
- Packaging: install the new man pages; ship `sys/vdev_anyraid_impl.h`
  in the DKMS source.

## Testing done for Proxmox VE

Proxmox VE 9.3.1, installed from its ISO in a virtual machine with
ZFS on the boot disk and six virtual disks of 40 to 120 GB.

| What | Result |
| --- | --- |
| Clean install with `install.sh`, reboot | pass; 2.5 minutes on 4 cores, no compiler installed, HybridZFS active, nothing failed |
| `install.sh --uninstall`, reboot | pass; back on ZFS 2.4.4 of Proxmox VE. Refused while a mixed-size pool is imported |
| Power cut at 5 points of the install and 7 of an upgrade that brings a new kernel and its module | boots every time; running the same command again finishes it |
| Power cut at 11 points of the uninstall (1.2.1) | same |
| Upgrade from 1.2.1 to 1.3.0 through apt, reboot | pass; nothing compiled |
| Upgrade to a kernel that has no module yet | stopped, nothing changed; passes once the module is in the repository |
| Module test on kernels 7.0.14-35, 7.0.14-36 and 7.3.11-1 (see `repo/module-test.sh`) | pass; a damaged module is rejected |
| Install over a broken HybridZFS | pass |
| Pool of mixed disks from the web interface; add, replace and remove a disk, scrub, trim, with shares mounted | pass, checksums unchanged |
| SMB: read/write, read-only, guest and disabled users, wrong password, size limit, recycle bin | pass |
| NFS 3 and 4.2: mounts, read-only, trusted IDs, files edited from both SMB and NFS | pass |
| `apt dist-upgrade` with 52 packages, most from Proxmox, HybridZFS among them | pass |
| Upgrade from 1.3.0 to 1.4.0, with a new Proxmox kernel in the same upgrade, reboot | pass; moving data is refused until the reboot |
| *Migrate Pools* by clicking only, without empty disks: a mirror of 2 × 80 GB, RAIDZ1 of 4 × 60 GB and RAIDZ1 of 4 × 40 GB become one pool of all ten | pass; every file, volume, snapshot, owner and mode the same afterwards and after a reboot, scrub without errors |
| *Migrate Pools* into a new pool of empty disks, with clones, encryption, a linked guest, renamed datasets, shares and a running container; go back; discard; interrupted by a reset | pass |
| Upgrade to a fake pve-manager 9.4 | stopped, nothing changed; passes once a supporting HybridZFS is in the same upgrade |
| New kernel 7.3.11 through apt (1.2.0, module built on the node) | booted |
| Kernel whose module does not build | last working kernel stays selected, the web interface says so; undone afterwards |

The pool, share, pve-manager guard and 7.3.11 kernel runs were made with
1.2.0, before the relocation code changed.  Clients were the same machine.
Windows, macOS, Time Machine, clusters and real disks are untested.

The relocation code was changed again for `hybrid6`.  All 97 AnyRAID
tests of the ZFS Test Suite pass with it, in KVM guests with the debug
build.  Two are new: `anyraid_rebalance_few_tiles_pos` suspends the pool
with the code of `hybrid5`, and `anyraid_relocate_full_pos` fills the
pool while tiles are moved; it passed 17 more times in a loop.  Five
`ztest` runs (rebalance, contraction, `-K anyraidz`) pass as well.

## Testing done for the ZFS core

All of it on one x86_64 build host, Debian 13 headers 6.12.122, inside
disposable qemu TCG guests on sparse files.  No real disks, no real
hardware, no long soak.

### ZFS Test Suite (debug build, kernel module in a TCG guest)

All 95 AnyRAID tests: the 77 in `tests/functional/anyraid`, the Linux
one, and the 17 AnyRAID tests in `cli_root` (`zpool_add`,
`zpool_create`, `zpool_export`, `zpool_initialize`).  The per-test
timeout was raised to 3600 s because software-emulated (TCG) guests are
slow (one test took 45 minutes); nothing else in the suite was changed.

| Result | Tests |
| --- | --- |
| PASS | 95 of 95 |
| Fixed during the run | `anyraid_rebalance_002`: its disk sizes assumed the PR's older map header; resized for master's layout (test-only change) |
| Environment | `zpool_create` group cleanup could not run `parted` (not in the guest); all tests in the group passed |

Not run: the rest of ZTS (non-AnyRAID areas).  The changes outside
AnyRAID are small (`dsl_scan`, `spa_log_spacemap`, `zdb`, `zpool wait`),
but a full ZTS run is still owed before trusting it.

### ztest (userspace, debug)

Final campaign, after the last kernel-side fix (476cc26f7): three
contraction-heavy runs, two `-K anyraid` runs and one default run, all
rc=0.  `-K anyraidz` runs passed in the previous campaign, before that
fix, and were not repeated.  The earlier campaigns found three bugs
(attach into an AnyRAID child, an assertion in the contraction size
check, a wrong expected error), which are now fixed.

### Power-cut lab (kernel, TCG guest, `tools/hybridzfs-lab`)

anyraidz1:2 on 2G/2G/3G/4G disks, then:

1. offline a disk, write, online, resilver; zero 256 MiB inside a
   disk while exported, scrub repairs it;
2. attach a 4G disk, rebalance, **`kill -9` qemu mid-relocation**,
   import, resume to completion;
3. replace a 3G disk that holds tiles with a 6G disk;
4. contract a disk that holds tiles, **`kill -9` mid-relocation**,
   import, resume to completion; the disk leaves the vdev;
5. scrub; `zdb -bcc`: *No leaks (block sum matches space maps
   exactly)*; read-only import with one disk missing.

Every file's SHA-256 is checked after each step.

| Run | Build | Result |
| --- | --- | --- |
| lab4 | debug tree | PASS (no replace step yet) |
| lab5 | debug tree | PASS, cuts at 3 s and 10 s after arming |
| rel1 | **the packaged `zfs.ko` (DKMS build) and the packaged binaries** | PASS, cuts at 4 s and 6 s |

### Packages

22 `.deb` files, version `2.4.99-1hybridzfs1`, built with
`dpkg-buildpackage` from this branch.  The DKMS source package was
compiled against Debian 13 kernel headers 6.12.122+deb13-amd64
(release build; `modinfo` version 2.4.99-1hybridzfs1).  These
Debian packages have not been installed on a running Debian system.

### Style and licence checks

`cstyle`, `spdxcheck`, `testscheck`, `ztscheck`, `zstdcheck`,
`shellcheck`, `checkbashisms`: pass, and `mandoc` accepts the new man
pages.  `checkabi` (libabigail) reports only additions and enum growth;
no existing signature changed.

## Known limitations

- Feature GUIDs `org.hybridzfs:anyraid_raidz` and
  `org.hybridzfs:anyraid_relocate` are placeholders.  Pools created now
  may not import in any later version.
- A rebalance or the removal of a disk is refused with "out of space" when
  the pool could not go on writing while tiles are moved.  Until it is
  done, including the scrub, the space it holds back is not available.
- After a relocation the free tiles can be spread less evenly than
  before, and then form fewer stripes: some space is missing until the
  next rebalance or the next disk.
- Contraction or replace of a disk holding no tiles is a no-op that
  moves nothing.  That is correct, but it can look surprising: after a
  rebalance the smallest disks may hold no tiles at all.
- No real disks, no real hardware, no multi-day soak, no non-x86_64
  or FreeBSD build yet.
- The module is not signed, so Secure Boot has to be off.
- Every disk must be larger than 16 GiB.
- The mobile interface of Proxmox VE has no pool or share management.
