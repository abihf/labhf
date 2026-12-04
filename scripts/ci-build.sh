#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# CI: build the sealed image (localhost/labhf:ci); scripts/ci-push.sh pushes it
# after the QEMU test (scripts/vm-ci.sh).
#
# Runs as the runner user: `docker` (the Namespace remote builder, set up by the
# workflow in this user's Docker config) builds the Containerfile up to rootfs
# and sends it back as a tarball; rootful podman (sudo) loads that and does the
# rest (tree, chunkah, seal), with Ubuntu 26.04's podman from
# redhat-actions/podman-install.
#
# Env: IMAGE_REPO (ghcr.io/<owner>/labhf),
#      REGISTRY_USER, REGISTRY_TOKEN, BUILD_LABELS (extra --label flags).
# Layer cache of the Containerfile stages: the remote builder's. Nothing is
# kept between runs on the runner.
# Expects keys/db.key, keys/db.crt and keys/auth/*.auth in the checkout.
set -euo pipefail
PODMAN="sudo podman"

# logged in for the whole build: the kmod base image lives in ghcr (docker: the
# builder pulls it with these credentials; podman: root's)
$PODMAN login ghcr.io -u "$REGISTRY_USER" --password-stdin <<<"$REGISTRY_TOKEN"
docker login ghcr.io -u "$REGISTRY_USER" --password-stdin <<<"$REGISTRY_TOKEN"
trap '$PODMAN logout ghcr.io >/dev/null 2>&1 || true; docker logout ghcr.io >/dev/null 2>&1 || true' EXIT

# The Containerfile build (up to rootfs: nvidia kmod, apps, dnf installs,
# finalize) is cached by the remote builder. The normalize + flatten
# (Containerfile.tree), chunkah and the seal run every time here: their layers
# are new whenever rootfs is, and the flat one is the whole image. Secrets are
# not in the cache key: SB_CERT_SHA256 is, so a new db key re-runs the signing
# steps. Cached layers hold signed files, never the key. A new base image
# digest invalidates everything after FROM.
# The kmod base image (${IMAGE_REPO}-kmod:<kernel>, Containerfile.kmod) is
# pulled, or built and pushed once per kernel.
make build PODMAN="$PODMAN" DOCKER=docker ROOTFS_DOCKER=1 \
    IMAGE=localhost/labhf:ci BUILD_ARGS="$BUILD_LABELS" \
    KMOD_REPO="${IMAGE_REPO}-kmod" KMOD_PUSH=1 KMOD_BUILD_ARGS="$BUILD_LABELS"

# the db key is a build secret only: make sure no copy of it is in the image
needle=$(sed -n 2p keys/db.key)
if $PODMAN run --rm -e NEEDLE="$needle" localhost/labhf:ci \
        sh -c 'grep -rlsF -m1 -e "$NEEDLE" /usr /etc /boot /var /opt 2>/dev/null' | grep -q .; then
    echo "::error::the Secure Boot db key was found in the image" >&2; exit 1
fi
