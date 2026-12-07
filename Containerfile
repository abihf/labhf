# SPDX-License-Identifier: GPL-3.0-or-later
# labhf — sealed bootc image for the homelab PC
#
# Fedora bootc + composefs backend + signed UKI ("sealed image").
# Secure Boot (your own keys) verifies systemd-boot and the UKI; the UKI's
# command line carries the composefs digest, so every file under / is checked
# by fs-verity at runtime.
#
# Stages:
#   base            upstream Fedora bootc image
#   kmod-base       labhf-kmod:<KVER> (KMOD_BASE, Containerfile.kmod): plain
#                   Fedora + kernel-devel for KVER and the module build/sign tools
#   nvidia-build    builds the NVIDIA open kernel module, unsigned (only compile step)
#   nvidia-sign     signs its .ko files
#   falco-build     Falco's kmod: prebuilt if Falco has one for KVER, else compiled
#   falco-sign      signs it
#   falco-manifest  HelmChart for k3s, pinned to the Falco release of that module
#   k3s, kata, home-dashboard   one per downloaded app (ADD --checksum), files in /out
#   packages        all dnf work
#   rootfs          packages + apps, config overlay, initramfs, directory
#                   mtimes pinned
#   source-date-epoch  rootfs + /source-date-epoch (newest package build time)
#   chunkah         splits rootfs into up to 128 layers by package (offline,
#                   no keys), writes them as an OCI layout into the context
#   chunked         FROM oci: that layout (the last stage here; needs
#                   podman 6.0 / buildah 1.44, see the stage)
# then, in `make build`:
#   Containerfile.seal: signs systemd-boot, composefs digest + signed UKI
#                 over the split image; final = split layers + signed
#                 systemd-boot + /boot/EFI/Linux/<kver>.efi
# Layers then only change with their packages, so `bootc upgrade` downloads
# the changed ones instead of the whole image (bootc has no partial pulls).
#
# The db key (build secret sb_key) is mounted ONLY in --network=none steps of
# stages built from a clean Fedora image: nvidia-sign, falco-sign here (kmod-base),
# sdboot-sign and sealer in Containerfile.seal.
# Steps that run third-party code (RPM Fusion, COPR, NVIDIA, k3s, dracut
# modules of installed packages) never see it, so they can neither send it
# anywhere nor hide it in the image.
#
# Build with `make build` (needs keys from `make keys`).

ARG FEDORA=45
ARG BASE=quay.io/fedora/fedora-bootc:${FEDORA}
# CRI-O for k3s: Fedora's cri-o<minor> package, the same Kubernetes minor as
# K3S_VERSION (finalize.sh fails the build otherwise)
ARG CRIO_MINOR=1.37
# base of the kmod stages: labhf-kmod:<KVER> (scripts/kmod-image.sh, via the Makefile)
ARG KMOD_BASE
# quay.io/coreos/chunkah, pinned by digest (CHUNKAH_IMAGE in the Makefile)
ARG CHUNKAH_IMAGE
# Falco: the release deployed in k3s (falco-manifest) and the driver its
# kmod is built from (falco-src); see the Falco kmod section below
ARG FALCO_VERSION=0.45.2
ARG FALCO_CHART_VERSION=9.2.2
ARG FALCO_DRIVER_VERSION=11.0.1+driver
ARG FALCO_LIBS_SHA256=45eeaa959b3b5a7d2cd7928d1e0acfdaef66581b4436274e7020ad24dc74e8c7

FROM ${BASE} AS base

# ---------------------------------------------------------------------------
# NVIDIA kmod. Not FROM base: its image changes every day or two, and every
# step after FROM base misses the layer cache. Built on KMOD_BASE (our own
# image, one tag per kernel: Containerfile.kmod) for KVER (the base image's kernel) and NVIDIA_VERSION (RPM Fusion's
# akmod-nvidia), both set by the Makefile (scripts/nvidia-versions.sh), so the
# cache only misses when the kernel or the driver changes.
# Only the script is mounted (not all of build/): editing other build scripts
# must not invalidate the slow kmod build.
# kmod-base: kernel-devel for KVER + build and signing tools (Fedora packages
# only), shared by the build and the sign stages of both kmods.
FROM ${KMOD_BASE} AS kmod-base
ARG KVER
# headers for exactly this kernel (KMOD_BASE and KVER come from the same run
# of scripts/kmod-image.sh; this catches a hand-set mismatch)
RUN --network=none rpm -q "kernel-devel-${KVER}" && \
    test -x "/usr/src/kernels/${KVER}/scripts/sign-file"

