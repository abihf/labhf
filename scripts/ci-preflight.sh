#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# CI: check that the runner can do what the build and the QEMU test need,
# before spending an hour on either. Runs as the runner user (uses sudo) after
# podman's storage is configured. Reports every problem, then fails.
set -uo pipefail
fail=0
ok()  { echo "ok   $*"; }
bad() { echo "::error::runner: $*"; fail=1; }
check() { local name=$1 out; shift; if out=$("$@" 2>&1); then ok "$name"; else bad "$name"; printf '%s\n' "$out" | tail -n 15 | sed 's/^/     | /'; fi; }

echo "kernel: $(uname -r); virt: $(systemd-detect-virt 2>/dev/null || echo unknown); cpus: $(nproc); mem: $(free -g | awk '/Mem:/{print $2}')G"
grep -E 'Cap(Eff|Bnd)' /proc/self/status | sed 's/^/self /'
sudo grep -E 'CapEff' /proc/self/status | sed 's/^/sudo /' || true
df -h / /mnt /mnt/containers 2>/dev/null

# KVM (the QEMU test refuses to run without it)
[[ -e /dev/kvm ]] && ok "/dev/kvm exists" || bad "no /dev/kvm: the profile needs nested virtualization"
[[ -e /dev/kvm ]] && { sudo chmod 666 /dev/kvm; check "/dev/kvm usable" test -r /dev/kvm -a -w /dev/kvm; }

# privileges: pivot_root/mounts (podman), loop devices (vm-install.sh)
capeff=$(sudo awk '/CapEff/{print $2}' /proc/self/status)
(( (0x$capeff >> 21) & 1 )) && ok "CAP_SYS_ADMIN" || bad "no CAP_SYS_ADMIN: runner is not privileged (container.privileged=true)"
check "mount namespace"   sudo unshare -m true
check "tmpfs mount"       sudo bash -c 'd=$(mktemp -d) && mount -t tmpfs none "$d" && umount "$d" && rmdir "$d"'
[[ -e /dev/loop-control ]] && ok "/dev/loop-control" || bad "no /dev/loop-control"
check "loop device"       sudo bash -c 'f=$(mktemp) && truncate -s 1M "$f" && l=$(losetup --show -f "$f") && losetup -d "$l"; rc=$?; rm -f "$f"; exit $rc'

# partitions on a loop device get a device node (vm-install.sh, systemd-repart)
check "loop partition nodes in devtmpfs" sudo bash -c '
    d=/run/preflight-dev; f=$(mktemp); trap "umount $d 2>/dev/null; rmdir $d; rm -f $f" EXIT
    truncate -s 64M "$f"; echo "label: gpt
size=16M" | sfdisk -q "$f" || exit 1
    mkdir -p $d && mount -t devtmpfs devtmpfs $d || exit 1
    l=$(losetup --show -fP "$f") || exit 1
    sleep 1; ok=1; [[ -b $d/${l#/dev/}p1 ]] || ok=0
    losetup -d "$l"; (( ok ))'

# the ESP is vfat: the kernel must mount it (vm-install.sh)
echo "filesystems: $(awk '{print $NF}' /proc/filesystems | tr '\n' ' ')"
# FAT needs the cp437 NLS table; see what this kernel has (modules, config)
echo "kernel modules dir: $(ls /lib/modules 2>&1 | tr '\n' ' ')"
echo "loaded nls/fat: $(grep -E 'nls|fat' /proc/modules | cut -d' ' -f1 | tr '\n' ' ')"
for f in /proc/config.gz /boot/config-$(uname -r); do [[ -r $f ]] && { echo "config $f:"; (zcat -f "$f" | grep -E '^CONFIG_(NLS|FAT|VFAT|MSDOS_FS|EXFAT|FUSE_FS|CUSE|OVERLAY_FS)[A-Z0-9_]*=' | tr '\n' ' '); echo; break; }; done
echo "nls files: $(find / -xdev -name 'nls_cp437*' 2>/dev/null | head -3 | tr '\n' ' ')"
echo "fusefat/mtools: $(command -v fusefat mcopy mformat | tr '\n' ' ')"
check "mount vfat" sudo bash -c '
    f=$(mktemp); d=$(mktemp -d); trap "umount $d 2>/dev/null; rmdir $d; rm -f $f" EXIT
    truncate -s 64M "$f"; mkfs.vfat -n T "$f" >/dev/null || exit 1
    mount -o loop "$f" "$d" || { dmesg 2>&1 | tail -n 5; exit 1; }'

# tools the QEMU test uses
for t in qemu-system-x86_64 qemu-img swtpm socat ssh ssh-keygen make podman sfdisk; do
    command -v "$t" >/dev/null && ok "$t" || bad "$t not installed"
done

# podman: run, build RUN steps (own mount/user namespaces), network
img=registry.fedoraproject.org/fedora-minimal:45
check "podman run"   sudo podman run --rm --security-opt label=disable "$img" true
check "podman build RUN + network" bash -c "printf 'FROM $img\nRUN true\nRUN curl -fsSI -o /dev/null https://registry.fedoraproject.org/ || microdnf --help >/dev/null\n' | sudo podman build --security-opt label=disable -q -t localhost/preflight -f - ."
sudo podman rmi -f localhost/preflight >/dev/null 2>&1 || true

(( fail == 0 )) || { echo "runner is not compatible, see above"; exit 1; }
echo "runner looks compatible"
