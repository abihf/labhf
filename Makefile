# SPDX-License-Identifier: GPL-3.0-or-later
# labhf — build, test in QEMU, install.
# Host needs: podman, qemu, swtpm, make. Builds are rootless; only writing a
# disk (vm-install) uses sudo.

PODMAN      ?= podman
IMAGE       ?= localhost/labhf:latest
TOOLS_IMAGE ?= localhost/labhf-tools:latest
# throwaway local registry so the VM can `bootc switch/upgrade` (QEMU host = 10.0.2.2)
REGISTRY    ?= localhost:5000
VM_REGISTRY ?= 10.0.2.2:5000
FEDORA      ?= 45
BASE        ?= quay.io/fedora/fedora-bootc:$(FEDORA)
# base of the kmod stages: plain Fedora + kernel-devel for the base image's
# kernel (Containerfile.kmod), tagged <kernel>; scripts/kmod-image.sh uses the
# local one, else pulls it, else builds it (CI pushes it: KMOD_PUSH=1)
KMOD_REPO   ?= ghcr.io/abihf/labhf-kmod
KMOD_PUSH   ?= 0
KMOD_BUILD_ARGS ?=
# akmod-nvidia to build; empty: RPM Fusion's newest, remembered for 12 hours in
# out/nvidia-version (delete it to ask again)
NVIDIA_VERSION ?=
# extra `podman build` flags for the final (sealed) image, e.g. --label ... (CI)
BUILD_ARGS  ?=
# chunkah splits rootfs into content-based layers (pinned by digest); it runs
# in the Containerfile build (stage chunkah)
CHUNKAH_IMAGE ?= quay.io/coreos/chunkah:v0.7.1@sha256:71e593421c5de7dcc7c8c5c50e98d3bac572055a76f399f61a491d123c20a523
CHUNKED_IMAGE ?= localhost/labhf-chunked:build
# chunkah clamps files without a package build time to SOURCE_DATE_EPOCH.
# Default (empty): the newest package build time in rootfs
# (build/source-date-epoch.sh), so layers change with packages, not with every commit.
SOURCE_DATE_EPOCH ?=
# The Containerfile build ends in FROM oci: of what a RUN wrote (stage
# chunked): needs buildah 1.44, i.e. podman 6.0
PODMAN_MIN_MAJOR := 6
PUSH_ARGS   ?= --compression-format zstd
# 1: add console=ttyS0 (boot log + passphrase prompt on the serial console),
# for debugging in QEMU. Off in the image that ships.
SERIAL_CONSOLE ?= 0
# flags for the Containerfile build (rootfs and chunking), e.g. --no-cache:
# rebuild everything, as on a fresh runner; CI: --layers
ROOTFS_BUILD_FLAGS ?=

DISK_SIZE   ?= 80G

SHELL       := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
SSH_PUBKEY  ?= $(shell cat $(firstword $(wildcard $(HOME)/.ssh/id_ed25519.pub $(HOME)/.ssh/id_ecdsa.pub $(HOME)/.ssh/id_rsa.pub)) 2>/dev/null)

# files written to ./keys and ./vm must belong to the invoking user
ifeq ($(findstring sudo,$(PODMAN)),sudo)
TOOLS_USER = -u $(shell id -u):$(shell id -g)
else
TOOLS_USER = --userns=keep-id
endif
# keys/ may be a symlink to a private directory: resolve it, and mount it at
# its real path so the link inside /work points somewhere
KEYS_DIR  = $(realpath keys)
TOOLS_RUN = $(PODMAN) run --rm $(TOOLS_USER) \
            --security-opt label=disable -v $(CURDIR):/work -w /work \
            $(if $(KEYS_DIR),-v $(KEYS_DIR):$(KEYS_DIR)) $(TOOLS_IMAGE)

.PHONY: help tools keys import-sbctl build lint vm-vars vm-install vm-run vm-ssh vm-clean clean clean-cache registry push

help:
	@echo "make tools       build helper container (openssl, sbsigntools, virt-fw-vars)"
	@echo "make keys        generate Secure Boot keys into ./keys (once!)"
	@echo "make import-sbctl  or: use an existing sbctl key set (keys/sbctl-keys.tgz)"
	@echo "make build       build the sealed image $(IMAGE)"
	@echo "make vm-vars     OVMF vars with our keys enrolled"
	@echo "make vm-install  install image to vm/disk.raw (sudo; LUKS state)"
	@echo "make vm-run      boot it (swtpm, Secure Boot); ssh: make vm-ssh"
	@echo "make registry push  serve the image to the VM at $(VM_REGISTRY)/labhf:latest"

tools:
	$(PODMAN) build --build-arg FEDORA=$(FEDORA) -t $(TOOLS_IMAGE) -f Containerfile.tools .

keys/db.key:
	mkdir -p keys
	$(TOOLS_RUN) bash /work/scripts/gen-keys.sh

keys: keys/db.key

# use an existing sbctl key set (see scripts/import-sbctl.sh) instead of `make keys`
import-sbctl:
	$(TOOLS_RUN) bash /work/scripts/import-sbctl.sh

SIGN_ARGS = --secret id=sb_key,src=keys/db.key --secret id=sb_cert,src=keys/db.crt \
            --build-arg SB_CERT_SHA256=$$(sha256sum < keys/db.crt | cut -c1-64)

