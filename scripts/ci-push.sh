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
    echo "push $tag: $((SECONDS - start)) s"
    # what the push did, by kind of log line (digests and sizes blanked)
    sed -E 's/^time="[^"]*" //; s/sha256:[0-9a-f]{64}/<d>/g; s/[0-9]+/N/g' /tmp/push-$tag.log \
        | sort | uniq -c | sort -rn | awk 'NR <= 25'
done
