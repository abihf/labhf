#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# CI: build the sealed image (localhost/labhf:ci); scripts/ci-push.sh pushes it
# after the QEMU test (scripts/vm-ci.sh). Runs as root on the runner, with
# podman from redhat-actions/podman-install (Ubuntu 26.04's podman 5.x).
#
# Env: IMAGE_REPO (ghcr.io/<owner>/labhf), TAGS (space separated),
#      REGISTRY_USER, REGISTRY_TOKEN, BUILD_LABELS (extra --label flags).
#      (TAGS is only used by ci-push.sh.)
# Layer cache of the Containerfile stages: podman's local storage, kept between
# runs by the workflow (nscloud-cache-action on /mnt/containers).
# Expects keys/db.key, keys/db.crt and keys/auth/*.auth in the checkout.
set -euo pipefail

# logged in for the whole build: the kmod base image lives in ghcr
podman login ghcr.io -u "$REGISTRY_USER" --password-stdin <<<"$REGISTRY_TOKEN"
trap 'podman logout ghcr.io >/dev/null 2>&1 || true' EXIT

# The cache volume keeps an old copy of the base image, and the kmod image's
# kernel is read from the local one (scripts/kmod-image.sh) while `podman build`
# pulls a newer one: a kernel update in between breaks the nvidia kmod install.
# Pull the base first, so both use the same.
podman pull -q "$(make -s --eval='.PHONY: base' --eval='base: ; @echo $(BASE)' base)" >/dev/null

# Only the Containerfile build (up to rootfs: nvidia kmod, apps, dnf installs,
# finalize, directory mtimes) is cached. chunkah and the seal run every time:
# their layers are new whenever rootfs is. Secrets are not in the cache key:
# SB_CERT_SHA256 is, so a new db key re-runs the signing steps. Cached layers
# hold signed files, never the key. A new base image digest invalidates
# everything after FROM.
# The kmod base image (${IMAGE_REPO}-kmod:<kernel>, Containerfile.kmod) is
# pulled, or built and pushed once per kernel.
make build PODMAN=podman IMAGE=localhost/labhf:ci BUILD_ARGS="$BUILD_LABELS" \
    KMOD_REPO="${IMAGE_REPO}-kmod" KMOD_PUSH=1 KMOD_BUILD_ARGS="$BUILD_LABELS" \
    ROOTFS_BUILD_FLAGS="--layers"

# the db key is a build secret only: make sure no copy of it is in the image
needle=$(sed -n 2p keys/db.key)
if podman run --rm -e NEEDLE="$needle" localhost/labhf:ci \
        sh -c 'grep -rlsF -m1 -e "$NEEDLE" /usr /etc /boot /var /opt 2>/dev/null' | grep -q .; then
    echo "::error::the Secure Boot db key was found in the image" >&2; exit 1
fi