# 1. Containerfile, one build, tagged CHUNKED_IMAGE:
#    rootfs (packages, signed modules, apps, config, directory mtimes pinned),
#    then chunkah: content-based layers; no network, no keys, only rootfs
#    mounted (as one merged tree). /sysroot/ is emptied: the base image's
#    ostree repo (2G) is unused with composefs.
#    CHUNKAH_RUN_ID (the time) makes the chunkah step run on every build;
#    .chunkah/ is the (empty) context directory it writes into (see Containerfile).
#    To look at rootfs alone: the same build with --target rootfs.
# 2. seal: composefs digest + signed UKI over the chunked layers
# BASE is pulled first, then every step uses that local copy (--pull=never):
# the kernel scripts/kmod-image.sh reads from it, the rootfs and the sealer
# (whose bootc must be the very same binary as the image's) all match.
build: keys/db.key
	@v=$$($(PODMAN) version --format '{{.Client.Version}}') && major=$${v%%.*} && \
	if ! [ "$$major" -ge $(PODMAN_MIN_MAJOR) ] 2>/dev/null; then \
	  echo "make build: $(PODMAN) is $$v, needs $(PODMAN_MIN_MAJOR).0 or newer (buildah 1.44, for FROM oci: in the Containerfile)" >&2; \
	  exit 1; \
	fi
	$(PODMAN) pull $(BASE)
	$(PODMAN) pull $(CHUNKAH_IMAGE)
	mkdir -p .chunkah
	kmod_args=$$(PODMAN="$(PODMAN)" FEDORA=$(FEDORA) KMOD_REPO=$(KMOD_REPO) KMOD_PUSH=$(KMOD_PUSH) \
	  KMOD_BUILD_ARGS="$(KMOD_BUILD_ARGS)" scripts/kmod-image.sh $(BASE)); \
	nvidia_args=$$(PODMAN="$(PODMAN)" NVIDIA_VERSION="$(NVIDIA_VERSION)" \
	  NVIDIA_VERSION_CACHE=out/nvidia-version scripts/nvidia-versions.sh $${kmod_args##*KMOD_BASE=}); \
	$(PODMAN) build --build-arg FEDORA=$(FEDORA) $(SIGN_ARGS) \
	  --build-arg BASE=$(BASE) $$kmod_args $$nvidia_args \
	  --build-arg SERIAL_CONSOLE=$(SERIAL_CONSOLE) \
	  --build-arg CHUNKAH_IMAGE=$(CHUNKAH_IMAGE) \
	  --build-arg CHUNKAH_RUN_ID=$$(date -u +%Y%m%dT%H%M%S.%NZ) \
	  --build-arg CHUNKAH_SOURCE_DATE_EPOCH=$(SOURCE_DATE_EPOCH) \
	  --security-opt label=disable \
	  --build-context keys=$(KEYS_DIR) \
	  --pull=never $(ROOTFS_BUILD_FLAGS) --target chunked -t $(CHUNKED_IMAGE) -f Containerfile .
	$(PODMAN) build --build-arg FEDORA=$(FEDORA) $(SIGN_ARGS) \
	  --build-arg BASE=$(BASE) --build-arg CHUNKED=$(CHUNKED_IMAGE) \
	  --build-arg CHUNKED_ID=$$($(PODMAN) image inspect --format '{{.Id}}' $(CHUNKED_IMAGE)) \
	  --security-opt label=disable \
	  $(BUILD_ARGS) \
	  --pull=never -t $(IMAGE) -f Containerfile.seal .
	@echo "layers: $$($(PODMAN) inspect --format '{{len .RootFS.Layers}}' $(IMAGE))"

vm/OVMF_VARS.qcow2: keys/db.key
	mkdir -p vm
	$(TOOLS_RUN) bash /work/scripts/ovmf-vars.sh

vm-vars: vm/OVMF_VARS.qcow2

vm-install: vm/OVMF_VARS.qcow2
	# the installer reads root's image store; the build is in ours
	$(PODMAN) save --format oci-archive $(IMAGE) | sudo podman load
	sudo PODMAN=podman IMAGE=$(IMAGE) SSH_PUBKEY="$(SSH_PUBKEY)" \
	  LUKS_PASSWORD="$(LUKS_PASSWORD)" ABI_PASSWORD="$(ABI_PASSWORD)" scripts/vm-install.sh

vm-run:
	scripts/vm-run.sh

vm-ssh:
	ssh -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null abi@localhost

# fresh firmware vars + TPM (as if new hardware)
vm-clean:
	rm -rf vm/tpm vm/OVMF_VARS.qcow2 vm/OVMF_CODE.secboot.* vm/raid*.qcow2

clean: vm-clean
	rm -f vm/disk.raw

# drop the shared dnf download cache (RUN --mount=type=cache)
clean-cache:
	$(PODMAN) system prune --build -f

# plain-HTTP registry on the host; the VM pulls from $(VM_REGISTRY)
# writable: for `make push` (recreated, so it is never left read-only)
registry:
	$(PODMAN) rm -f labhf-registry >/dev/null
	$(PODMAN) run -d --name labhf-registry -p 5000:5000 \
	  -v labhf-registry:/var/lib/registry docker.io/library/registry:2

push: registry
	$(PODMAN) push --tls-verify=false $(PUSH_ARGS) $(IMAGE) docker://$(REGISTRY)/labhf:latest
