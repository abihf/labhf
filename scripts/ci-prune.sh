#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# CI: trim podman's storage (the build cache, kept between runs on a cache
# volume) after a build and push. Runs as root.
#
# 1. Remove the images every run rebuilds from scratch and that are already
#    pushed: the sealed image and the chunked image (REMOVE_IMAGES). Their
#    layers are new whenever rootfs is, so they are never cache hits. The
#    next run's build tags them again; the previous ones would otherwise
#    stay behind as untagged leftovers.
# 2. `system prune` of what is older than PRUNE_AFTER (default 168h = a week):
#    left-over build containers, dangling images. No plain prune: it removes
#    ALL dangling images, and the untagged intermediate images of the
#    Containerfile stages ARE the build cache.
# 3. dangling images, oldest first, until the storage is below MAX_GB.
#    `podman images` hides build intermediates unless given -a, so -a is
#    needed here; without it this loop never saw them.
# Images with a tag (the base, kmod and rootfs images), and the layers they are
# built on, are never removed.
# Env: STORE (default /mnt/containers), PRUNE_AFTER, MAX_GB (default 30),
#      REMOVE_IMAGES (space separated; default: the two images above).
set -euo pipefail
STORE=${STORE:-/mnt/containers}
PRUNE_AFTER=${PRUNE_AFTER:-168h}
MAX_GB=${MAX_GB:-30}
REMOVE_IMAGES=${REMOVE_IMAGES:-localhost/labhf:ci localhost/labhf-chunked:build}

used() { du -sb "$STORE" | cut -f1; }
gb() { echo $(( $1 / 1073741824 )); }

echo "storage before: $(gb "$(used)") GB (limit $MAX_GB GB, age limit $PRUNE_AFTER)"
echo "--- podman system df (before)"
podman system df || true
echo "--- images (before)"
podman images -a --format 'table {{.ID}} {{.Repository}}:{{.Tag}} {{.Size}} {{.CreatedSince}}' || true

# 1. regenerated every run, already pushed
for img in $REMOVE_IMAGES; do
    if podman image exists "$img"; then
        echo "removing $img"
        podman rmi "$img" || echo "could not remove $img (continuing)"
    else
        echo "$img: not present"
    fi
done
echo "storage after removing images: $(gb "$(used)") GB"

# 2. `system prune` removes dangling images too, so it gets the age filter as well
podman system prune --build --force --filter "until=$PRUNE_AFTER"

# 3. oldest first; an image that is still a parent of another is skipped (rmi
#    fails), it goes in a later pass once its children are gone.
#    List "<created>|<id>": the creation time has spaces, so a "|" separates the
#    fields. ({{.Created}} is a relative time ("2 seconds ago") in some podman
#    versions: the id then came out as "seconds ago <hash>", every rmi failed,
#    and nothing was ever removed.) The ISO timestamp sorts oldest first.
limit=$(( MAX_GB * 1073741824 ))
while (( $(used) > limit )); do
    removed=0 failed=0
    while IFS='|' read -r _ id; do
        [[ -n $id ]] || continue
        if err=$(podman rmi "$id" 2>&1); then
            removed=1
            echo "removed dangling image $id"
        else
            failed=$(( failed + 1 ))
            echo "cannot remove $id: ${err##*$'\n'}"
            continue
        fi
        (( $(used) <= limit )) && break
    done < <(podman images -a --noheading --filter dangling=true \
                 --format '{{.CreatedAt}}|{{.ID}}' | sort)
    (( removed )) || { echo "over the limit, but nothing could be removed ($failed failed)"; break; }
done

echo "--- podman system df (after)"
podman system df || true
echo "storage after: $(gb "$(used)") GB"
