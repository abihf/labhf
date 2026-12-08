#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# CI: trim podman's storage (the build cache, kept between runs on a cache
# volume) after a build and push. Runs as root.
#
# The untagged intermediate images of the Containerfile stages ARE the build
# cache, so a plain `podman image prune` would rebuild everything next time.
# What the next build can reuse is what THIS build used or created: its
# output (BUILD_LOG, written by ci-build.sh) lists them, one "--> <id>" line
# per step, cached or new. Everything else untagged is a stale generation.
#
# 1. Remove the images every run rebuilds from scratch and that are already
#    pushed: the sealed image and the chunked image (REMOVE_IMAGES).
# 2. Remove untagged images this build did not use or create, newest leaf
#    first, repeating until none is left (a parent becomes a leaf once its
#    children are gone; one that a kept image is built on cannot be removed).
#    The ids after the `-f Containerfile.seal` line are not kept: that stage's
#    cache key includes the chunked image, new in every run, so it never hits.
#    Without a usable BUILD_LOG this step is skipped.
# 3. `system prune` of what is older than PRUNE_AFTER (left-over build containers).
# 4. Backstop: if the storage is still over MAX_GB, remove untagged leaf
#    images oldest first until it is not.
# Images with a name (the base, kmod, chunkah, tools and rootfs images), and the
# layers they are built on, are never removed: only once the name is gone.
# Env: STORE (default /mnt/containers), BUILD_LOG (default /tmp/labhf-build.log),
#      PRUNE_AFTER (default 168h), MAX_GB (default 30),
#      REMOVE_IMAGES (space separated; default: the two images above).
set -euo pipefail
STORE=${STORE:-/mnt/containers}
BUILD_LOG=${BUILD_LOG:-/tmp/labhf-build.log}
PRUNE_AFTER=${PRUNE_AFTER:-168h}
MAX_GB=${MAX_GB:-30}
REMOVE_IMAGES=${REMOVE_IMAGES:-localhost/labhf:ci localhost/labhf-chunked:build}

used() { du -sb "$STORE" | cut -f1; }
gb() { echo $(( $1 / 1073741824 )); }

echo "storage before: $(gb "$(used)") GB (limit $MAX_GB GB, age limit $PRUNE_AFTER)"
echo "--- podman system df (before)"
podman system df || true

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

# 2. stale generations: untagged, not used or created by this build
if [[ -s $BUILD_LOG ]]; then
    declare -A keep=()
    while read -r id; do keep[$id]=1; done < <(
        awk '/Containerfile\.seal/ { exit } /^--> [0-9a-f]{12}$/ { print $2 }' "$BUILD_LOG")
    echo "build log $BUILD_LOG: ${#keep[@]} images used or created by this build"
    if (( ${#keep[@]} > 0 )); then
        total=0
        while :; do
            removed=0
            # the 12 character id, the same form as in the log. An image with a
            # repository name is a utility image (base, kmod, chunkah, ...,
            # also one pinned by digest, which shows <none> as its tag): it
            # is only removed once its name is detached, repository <none>.
            while read -r repo id; do
                [[ $repo == "<none>" && -n $id && -z ${keep[$id]:-} ]] || continue
                if err=$(podman rmi "$id" 2>&1); then
                    removed=$(( removed + 1 ))
                else
                    echo "cannot remove stale image $id: ${err##*$'\n'}"
                fi
            done < <(podman images -a --noheading --filter dangling=true --format '{{.Repository}} {{.ID}}')
            (( removed )) || break
            total=$(( total + removed ))
        done
        echo "removed $total stale images; storage: $(gb "$(used)") GB"
    fi
else
    echo "no build log at $BUILD_LOG: skipping the removal of stale images"
fi

# 3. `system prune` removes dangling images too, so it gets the age filter as well
podman system prune --build --force --filter "until=$PRUNE_AFTER"

# 4. backstop, oldest first; an image that is still a parent of another is
#    skipped (rmi fails), it goes in a later pass once its children are gone.
#    List "<created>|<id>": the creation time has spaces, so a "|" separates the
#    fields. ({{.Created}} is a relative time ("2 seconds ago") in some podman
#    versions: the id then came out as "seconds ago <hash>", every rmi failed,
#    and nothing was ever removed.) The ISO timestamp sorts oldest first.
limit=$(( MAX_GB * 1073741824 ))
while (( $(used) > limit )); do
    removed=0 failed=0
    while IFS='|' read -r _ repo id; do
        [[ $repo == "<none>" && -n $id ]] || continue
        if err=$(podman rmi "$id" 2>&1); then
            removed=1
            echo "removed dangling image $id (over $MAX_GB GB)"
        else
            failed=$(( failed + 1 ))
            echo "cannot remove $id: ${err##*$'\n'}"
            continue
        fi
        (( $(used) <= limit )) && break
    done < <(podman images -a --noheading --filter dangling=true \
                 --format '{{.CreatedAt}}|{{.Repository}}|{{.ID}}' | sort)
    (( removed )) || { echo "over the limit, but nothing could be removed ($failed failed)"; break; }
done

echo "--- podman system df (after)"
podman system df || true
echo "storage after: $(gb "$(used)") GB"
