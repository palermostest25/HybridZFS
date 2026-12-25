# HybridZFS lab tools

These are the scripts used to test this branch.  They are kept for
review and reproduction, not as a supported interface.  Several contain
hard-coded paths under `/home/t3/HybridZFS-Lab`; adjust them before use
elsewhere.

**Run them only on a disposable build host.**  The VM scripts create,
destroy and power-cut pools on sparse files inside a throwaway qemu
guest; they never touch host disks.  Nothing here installs anything.

| File | Purpose |
| --- | --- |
| `run` | Boot a TCG qemu guest with a busybox initramfs, share the host `/usr` read-only and a copy of the built tree, then run ZTS: `run NAME "<zfs-tests.sh args>"`, e.g. `run ar "-T anyraid"`. |
| `ar-runfiles` | `ZTS_PREP` hook for `run`: writes `ar-a`/`ar-b`/`ar-c` runfiles covering every AnyRAID test (split for two guests, longer timeout for TCG). |
| `init` | The guest's `/init`: mounts the 9p shares, installs shims, loads the built `spl.ko`/`zfs.ko`, runs ZTS or `lab.sh`. |
| `sudo`, `xxh128sum` | Shims bind-mounted in the guest (passthrough `sudo`; `xxh128sum` via `sha256sum`). |
| `lab.sh` | Kernel lab inside the guest: anyraidz1:2 on mixed-size disks, offline/online, on-disk corruption + scrub repair, attach + rebalance, replace, contraction, `zdb -bcc` leak check, degraded read-only import. |
| `lab-run` | Host driver for `lab.sh`: boots the guest per phase and `kill -9`s qemu at a random moment after the guest arms a power cut mid-relocation.  `LAB_TREE=<dir> lab-run NAME` tests another tree, such as one assembled from the packaged `zfs.ko` and binaries. |
| `zt-campaign.sh` | Runs `ztest` lanes (default, `-K anyraid`, `-K anyraidz`, contraction-heavy) in parallel and keeps failing run directories. |
| `build-debs.sh` | Builds the Debian packages from the working tree with a private toolchain prefix, then checks the DKMS source compiles against Debian 13 headers and writes `SHA256SUMS`. |
| `env` | Toolchain environment sourced by `build-debs.sh` (copied to `$S/env`): autotools, debhelper and headers unpacked into a private prefix. |
