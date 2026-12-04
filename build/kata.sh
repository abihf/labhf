#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Install Kata Containers (runtime-rs + Cloud Hypervisor) into /out (copied
# into rootfs), from the upstream kata-static release tarball, downloaded and
# checksummed by the kata-src stage (ADD --checksum): /in/kata.tar.zst.
# Only what the CLH runtime needs is taken: the shim, cloud-hypervisor,
# virtiofsd, the guest kernel and the guest rootfs image (~200M of the 1G
# tarball, which also carries QEMU, OpenVMM, debug kernels, and GPU and
# confidential-computing guests).
#
# Firecracker is left out on purpose: under Kata it has no memory hotplug and
# no virtio-fs, so a VM gets its whole memory up front and host folders
# (hostPath, local-path PVCs) can't be shared. CLH grows the VM on demand and
# gives freed guest memory back (virtio-balloon free page reporting).
#
# Layout (Fedora's kata-containers RPM is not installed, nothing collides):
#   /usr/bin/containerd-shim-kata-v2             runtime-rs shim (containerd runtime_path)
#   /usr/bin/cloud-hypervisor                    VMM
#   /usr/libexec/kata-containers/virtiofsd       shares pod volumes with the guest
#   /usr/share/kata-containers/vmlinux.container guest kernel
#   /usr/share/kata-containers/kata-containers.img  guest rootfs (erofs)
#   /usr/share/defaults/kata-containers/runtime-rs/configuration.toml  CLH config
# A machine-local /etc/kata-containers/runtime-rs/configuration.toml takes
# precedence (the shim's own search order; containerd passes no ConfigPath).
set -euxo pipefail

src=/opt/kata
cfg=share/defaults/kata-containers/runtime-rs/configuration-clh-runtime-rs.toml
x=/tmp/kata
mkdir -p "$x"

# pass 1: binaries, config, and the guest kernel/image symlinks
tar --zstd -xf /in/kata.tar.zst -C "$x" \
    ".$src/VERSION" \
    ".$src/runtime-rs/bin/containerd-shim-kata-v2" \
    ".$src/bin/cloud-hypervisor" \
    ".$src/libexec/virtiofsd" \
    ".$src/$cfg" \
    ".$src/share/kata-containers/vmlinux.container" \
    ".$src/share/kata-containers/kata-containers.img"
k=$x$src/share/kata-containers
kernel=$(readlink "$k/vmlinux.container")
image=$(readlink "$k/kata-containers.img")
# pass 2: what the symlinks point to (plain names in the same directory)
[[ $kernel != */* && $image != */* ]]
tar --zstd -xf /in/kata.tar.zst -C "$x" \
    ".$src/share/kata-containers/$kernel" \
    ".$src/share/kata-containers/$image"

install -D -m 0755 "$x$src/runtime-rs/bin/containerd-shim-kata-v2" /out/usr/bin/containerd-shim-kata-v2
install -D -m 0755 "$x$src/bin/cloud-hypervisor" /out/usr/bin/cloud-hypervisor
install -D -m 0755 "$x$src/libexec/virtiofsd" /out/usr/libexec/kata-containers/virtiofsd
install -D -m 0644 "$k/$kernel" /out/usr/share/kata-containers/vmlinux.container
install -D -m 0644 "$k/$image" /out/usr/share/kata-containers/kata-containers.img
install -D -m 0644 "$x$src/VERSION" /out/usr/share/kata-containers/VERSION

# Config: upstream CLH defaults, with
#  - paths moved from /opt/kata to the layout above
#  - static_sandbox_resource_mgmt = false: the VM boots with default_memory
#    and default_vcpus, and memory/vCPUs are hot-added for each container's
#    limits (instead of sizing the VM for the whole pod up front)
#  - reclaim_guest_freed_memory = true: virtio-balloon free page reporting,
#    pages the guest frees go back to the host
#  - mem_agent_enable = true: the guest's mem-agent evicts cold page cache
#    and compacts memory, so idle cache gets freed (and then reported) too
#  - virtiofsd --xattr: shared folders and container rootfs carry xattrs, so
#    file capabilities work (newuidmap, ping, ...) and overlay metadata stays
# emptydir_mode stays "shared-fs" (checked below): an emptyDir is a host folder
# over virtio-fs, world-writable as under runc. "block-plain" (a fresh ext4
# disk per emptyDir) would let overlayfs and cross-container Unix sockets
# work, but its root is root:root 0755, so every non-root pod without fsGroup
# fails to write its emptyDirs. For those cases: medium: Memory (tmpfs in the
# guest) for sockets, a labhf-blockdev Block PV for docker/buildkit data.
conf=/out/usr/share/defaults/kata-containers/runtime-rs/configuration.toml
install -D -m 0644 "$x$src/$cfg" "$conf"
set_kv() { # key value: replace the one uncommented "key = ..." line
    test "$(grep -c -E "^$1 = " "$conf")" = 1
    sed -i -E "s|^$1 = .*|$1 = $2|" "$conf"
    grep -q -x -F "$1 = $2" "$conf"
}
set_kv path '"/usr/bin/cloud-hypervisor"'
set_kv kernel '"/usr/share/kata-containers/vmlinux.container"'
set_kv image '"/usr/share/kata-containers/kata-containers.img"'
set_kv valid_hypervisor_paths '["/usr/bin/cloud-hypervisor"]'
set_kv virtio_fs_daemon '"/usr/libexec/kata-containers/virtiofsd"'
set_kv static_sandbox_resource_mgmt false
set_kv reclaim_guest_freed_memory true
set_kv mem_agent_enable true
set_kv virtio_fs_extra_args '["-o", "announce_submounts", "--xattr"]'
grep -q -x -F 'emptydir_mode = "shared-fs"' "$conf"
grep -q -x -F 'hypervisor_name = "clh"' "$conf"
# nothing may still point into /opt/kata (outside comments)
! grep -v -E '^\s*#' "$conf" | grep -F /opt/kata

/out/usr/bin/cloud-hypervisor --version
/out/usr/libexec/kata-containers/virtiofsd --version

# fixed mtime, so an unchanged release keeps its layer (see k3s.sh)
find /out -exec touch -h -d @0 {} +