FROM kmod-base AS nvidia-build
ARG KVER
ARG NVIDIA_VERSION
RUN --mount=type=bind,source=build/nvidia-kmod.sh,target=/ctx/nvidia-kmod.sh \
    --mount=type=cache,id=labhf-dnf,target=/var/cache/libdnf5,sharing=locked \
    --mount=type=tmpfs,target=/tmp \
    bash /ctx/nvidia-kmod.sh deps
RUN --network=none \
    --mount=type=bind,source=build/nvidia-kmod.sh,target=/ctx/nvidia-kmod.sh \
    --mount=type=tmpfs,target=/tmp \
    bash /ctx/nvidia-kmod.sh build

FROM kmod-base AS nvidia-sign
ARG KVER
# No packages added: kmod-base has sign-file, modinfo and openssl.
# Build secrets are not part of the layer cache key: the cert's hash is, via
# this arg, so a new db key re-runs every signing step (checked against the
# mounted secret in each of them).
ARG SB_CERT_SHA256
RUN --network=none \
    --mount=type=bind,source=build/nvidia-kmod.sh,target=/ctx/nvidia-kmod.sh \
    --mount=type=bind,from=nvidia-build,source=/out,target=/in \
    --mount=type=secret,id=sb_key \
    --mount=type=secret,id=sb_cert \
    --mount=type=tmpfs,target=/tmp \
    test "$(sha256sum < /run/secrets/sb_cert | cut -c1-64)" = "$SB_CERT_SHA256" && \
    bash /ctx/nvidia-kmod.sh sign

# ---------------------------------------------------------------------------
# Falco kmod (Falco in k3s with driver.kind=kmod: its eBPF drivers can't read
# kernel memory under lockdown=confidentiality). Same layout as the NVIDIA one:
# Falco's prebuilt module for KVER if download.falco.org has one, else built
# from the libs source; signed in a separate offline stage.
# The image also deploys that Falco release in k3s (falco-manifest), so the
# module and Falco only change together. To bump: FALCO_VERSION, its chart
# (FALCO_CHART_*), image digest, and FALCO_DRIVER_VERSION / FALCO_LIBS_SHA256 =
# DRIVER_VERSION / DRIVER_CHECKSUM in the release's cmake/modules/driver.cmake
# (FALCO_DRIVER_CMAKE_SHA256: that file). falco-manifest fails if they disagree.
FROM scratch AS falco-src
ARG FALCO_DRIVER_VERSION
ARG FALCO_LIBS_SHA256
ADD --link --checksum=sha256:${FALCO_LIBS_SHA256} \
    https://github.com/falcosecurity/libs/archive/refs/tags/${FALCO_DRIVER_VERSION}.tar.gz \
    /libs.tar.gz

FROM kmod-base AS falco-build
ARG KVER
ARG FALCO_DRIVER_VERSION
RUN --mount=type=bind,source=build/falco-kmod.sh,target=/ctx/falco-kmod.sh \
    --mount=type=tmpfs,target=/tmp \
    bash /ctx/falco-kmod.sh deps
RUN --network=none \
    --mount=type=bind,source=build/falco-kmod.sh,target=/ctx/falco-kmod.sh \
    --mount=type=bind,from=falco-src,target=/in \
    --mount=type=tmpfs,target=/tmp \
    bash /ctx/falco-kmod.sh build

FROM kmod-base AS falco-sign
ARG KVER
ARG FALCO_DRIVER_VERSION
ARG SB_CERT_SHA256
RUN --network=none \
    --mount=type=bind,source=build/falco-kmod.sh,target=/ctx/falco-kmod.sh \
    --mount=type=bind,from=falco-build,source=/out,target=/in \
    --mount=type=secret,id=sb_key \
    --mount=type=secret,id=sb_cert \
    --mount=type=tmpfs,target=/tmp \
    test "$(sha256sum < /run/secrets/sb_cert | cut -c1-64)" = "$SB_CERT_SHA256" && \
    bash /ctx/falco-kmod.sh sign

