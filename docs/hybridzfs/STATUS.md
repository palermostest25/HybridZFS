# HybridZFS status

Branch `hybridzfs/anyraid`, based on OpenZFS master 8596f6343.
Package version `2.4.99-1hybridzfs1`.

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
- Rebalance: restrict new allocations to tiles that can still be mapped,
  so a rebalance cannot run the vdev out of tile slots.
- Contraction: free the space maps and flush-log entries of metaslabs
  beyond the new size; skip stale log entries on import (also in `zdb`).
- Relocation setup takes the vdev locks, looks up vdevs by guid inside
  the sync task, and disables metaslabs past the projected size before
  the contraction starts; `zpool attach` returns EBUSY during
  relocation.
- `zpool wait -t anyraid_relocate` waits through the final scrub; the
  start time is set when a relocation starts.
- `ztest` exercises anyraidz, attach/contract on AnyRAID, and scrubs
  after each relocation to check for errors.
- Packaging: install the new man pages; ship `sys/vdev_anyraid_impl.h`
  in the DKMS source.

## Testing done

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
(release build; `modinfo` version 2.4.99-1hybridzfs1).  It has not been
installed through `apt`/`dkms` on a real Debian system.

### Style and licence checks

`cstyle`, `spdxcheck`, `testscheck`, `ztscheck`, `zstdcheck`,
`shellcheck`, `checkbashisms`: pass.  `mancheck` ran without
`mandoc` installed, so man pages were not linted.  `make checkabi` was
not run (no libabigail).  Commit messages are within 72 columns.

## Known limitations

- Feature GUIDs `org.hybridzfs:anyraid_raidz` and
  `org.hybridzfs:anyraid_relocate` are placeholders.  Pools created now
  may not import in any later version.
- The relocation start time is not persisted; after an import it counts
  from the import.
- The rebalance allocation restriction keeps a heuristic margin
  (`2 * spa_alloc_count` stripes).  A pool that is nearly full may still
  hit ENOSPC during rebalance.
- Trim and initialize may wait while relocation has many metaslabs
  disabled.
- The `libzfs` ABI changes (new enum values) need review against
  `lib/libzfs/libzfs.abi`; `make checkabi` was not run (no libabigail).
- Contraction or replace of a disk holding no tiles is a no-op that
  moves nothing.  That is correct, but it can look surprising: after a
  rebalance the smallest disks may hold no tiles at all.
- `zpool status` reports a finished contraction as
  `rebalance: rebalanced ...`; the status structure does not record
  which kind of relocation finished.
- No real disks, no real hardware, no multi-day soak, no non-x86_64
  or FreeBSD build yet.
- The packages conflict with Debian's `zfsutils-linux` and are not for
  Proxmox VE.
