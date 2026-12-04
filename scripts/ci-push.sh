#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# CI: push localhost/labhf:ci (built by ci-build.sh, tested by vm-ci.sh).
# Env: IMAGE_REPO, TAGS (space separated), REGISTRY_USER, REGISTRY_TOKEN.
set -euo pipefail

podman login ghcr.io -u "$REGISTRY_USER" --password-stdin <<<"$REGISTRY_TOKEN"
trap 'podman logout ghcr.io >/dev/null 2>&1 || true' EXIT

for tag in $TAGS; do
    # zstd: smaller than gzip; bootc pulls it (plain zstd, not zstd:chunked)
    podman push --compression-format zstd localhost/labhf:ci "docker://${IMAGE_REPO}:${tag}"
done
