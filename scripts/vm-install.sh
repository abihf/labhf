#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Install the image into vm/disk.raw through a loop device (needs root podman).
set -euo pipefail
: "${PODMAN:=podman}" "${IMAGE:?}" "${DISK_SIZE:=80G}"
cd "$(dirname "$0")/.."

rm -f vm/disk.raw
truncate -s "$DISK_SIZE" vm/disk.raw
loop=$(losetup --show -fP vm/disk.raw)
trap 'losetup -d "$loop"' EXIT

# the installer finds the image in root's container storage, wherever it is
# (CI keeps it in /mnt/containers). INSTALL_RUN_ARGS: CI's containers.conf
# disables cgroups, which podman refuses together with --pid=host (CI: --pid=private)
: "${INSTALL_RUN_ARGS:=--pid=host}"
# INSTALL_DEV: where the kernel's devtmpfs is (CI: /dev is a container tmpfs
# where new loop partitions get no node, so CI mounts devtmpfs elsewhere)
graphroot=$($PODMAN info --format '{{.Store.GraphRoot}}')
echo "install: image $IMAGE, podman graphroot $graphroot"
$PODMAN image ls --format '  {{.Repository}}:{{.Tag}} {{.ID}}' | head -n 10

# INSTALL_SOURCE_ARCHIVE=1: hand bootc the image as an OCI archive instead of
# letting it look in containers-storage (CI: bootc does not find the image there)
src_args=()
if [[ ${INSTALL_SOURCE_ARCHIVE:-0} == 1 ]]; then
    $PODMAN save --format oci-archive -o vm/labhf-src.oci "$IMAGE"
    src_args=(-v "$PWD/vm/labhf-src.oci:/run/labhf-src.oci:ro" -e LABHF_SOURCE_IMGREF=oci-archive:/run/labhf-src.oci)
    trap 'losetup -d "$loop"; rm -f vm/labhf-src.oci' EXIT
fi

# The checkout's installer overrides the image's copy (no rebuild while iterating).
$PODMAN run --rm $([[ -t 0 ]] && echo -it || echo -i) --privileged $INSTALL_RUN_ARGS --ipc=host \
    --security-opt label=type:unconfined_t \
    -v "$graphroot:/var/lib/containers/storage" -v "${INSTALL_DEV:-/dev}:/dev" \
    -v "$PWD/rootfs/usr/bin/labhf-install-disk:/usr/bin/labhf-install-disk:ro" \
    -e LABHF_IMAGE="$IMAGE" \
    -e LABHF_TARGET_IMGREF="${TARGET_IMGREF:-$IMAGE}" \
    -e LABHF_SSH_PUBKEY="${SSH_PUBKEY:-}" \
    -e LABHF_LUKS_PASSWORD="${LUKS_PASSWORD:-}" \
    -e LABHF_ABI_PASSWORD="${ABI_PASSWORD:-}" \
    "${src_args[@]}" \
    -e LABHF_YES=1 \
    -e LABHF_VM_TEST=1 \
    -e LABHF_DEBUG_STORAGE="${INSTALL_DEBUG:-0}" \
    "$IMAGE" labhf-install-disk "$loop"

chown "${SUDO_UID:-0}:${SUDO_GID:-0}" vm/disk.raw