# Falco's Helm chart, and its driver.cmake (which driver it needs)
FROM scratch AS falco-chart-src
ARG FALCO_VERSION
ARG FALCO_CHART_VERSION
ARG FALCO_CHART_SHA256=b8a1aa984c3d513ab1639be760e6a07a9eb203d4da77a45a1512d382b6d3687d
ARG FALCO_DRIVER_CMAKE_SHA256=e449fde358288f45b4e29232da880282027040e3754707c419c3ad6bc9bf4cf1
ADD --link --checksum=sha256:${FALCO_CHART_SHA256} \
    https://github.com/falcosecurity/charts/releases/download/falco-${FALCO_CHART_VERSION}/falco-${FALCO_CHART_VERSION}.tgz \
    /falco.tgz
ADD --link --checksum=sha256:${FALCO_DRIVER_CMAKE_SHA256} \
    https://raw.githubusercontent.com/falcosecurity/falco/${FALCO_VERSION}/cmake/modules/driver.cmake \
    /driver.cmake

# HelmChart manifest + chart file for k3s (no key, no network)
FROM kmod-base AS falco-manifest
ARG FALCO_VERSION
ARG FALCO_CHART_VERSION
# multi-arch index of docker.io/falcosecurity/falco:${FALCO_VERSION}
ARG FALCO_IMAGE_DIGEST=sha256:1562a643953f938e02f47319b5214d93a235f11f646d60e9b8a516fd5a64698e
ARG FALCO_DRIVER_VERSION
ARG FALCO_LIBS_SHA256
RUN --network=none \
    --mount=type=bind,source=build/falco-manifest.sh,target=/ctx/falco-manifest.sh \
    --mount=type=bind,from=falco-chart-src,target=/in \
    --mount=type=tmpfs,target=/tmp \
    bash /ctx/falco-manifest.sh

# ---------------------------------------------------------------------------
# One stage per downloaded app: built independently of the packages, and the
# download itself (FROM scratch, checksummed by ADD) survives a new base image.
# The install steps pin the mtime: chunkah clamps newer mtimes to
# SOURCE_DATE_EPOCH (the newest package build time), which would put the same
# binary in a new layer whenever any package changes.

# k3s: upstream static binary. Its containers run in Fedora's CRI-O (packages
# stage, CRIO_MINOR), not in the containerd k3s bundles: keep the two on the
# same Kubernetes minor (finalize.sh checks)
FROM scratch AS k3s-src
ARG K3S_VERSION=v1.37.3+k3s1
ARG K3S_SHA256=08ff1663d3e1aa392785c3d8928a33b296ccb6753037e00b490ce35a9810ec3c
ADD --link --checksum=sha256:${K3S_SHA256} \
    https://github.com/k3s-io/k3s/releases/download/${K3S_VERSION}/k3s /k3s

FROM base AS k3s
RUN --network=none \
    --mount=type=bind,source=build/k3s.sh,target=/ctx/k3s.sh \
    --mount=type=bind,from=k3s-src,target=/in \
    bash /ctx/k3s.sh

# Kata Containers: runtime-rs + Cloud Hypervisor from the upstream static
# release (Fedora's kata RPM is QEMU-only, Fedora has no cloud-hypervisor);
# only the CLH pieces are kept (build/kata.sh)
FROM scratch AS kata-src
ARG KATA_VERSION=4.4.0
ARG KATA_SHA256=ccbc0cbc591089d0c57012b78da64b23ef43e0bac0f869dc7bfebe8588c33986
ADD --link --checksum=sha256:${KATA_SHA256} \
    https://github.com/kata-containers/kata-containers/releases/download/${KATA_VERSION}/kata-static-${KATA_VERSION}-amd64.tar.zst \
    /kata.tar.zst

