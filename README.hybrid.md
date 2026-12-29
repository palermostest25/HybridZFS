# HybridZFS

An experimental OpenZFS fork for pools built from disks of different
sizes, with parity, that can grow and shrink one disk at a time:

```sh
zpool create tank anyraidz1:2 sda sdb sdc sdd   # mixed sizes, 1 parity
zpool attach tank anyraidz1-0 sde               # add a disk
zpool rebalance tank                            # spread data onto it
zpool replace tank sdb sdf                      # swap in a bigger disk
zpool contract tank anyraidz1-0 sdc             # remove a disk
zpool wait -t anyraid_relocate tank
```

It is OpenZFS master plus AnyRAID (Klara Systems, upstream), a port of
upstream PR #18406 by Paul Dagnelie (parity, rebalance, contraction),
and fixes from testing.  Everything else is unchanged OpenZFS.

- [docs/hybridzfs/STATUS.md](docs/hybridzfs/STATUS.md): what works, what
  was tested and the known limitations.
- [docs/hybridzfs/PROXMOX.md](docs/hybridzfs/PROXMOX.md): Proxmox VE 9
  with pool management, SMB and NFS shares, and moving old pools into a
  new one, in its web interface.
- [docs/hybridzfs/TEST-NAS.md](docs/hybridzfs/TEST-NAS.md): installing
  the Debian packages on a disposable test machine.
- [tools/hybridzfs-lab/](tools/hybridzfs-lab/): the build and test scripts.

**Not for data you care about.**  The pool format uses placeholder
feature GUIDs and has had no independent review.
