#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# CI: push localhost/labhf:ci (built by ci-build.sh, tested by vm-ci.sh).
# Env: IMAGE_REPO, TAGS (space separated), REGISTRY_USER, REGISTRY_TOKEN.
set -euo pipefail

podman login ghcr.io -u "$REGISTRY_USER" --password-stdin <<<"$REGISTRY_TOKEN"
trap 'podman logout ghcr.io >/dev/null 2>&1 || true' EXIT

for tag in $TAGS; do
    # zstd: smaller than gzip; bootc pulls it (plain zstd, not zstd:chunked)
    # debug log kept in a file: how many blobs the registry already had
    # (skipped) and how long the push took
    start=$SECONDS
    podman push --log-level=debug --compression-format zstd \
        localhost/labhf:ci "docker://${IMAGE_REPO}:${tag}" 2>/tmp/push-$tag.log
    echo "push $tag: $((SECONDS - start)) s;" \
         "blobs already present: $(grep -ciE 'skipping blob.*already present|already exists' /tmp/push-$tag.log)," \
         "uploaded: $(grep -ciE 'uploading|starting upload|patch.*blobs/uploads|put .*blobs/uploads' /tmp/push-$tag.log)"
    grep -iE 'skipping blob|already present|already exists' /tmp/push-$tag.log | head -3 || true
done