FROM base AS kata
RUN --network=none \
    --mount=type=bind,source=build/kata.sh,target=/ctx/kata.sh \
    --mount=type=bind,from=kata-src,target=/in \
    --mount=type=tmpfs,target=/tmp \
    bash /ctx/kata.sh

# the native dashboard the kiosk runs under cage (github.com/abihf/home-dashboard)
FROM scratch AS home-dashboard-src
ARG HOME_DASHBOARD_VERSION=v0.1.0
ARG HOME_DASHBOARD_SHA256=40e75b6ec9bd90a6a6593fa0630b9e20f74b2b510d76ca341c81489ecd9ebeb8
ADD --link --checksum=sha256:${HOME_DASHBOARD_SHA256} \
    https://github.com/abihf/home-dashboard/releases/download/${HOME_DASHBOARD_VERSION}/home-dashboard-${HOME_DASHBOARD_VERSION}-x86_64-linux.tar.gz \
    /home-dashboard.tar.gz

FROM base AS home-dashboard
RUN --network=none \
    --mount=type=bind,source=build/home-dashboard.sh,target=/ctx/home-dashboard.sh \
    --mount=type=bind,from=home-dashboard-src,target=/in \
    --mount=type=tmpfs,target=/tmp \
    bash /ctx/home-dashboard.sh

# ---------------------------------------------------------------------------
# labhf-stubs RPM (build/stubs.sh): provides hard dependencies nothing here
# uses, so the packages stage never installs them (nvidia-settings' GTK tree,
# grubby/grub2-tools, policycoreutils-python-utils' Python). On kmod-base, so
# rpm-build stays out of the image.
FROM kmod-base AS stubs
ARG NVIDIA_VERSION
RUN --mount=type=bind,source=build/stubs.sh,target=/ctx/stubs.sh \
    --mount=type=cache,id=labhf-dnf,target=/var/cache/libdnf5,sharing=locked \
    --mount=type=tmpfs,target=/tmp \
    bash /ctx/stubs.sh

# ---------------------------------------------------------------------------
# All dnf work in one stage. Only the scripts it runs are mounted, so editing
# other build scripts keeps this (slowest) layer.
FROM base AS packages
ARG FEDORA
ARG CRIO_MINOR
# the RUN below mounts the kmods from other stages, which is not part of its
# cache key (podman's layer cache in CI): these ARGs are, so a new kernel,
# driver or db certificate re-runs it
ARG KVER
ARG NVIDIA_VERSION
ARG SB_CERT_SHA256
# third-party repo files (not pinned: a changed file re-runs the dnf step)
ADD --link --chmod=0644 \
    https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo \
    /etc/yum.repos.d/nvidia-container-toolkit.repo
RUN --mount=type=bind,source=build/packages.sh,target=/ctx/build/packages.sh \
    --mount=type=bind,source=build/source-date-epoch.sh,target=/ctx/build/source-date-epoch.sh \
    --mount=type=bind,from=nvidia-sign,source=/out,target=/ctx/nvidia \
    --mount=type=bind,from=stubs,source=/out,target=/ctx/stubs \
    --mount=type=cache,id=labhf-dnf,target=/var/cache/libdnf5,sharing=locked \
    --mount=type=tmpfs,target=/tmp \
    CRIO_MINOR="${CRIO_MINOR}" /ctx/build/packages.sh

# ---------------------------------------------------------------------------
# chunkah reads it as one merged tree (its layers don't matter).
FROM packages AS rootfs
COPY --link --from=k3s /out/ /
COPY --link --from=home-dashboard /out/ /
COPY --link --from=kata /out/ /
# signed falco.ko (depmod: finalize.sh)
COPY --link --from=falco-sign /out/rootfs/ /
COPY --link --from=falco-manifest /out/ /

# Config overlay (systemd units, kargs, dracut, repart, scripts, ...)
COPY rootfs/ /
# Public Secure Boot enrollment files (.auth) for systemd-boot auto-enroll
# from the "keys" build context (make passes the real directory: keys/ may be
# a symlink to a private directory, which the build context would not follow)
COPY --from=keys auth/ /usr/lib/bootc/install/secureboot-keys/labhf/

