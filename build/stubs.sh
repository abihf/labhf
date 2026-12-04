#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# labhf-stubs: an empty RPM that provides what packages.sh's install would
# otherwise pull in only for the strip step to remove again. Each is a hard
# Requires of a package we do install, for something nothing runs here:
#
#   nvidia-settings              xorg-x11-drv-nvidia (exact version): the GTK
#                                settings GUI, and with it gtk3 and its tree
#   /usr/bin/grubby              xorg-x11-drv-nvidia: kernel args (kargs.d
#                                here) -> grub2-tools; we boot systemd-boot
#   policycoreutils-python-utils smartmontools-selinux: its scriptlets only
#                                run semodule (C); this one is Python
#
# NVIDIA_VERSION (build arg): the akmod-nvidia/xorg-x11-drv-nvidia version.
# Built on kmod-base (plain Fedora), not the bootc base: rpm-build stays out
# of the image.
set -euxo pipefail

dnf() { command dnf --setopt=keepcache=True "$@"; }

evr=${NVIDIA_VERSION:?build arg NVIDIA_VERSION is not set}
[[ $evr =~ ^[0-9]+:[0-9.]+-[^[:space:]]+$ ]]

dnf -y install rpm-build

top=/tmp/stubs
mkdir -p "$top"
cat > "$top/labhf-stubs.spec" <<SPEC
Name:      labhf-stubs
Version:   1
Release:   1
Summary:   Provides for dependencies labhf never uses
License:   GPL-3.0-or-later
BuildArch: noarch
Provides:  nvidia-settings = ${evr}
Provides:  nvidia-settings(x86-64) = ${evr}
Provides:  /usr/bin/grubby
Provides:  policycoreutils-python-utils
%description
Stand-ins for packages that installed packages hard-require but nothing on
this machine runs: see build/stubs.sh in the labhf repository.
%files
SPEC
# Fixed build time and host: the same NVIDIA_VERSION gives the same RPM, so
# packages.sh's layer stays cached
SOURCE_DATE_EPOCH=0 rpmbuild -bb \
    --define "_topdir ${top}/rpm" \
    --define '_buildhost labhf' \
    --define 'use_source_date_epoch_as_buildtime 1' \
    "$top/labhf-stubs.spec"
mkdir -p /out
cp -v "$top"/rpm/RPMS/noarch/labhf-stubs-*.rpm /out/
rpm -qp --provides /out/labhf-stubs-*.rpm
