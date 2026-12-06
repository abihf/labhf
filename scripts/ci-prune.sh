#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# CI: trim podman's storage (the build cache, kept between runs on a cache
# volume) after a build. Runs as root.
#
# The untagged intermediate images of the Containerfile stages ARE the build
# cache, so a plain `podman image prune` would rebuild everything next time.
# Trim by age and size instead, oldest first:
#   1+2. `system prune` of what is older than PRUNE_AFTER (default 168h = a week):
#        left-over build containers, dangling images (no plain prune: it
#        removes ALL dangling images, that is the whole cache)
#   3. dangling images, oldest first, until the storage is below MAX_GB
# Images with a tag, and the layers they are built on, are never removed.
# Env: STORE (default /mnt/containers), PRUNE_AFTER, MAX_GB (default 30).
set -euo pipefail
STORE=${STORE:-/mnt/containers}
PRUNE_AFTER=${PRUNE_AFTER:-168h}
MAX_GB=${MAX_GB:-30}

used() { du -sb "$STORE" | cut -f1; }
gb() { echo $(( $1 / 1073741824 )); }

echo "storage before: $(gb "$(used)") GB (limit $MAX_GB GB, age limit $PRUNE_AFTER)"
# `system prune` removes dangling images too, so it gets the age filter as well
podman system prune --build --force --filter "until=$PRUNE_AFTER"

limit=$(( MAX_GB * 1073741824 ))
# oldest first; an image that is still a parent of another is skipped (rmi fails)
while (( $(used) > limit )); do
    removed=0
    while read -r _ id; do
        podman rmi "$id" >/dev/null 2>&1 || continue
        removed=1
        (( $(used) <= limit )) && break
    done < <(podman images --noheading --filter dangling=true \
                 --format '{{.Created}} {{.ID}}' | sort -n)
    (( removed )) || { echo "over the limit, but nothing left to remove"; break; }
done
echo "storage after: $(gb "$(used)") GB"