ARG SERIAL_CONSOLE=0
RUN --network=none \
    --mount=type=bind,source=build/finalize.sh,target=/ctx/build/finalize.sh \
    --mount=type=bind,source=build/source-date-epoch.sh,target=/ctx/build/source-date-epoch.sh \
    --mount=type=tmpfs,target=/tmp \
    SERIAL_CONSOLE="${SERIAL_CONSOLE}" /ctx/build/finalize.sh

# Separate step so no build-secret mount exists under /run
RUN rm -rf /run/dnf /run/secrets 2>/dev/null; \
    bootc container lint --fatal-warnings --no-truncate

# Last step: same directory mtimes on every build (see script). Its layer only
# holds directory entries, not their contents, so it is small.
# systemd-boot is signed after chunking (Containerfile.seal): its signature
# carries a signing time, so the signed binary is new on every build and gets
# a small layer of its own there, instead of making systemd's layer new.
RUN --network=none \
    --mount=type=bind,source=build/normalize-mtimes.sh,target=/ctx/normalize-mtimes.sh \
    /ctx/normalize-mtimes.sh

# ---------------------------------------------------------------------------
# Split rootfs into content-based layers (chunkah: one or more RPMs per layer).
#
# How the layers get out of the build ("FROM oci:"): the chunkah RUN writes an
# OCI layout into the build context (.chunkah/, made by the Makefile), and the
# chunked stage is FROM that layout. Needs buildah >= 1.44 (podman >= 6.0;
# the Makefile checks): it mounts an overlay over the whole context for the
# build, so the RUN's writes are seen by the later FROM and are dropped
# afterwards (.chunkah/ on the host stays empty). Older buildah does not
# give the RUN's writes to FROM (FROM then fails with "no such file").

# SOURCE_DATE_EPOCH for chunkah: computed in rootfs itself (it needs rpm and
# the rpmdb). FROM rootfs, so the layer cache re-runs it whenever rootfs changes.
FROM rootfs AS source-date-epoch
RUN --network=none \
    --mount=type=bind,source=build/source-date-epoch.sh,target=/ctx/source-date-epoch.sh \
    /ctx/source-date-epoch.sh > /source-date-epoch

# No network, no keys: only rootfs, the epoch and the (empty) output dir are
# mounted. Not the whole context: it holds keys/db.key.
# CHUNKAH_RUN_ID must differ on every build (the Makefile passes the time):
# this RUN has to run every time, because its output only lives for this
# build. A hit in podman's layer cache (on by default) would skip it, and
# FROM oci: below would find nothing.
# CHUNKAH_SOURCE_DATE_EPOCH: override (make SOURCE_DATE_EPOCH=...).
FROM ${CHUNKAH_IMAGE} AS chunkah
ARG CHUNKAH_RUN_ID
ARG CHUNKAH_SOURCE_DATE_EPOCH=
RUN --network=none \
    --mount=type=bind,from=rootfs,target=/chunkah \
    --mount=type=bind,from=source-date-epoch,source=/source-date-epoch,target=/run/source-date-epoch \
    --mount=type=bind,source=.chunkah,target=/run/out,rw \
    set -eu; \
    test -n "${CHUNKAH_RUN_ID}" || { echo "CHUNKAH_RUN_ID not set (use make build)" >&2; exit 1; }; \
    sde=${CHUNKAH_SOURCE_DATE_EPOCH:-$(cat /run/source-date-epoch)}; \
    echo "chunkah: run ${CHUNKAH_RUN_ID}, SOURCE_DATE_EPOCH=$sde ($(date -ud "@$sde"))"; \
    rm -rf /run/out/chunked; \
    SOURCE_DATE_EPOCH=$sde chunkah build --max-layers 128 --prune /sysroot/ \
        --output oci:/run/out/chunked

# The split image, as chunkah wrote it. No instructions here: chunkah's layer
# annotations are lost if any follow (buildah issue 6652). Labels, ENV and
# CMD are added by Containerfile.seal. --after: the layout is only there once
# the chunkah stage has run; buildah can't see that dependency by itself.
FROM --after=chunkah oci:.chunkah/chunked AS chunked
