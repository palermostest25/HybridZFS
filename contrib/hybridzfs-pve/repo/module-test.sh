#!/bin/bash
# SPDX-License-Identifier: CDDL-1.0
# Boot a kernel in a virtual machine and use its ZFS module:
#   module-test.sh VMLINUZ MODULE_DIR TOOLS_ROOT
# Needs qemu-system-x86, busybox-static and cpio.  Uses KVM when it can.
set -uo pipefail
kernel=$1 modules=$2 tools=$(realpath "$3")
work=$(mktemp -d /var/tmp/hzfs-test.XXXXXX)
trap 'rm -rf "$work"' EXIT
root=$work/root
mkdir -p "$root"/{bin,proc,sys,dev,tmp,etc,run,lib64,lib/x86_64-linux-gnu}
cp "$(command -v busybox)" "$root/bin/"
cp "$modules"/{spl,zfs}.ko "$root/"
export LD_LIBRARY_PATH=$tools/usr/lib/x86_64-linux-gnu
for bin in zpool zfs; do
	file=$(find "$tools" -path "*/sbin/$bin" -type f | head -1)
	cp "$file" "$root/bin/" || exit 1
	ldd "$file" | grep 'not found' && exit 1
	ldd "$file" | grep -o '/[^ ]*' | while read -r lib; do
		cp -Ln "$lib" "$root/lib/x86_64-linux-gnu/"
	done
done
# loaded at run time by pthread_exit()
cp -L /lib/x86_64-linux-gnu/libgcc_s.so.1 "$root/lib/x86_64-linux-gnu/" || exit 1
cp -L /lib64/ld-linux-x86-64.so.2 "$root/lib64/"
cat >"$root/init" <<'EOI'
#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin LD_LIBRARY_PATH=/lib/x86_64-linux-gnu
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
mount -t tmpfs -o size=80% tmp /tmp
ln -s /proc/self/mounts /etc/mtab
finish() { echo "MODULE-TEST: $*"; sync; poweroff -f; }
run() { echo "+ $*"; "$@" || finish "FAILED: $*"; }
uname -r
# what the kernel said while booting is not about the module
dmesg -c >/dev/null
run insmod /spl.ko
run insmod /zfs.ko
run zfs version
i=0
for size in 18 20 26 34; do
	i=$((i + 1)); run truncate -s ${size}G /tmp/d$i
done
run truncate -s 34G /tmp/d5
run zpool create -O compression=off -O mountpoint=/t t anyraidz1:2 /tmp/d1 /tmp/d2 /tmp/d3 /tmp/d4
run dd if=/dev/urandom of=/t/a bs=1M count=200
run sync
sum=$(sha256sum </t/a)
run zfs snapshot t@s
run zpool export t
# one disk away: the data has to come from parity
run mkdir /tmp/away
run mv /tmp/d3 /tmp/away/
run zpool import -d /tmp t
[ "$(sha256sum </t/a)" = "$sum" ] || finish "FAILED: wrong data without a disk"
run zpool status -g t
guid=$(zpool status -g t | awk '$2 == "UNAVAIL" { print $1; exit }')
run zpool replace -w t "$guid" /tmp/d5
run zpool scrub -w t
run zpool status -v t
zpool status t >/tmp/status
grep -q 'errors: No known data errors' /tmp/status || finish "FAILED: errors"
[ "$(zpool list -Ho health t)" = ONLINE ] || finish "FAILED: not online"
run zpool export t
run zpool import -d /tmp t
[ "$(sha256sum </t/a)" = "$sum" ] || finish "FAILED: wrong data"
run zpool destroy t
run rmmod zfs
run rmmod spl
dmesg >/tmp/dmesg
grep -q 'ZFS: Loaded module' /tmp/dmesg || finish "FAILED: no kernel messages"
grep -E 'BUG|Oops|WARNING|VERIFY|PANIC|Call Trace' /tmp/dmesg && finish "FAILED: kernel messages"
finish PASSED
EOI
chmod +x "$root/init"
(cd "$root" && find . | cpio -o -H newc --quiet | gzip -1) >"$work/initrd" || exit 1
accel=(-accel tcg -cpu max)
limit=1800
if [ -w /dev/kvm ]; then
	accel=(-accel kvm -cpu host)
	limit=600
fi
timeout "$limit" qemu-system-x86_64 -machine q35 "${accel[@]}" -smp 2 -m 3072 \
    -kernel "$kernel" -initrd "$work/initrd" -nodefaults -no-reboot \
    -display none -serial stdio \
    -append 'console=ttyS0 panic=-1 quiet' </dev/null >"$work/out" 2>&1
if grep -q '^MODULE-TEST: PASSED' "$work/out"; then
	echo "module test passed ($(uname -m), ${accel[1]})"
	exit 0
fi
tail -n 80 "$work/out"
echo "module test FAILED"
exit 1
