# HybridZFS on Proxmox VE 9

Turns a Proxmox VE 9 node into a NAS: ZFS pools from disks of different
sizes, managed in the normal Proxmox VE web interface, a way to move old
pools to them, and SMB and NFS shares.  The packages come from an APT
repository, so they update together with the rest of the node.

**This is experimental.  Use it for data you also have somewhere else.**
See [STATUS.md](STATUS.md) for what has been tested.

## Install

1. Install Proxmox VE 9 from its ISO, on a disk of its own.  Turn
   **Secure Boot off** in the BIOS setup.  Any file system works for the
   boot disk.
2. As root on the node (Node > Shell works):

   ```sh
   curl -fsSL https://palermostest25.github.io/HybridZFS/install.sh -o hybridzfs.sh
   bash hybridzfs.sh
   ```

   It checks the node first and asks before it changes anything.
   Nothing is compiled on the node: the kernel module comes prebuilt.  If
   there is none for the installed kernel, a newer Proxmox kernel is
   installed as well.
3. Reboot, then reload the web interface with Ctrl+Shift+R.

Needed: an x86-64 CPU, 2 GB of free space on `/`, an internet connection,
and preferably 4 GB of memory or more.  A node without a subscription is
switched to the free Proxmox repository.

`--check` only looks at the node.  The log is
`/var/log/hybridzfs-install.log`.

### Adding the repository yourself

```sh
curl -fsSL https://palermostest25.github.io/HybridZFS/hybridzfs-archive-keyring.gpg \
  -o /usr/share/keyrings/hybridzfs-archive-keyring.gpg
curl -fsSL https://palermostest25.github.io/HybridZFS/hybridzfs.sources \
  -o /etc/apt/sources.list.d/hybridzfs.sources
curl -fsSL https://palermostest25.github.io/HybridZFS/hybridzfs.pref \
  -o /etc/apt/preferences.d/hybridzfs.pref
apt update
apt install hybridzfs-pve
```

This leaves the checks to you: Secure Boot off, and a Proxmox repository
that works.  Once the repository is there, an ordinary upgrade of the node
installs HybridZFS too.

## Create a pool

Node > Disks > ZFS > Create: ZFS.

- Disks that were used before (by QTS, for example) are not offered.  Wipe
  them first: Node > Disks, select the disk, Wipe Disk.
- Choose one of the *Mixed sizes* levels.  RAIDZ survives the loss of any
  one disk, RAIDZ2 any two, RAIDZ3 any three.  Mirror and 3-way Mirror
  keep two and three copies.
- The dialog shows the usable space for the disks you selected.  *Data
  Disks* is the number of data disks per stripe: more give more space,
  fewer leave room to remove disks later.
- *Add Storage* makes the pool available for VMs and containers as well.

The other levels are the standard ZFS ones and make pools as usual.

## Move old pools into one

Node > Disks > ZFS > *Migrate Pools* moves everything from one or more
pools into another one: datasets, volumes of guests, snapshots, clones and
settings.  The old pools can have any layout.

The dialog looks at the pools and empty disks, and suggests the order that
ends with all disks in one pool with the most space.  With enough empty
disks that is one step.  Without, one old pool is first moved into the free
space of another, and its disks start the new pool.  The first step is
filled in; open the dialog again for the next one.  Before you start, it
shows where everything goes, what gets a new name because two pools use the
same one, which guests restart, and whether the space is enough.

1. **Copy.**  The old pools stay in use.  This can take days; after a reboot
   or an error, *Continue* goes on where it stopped.
2. **Switch over.**  Guests and shares that use the old pools stop, the last
   changes are copied, and everything starts again on the new pool.  Folders
   keep their paths (`/tank/media` stays `/tank/media`), and storages and
   shares keep their names.  The old pools are exported, not changed.  If
   anything fails, the old pools are used again.
3. **Check.**  A scrub reads the whole new pool.  Meanwhile, look whether
   everything is there.  *Go Back* returns to the old pools; what was
   written after the switch then stays behind on the new one.
4. **Erase Old Pool.**  Only after the scrub found no errors, and only after
   you typed the name of the pool.  It can add the disks to the new pool.
   There is no way back after this.
5. **Finish** removes the snapshots that the migration needed.

Clear the tick at *Switch over to the new pool when everything is copied* to
do step 2 at a time of your choice.

Good to know:

- A copy in the same machine is not a backup.  Have one before you erase.
- The pool that Proxmox VE boots from cannot be moved.
- Guests that ignore a shutdown stop the switch.  Shut them down yourself
  first.  Guests under HA have to be removed from HA first.
- NFS clients have to mount their shares again after the switch.
- Encrypted datasets are copied without unlocking them.  Afterwards each one
  has to be unlocked by itself, unless its key is in a file.
- Bookmarks, holds and `zfs allow` permissions are not copied.
- `/etc/fstab`, cron jobs and scripts that name a dataset (not a folder)
  have to be changed by hand.
- The state is in `/etc/hybridzfs/migration.json`.

## Add, replace or remove a disk

Select the pool and click *Manage Disks*.

| Button | What happens |
| --- | --- |
| Add Disk | The disk joins the pool and existing data is spread onto it. |
| Replace Disk | The new disk takes the place of the selected one. Use a larger one to grow the pool. |
| Remove Disk | Data is moved off the disk, then it leaves the pool. Unplug it once it has disappeared from the list. |
| Rebalance | Spreads the data evenly over all disks. |
| Scrub | Checks all data and repairs it. Proxmox VE also does this every month. |

Moves run in the background, and the pool stays in use.  They continue
after a reboot or a power failure.  Adding, replacing with a disk of the
same size or larger, and removing are possible while enough disks remain:
at least data + parity disks.

## File shares

Node > File Shares.  A share works over SMB (Windows, macOS, phones), NFS
(Linux, media players) or both at once.

For SMB, add a user on *SMB Users* first.  These users exist only for file
access; they cannot log in to the node or the web interface.

Then add a share on *Shares*.  By default it gets a ZFS dataset of its
own, so it can have a size limit.  An existing folder can be shared too.
The *Address* column shows what to enter on the client.

SMB shares can keep deleted files in `.recycle`, act as a Time Machine
target, or allow guests.  `.recycle` is not emptied automatically: delete
its contents over SMB to get the space back.  Windows, macOS and Linux
find the server in the network view.

NFS has no passwords.  *NFS Clients* says which networks, addresses or
host names may connect; the network of the node is filled in.  By default
everyone writes as one account (`smbshare`), so NFS clients and SMB users
can change each other's files.  "Trust user IDs" keeps the IDs the client sends,
including root, which some backup tools need.  To mount a share on Linux:

```sh
sudo mount -t nfs NODE:/tank/media /mnt
```

*Connections* shows who is connected.  If the Proxmox VE firewall is on,
allow the `SMB` macro and TCP port 2049 for NFS version 4.

The settings are kept in `/etc/hybridzfs/shares.json`.  Your own additions
to `/etc/samba/smb.conf` and `/etc/exports` are left alone.

## Updates

Update Proxmox VE as usual, in the web interface or with
`apt dist-upgrade`.  HybridZFS updates are in the same list.

- An update to a Proxmox VE series that the installed HybridZFS does not
  support (9.4 while it supports up to 9.3, for example) stops before any
  package changes, and says so.  Once a HybridZFS that supports it is out,
  both go in with the same upgrade.  The message also shows how to install
  only the other updates, and how to go ahead anyway.
- The web interface additions load through the extension directory of
  Proxmox VE.  No Proxmox file is changed, so updates do not remove them.
- The HybridZFS packages are pinned, so a newer ZFS from Proxmox does not
  replace them.
- The kernel modules come prebuilt in the package `hybridzfs-modules`.
  GitHub looks for new Proxmox kernels every three hours, builds the module,
  boots that kernel in a virtual machine, and tests the module on a
  mixed-size pool there.  Only modules that pass are published.
- An upgrade to a kernel that has no module yet stops before any package
  changes.  Refresh and upgrade again a few hours later.  If you go ahead
  anyway, the node keeps starting the last kernel that has a module.
- For a kernel that Proxmox VE does not ship, install the packages that
  `hybridzfs-dkms` suggests; the module is then built on the node.

A release upgrade to Proxmox VE 10 needs a matching HybridZFS first.

### Known limits of the pool format

No released OpenZFS can read a mixed-size pool, and the format may still
change: a later HybridZFS may need such a pool to be made again.

Do not run `zpool upgrade` on the pool that Proxmox VE boots from.

## Remove

```sh
bash hybridzfs.sh --uninstall
```

This goes back to the ZFS packages of Proxmox VE.  It refuses while a
mixed-size pool exists, because only HybridZFS can read those.  If it is
interrupted, run it again.  Update to 1.2.1 or later first: with 1.2.0, a
power cut during the removal could leave the node unable to boot.

## When something goes wrong

- *Disks > ZFS shows a yellow message*: it says which kernel has no module.
  Install all updates and reboot.  `journalctl -t hybridzfs` has details.
- *The panel is missing*: reload with Ctrl+Shift+R, then look at
  `journalctl -u pveproxy -u pvedaemon | grep HybridZFS`.
- *A share does not work*: `journalctl -u smbd -u nfs-server`,
  `testparm -s` and `exportfs -s`.

For a report, keep `zpool status -v`, `zpool history -il`, `dmesg`,
`/proc/spl/kstat/zfs/dbgmsg` and `/var/log/hybridzfs-install.log`.

## On phones

The mobile interface of Proxmox VE has no pool or share management.  Use
the desktop interface ("request desktop site").
