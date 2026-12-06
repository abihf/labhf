#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Install everything from upstream binary repos.
set -euxo pipefail
: "${CRIO_MINOR:?}"

# Keep downloaded RPMs in the build cache mount (/var/cache/libdnf5); skip
# %doc files (licenses are %license and stay: the image is redistributed)
dnf() { command dnf --setopt=keepcache=True --setopt=tsflags=nodocs "$@"; }

# Only English translations from here on (base image files: see below)
echo '%_install_langs C.utf8:en:en_US:en_GB' > /etc/rpm/macros.image-language-conf

fedver=$(rpm -E %fedora)

# rpm stamps each package's install time into the rpmdb (a 14M layer) and
# takes SOURCE_DATE_EPOCH when set. The base image's package set's, read
# before anything is installed: the same base and packages give the same rpmdb.
SOURCE_DATE_EPOCH=$(/ctx/build/source-date-epoch.sh)
export SOURCE_DATE_EPOCH

# --- third-party repos -------------------------------------------------------
dnf -y install \
    "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${fedver}.noarch.rpm" \
    "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${fedver}.noarch.rpm"

# nvidia-container-toolkit .repo file: ADDed by the Containerfile (packages stage)
ls /etc/yum.repos.d/nvidia-container-toolkit.repo

cat > /etc/yum.repos.d/rancher-k3s-common.repo <<'EOF'
[rancher-k3s-common-stable]
name=Rancher K3s Common (stable)
baseurl=https://rpm.rancher.io/k3s/stable/common/coreos/noarch
enabled=1
gpgcheck=1
repo_gpgcheck=0
gpgkey=https://rpm.rancher.io/public.key
EOF

# --- boot chain: systemd-boot instead of grub/bootupd ------------------------
rpm -e bootupd || true
rm -rf /usr/lib/bootupd /usr/lib/ostree-boot
rpm -qa 'grub2-*' | xargs -r rpm -e --nodeps
dnf -y remove rpm-ostree || true

# --- packages ----------------------------------------------------------------
nvidia_evr=$(cat /ctx/nvidia/nvidia-version)

# Only what is asked for: no weak dependencies (they brought pipewire,
# xdg-desktop-portal-gtk, localsearch/tinysparql, mesa-vulkan-drivers,
# intel-mediasdk, upower, codecs, ...), so the weak ones we want are named:
# initscripts-service (audit: `service auditd ...`) and xorg-x11-drv-nvidia-
# power. labhf-stubs (build/stubs.sh) provides the hard dependencies nothing
# here uses: nvidia-settings (gtk3), grubby (grub2-tools) and
# policycoreutils-python-utils (Python).
dnf -y install --setopt=install_weak_deps=False \
    /ctx/stubs/labhf-stubs-*.rpm \
    systemd-boot-unsigned \
    cryptsetup tpm2-tools tpm2-tss openssl sudo \
    fsverity-utils dosfstools e2fsprogs \
    mdadm smartmontools htop usbutils \
    systemd-networkd wireguard-tools kea \
    container-selinux k3s-selinux \
    "cri-o${CRIO_MINOR}" \
    audit initscripts-service \
    cage wlr-randr \
    mesa-dri-drivers libglvnd-egl libglvnd-gles libwayland-client libwayland-egl \
    nvidia-container-toolkit \
    "xorg-x11-drv-nvidia-${nvidia_evr}" \
    "xorg-x11-drv-nvidia-cuda-${nvidia_evr}" \
    "xorg-x11-drv-nvidia-power-${nvidia_evr}" \
    /ctx/nvidia/kmod-nvidia-*.rpm
# home-dashboard is not an RPM, so nothing requires the libraries it loads;
# keep the strip step's dnf remove from cleaning them up as unused
dnf -y mark user libglvnd-egl libglvnd-gles libwayland-client libwayland-egl

# CRI-O runs k3s's containers (k3s's own containerd stays off). Its CNI
# configs are a 10.85.0.0/16 bridge on cni0, the bridge flannel uses: crio
# reads k3s's CNI directory instead (/etc/crio/crio.conf.d/10-labhf.conf),
# and they go, so nothing else picks them up either
rm -f /etc/cni/net.d/100-crio-bridge.conflist /etc/cni/net.d/110-crio-ipv4-bridge.conflist.disabled \
    /etc/cni/net.d/200-loopback.conflist
crio --version

# The kmod RPM is built unsigned (RPM Fusion's build never sees the db key);
# the nvidia-sign stage signed its modules. Lay them over the RPM's files and
# check that every module the RPM installed now carries our signature.
kver=$(ls /usr/lib/modules)
signer=$(cat /ctx/nvidia/signer)
n=0
for f in $(rpm -ql "kmod-nvidia-${kver}" | grep -E '\.ko(\.xz|\.zst)?$'); do
    install -v -m 0644 "/ctx/nvidia/modules/${f#/}" "$f"
    # fixed mtime, so unchanged modules keep their layer (see k3s.sh)
    touch -d @0 "$f"
    [[ $(modinfo -F signer "$f") == "$signer" ]] || { echo "unsigned module: $f" >&2; exit 1; }
    n=$((n + 1))
done
(( n > 0 ))
depmod -a "$kver"

# systemd-networkd replaces NetworkManager: it only touches links a .network
# file matches (k3s's cni0/flannel/veth stay alone), and wg0 is a plain .netdev
dnf -y remove 'NetworkManager*'
if rpm -qa | grep '^NetworkManager'; then echo 'NetworkManager still installed' >&2; exit 1; fi
rpm -q systemd-networkd systemd-resolved bootc

# --- strip what this machine never uses --------------------------------------
# Whole packages via dnf, so the rpmdb (and chunkah's per-package layers) stay
# accurate. All come with the base image (what the install above would bring
# and we don't want, it doesn't: no weak deps, labhf-stubs); all leaves or only
# weakly wanted. The check below fails the build if a removal ever drags in
# something that matters.
strip_pkgs=(
    'qemu-user-static*'                        # foreign-arch containers (175M)
    python3-boto3 python3-botocore python3-s3transfer   # AWS SDK (125M)
    nvidia-gpu-firmware                        # nouveau firmware; blacklisted (101M)
    atheros-firmware mt7xxx-firmware brcmfmac-firmware tiwilink-firmware
    nxpwireless-firmware qcom-wwan-firmware    # Wi-Fi / WWAN chips (~95M)
    intel-gpu-firmware intel-npu-firmware intel-audio-firmware cirrus-audio-firmware
    microcode_ctl                              # Intel CPU microcode (AMD here)
    kexec-tools makedumpfile                   # no kdump: kexec_load_disabled=1
    7zip os-prober xfsprogs efibootmgr         # less's weak dep; grub; no XFS; systemd-boot sets its entries
    # what the full fedora-bootc base brings for other kinds of machines:
    sssd-ad sssd-ipa sssd-krb5 sssd-ldap sssd-common sssd-client sssd-nfs-idmap adcli
    libsmbclient samba-client-libs samba-core-libs samba-ndr-libs samba-common
                                               # AD/IPA/LDAP logins; authselect profile is local
    nfs-utils nfs-common-utils nfsv3-client-utils nfsv4-client-utils nfs-client-utils
    rpcbind gssproxy quota                     # NFS: modules blocked, rpc_pipefs masked
    lvm2 lvm2-libs device-mapper-persistent-data udisks2 libudisks2
    btrfs-progs exfatprogs f2fs-tools nilfs-utils ntfs-3g ntfsprogs udftools
                                               # storage: mdadm + LUKS + ext4 only
    clevis clevis-luks clevis-pin-tpm2 clevis-systemd  # TPM unlock is systemd-cryptenroll
    dracut-squash squashfs-tools               # squashfs: module blocked
    fwupd libqmi libmbim ModemManager-glib     # firmware updates: BIOS/vendor tools instead
    avahi                                      # mDNS; the firewall doesn't let 5353 in
    toolbox sos WALinuxAgent-udev cloud-utils-growpart
    console-login-helper-messages console-login-helper-messages-profile
    flatpak-session-helper fuse-overlayfs criu stalld zram-generator chunkah
                                               # dev/cloud/desktop tools; sos is Python
    man-db groff-base net-tools iptables-services gawk-all-langpacks bind-utils bind-libs
                                               # no docs shipped; legacy tools
    polkit polkit-libs                         # admin is sudo only; its setuid helper is stripped
    kmscon                                     # DRM console; plain getty on fbcon instead (finalize.sh)
    adwaita-mono-fonts adwaita-sans-fonts fonts-filesystem  # no fontconfig user left; the dashboard embeds its font
    # kept on purpose: cracklib-dicts (pam_pwquality), glibc-gconv-extra (glibc),
    # nvme-cli sg3_utils lsof ethtool socat iproute-tc jq vim-minimal irqbalance
)
mapfile -t present < <(rpm -qa --qf '%{NAME}\n' "${strip_pkgs[@]}" | sort -u)
(( ${#present[@]} )) && dnf -y remove "${present[@]}"
# No Python on the machine (~59M). kea (kea-shell), xorg-x11-drv-nvidia
# (nvidia-networking-bug-report.py) and libwacom (libwacom-update-db, via
# cage's libinput) require python3 only for scripts nothing runs, and those
# are dead now; a dnf remove would take cage, kea and the driver with it. SELinux file contexts come from
# a CIL module (semodule) instead of semanage: see finalize.sh.
rpm -qa --qf '%{NAME}\n' 'python*' mpdecimal | xargs -r rpm -e --nodeps
keep=(kernel-core bootc skopeo podman cage mesa-dri-drivers llvm-libs libwayland-egl libglvnd-egl
      linux-firmware amd-gpu-firmware amd-ucode-firmware realtek-firmware
      xorg-x11-drv-nvidia xorg-x11-drv-nvidia-cuda-libs nvidia-container-toolkit
      "cri-o${CRIO_MINOR}" conmon crun
      container-selinux k3s-selinux systemd-networkd fuse3)
rpm -q "${keep[@]}"
if rpm -qa 'qemu-user-static*' python3-botocore nvidia-gpu-firmware localsearch \
        pipewire nvidia-settings gtk3 grubby grub2-tools mesa-vulkan-drivers \
        xdg-desktop-portal python3 policycoreutils-python-utils \
        sssd-common avahi fwupd lvm2 nfs-utils polkit kmscon fontconfig adwaita-sans-fonts | grep .; then
    echo "strip list not removed, or installed after all" >&2; exit 1
fi
# what labhf-stubs stands in for really is absent (rpm -qa above checks names)
for f in /usr/bin/nvidia-settings /usr/bin/grubby /usr/sbin/semanage; do
    if [[ -e $f ]]; then echo "$f installed" >&2; exit 1; fi
done
if command -v python3; then echo "python3 still installed" >&2; exit 1; fi

# docs and translations the base image already shipped (ours are skipped by
# tsflags=nodocs and _install_langs above). rpm -V reports them as missing.
rm -rf /usr/share/doc/* /usr/share/man/* /usr/share/info/*
find /usr/share/locale -mindepth 1 -maxdepth 1 -type d ! -name 'en' ! -name 'en_*' -exec rm -rf {} +

# The kmod must never be rebuilt on the host
rpm -q akmod-nvidia && dnf -y remove akmod-nvidia akmods || true

# we boot systemd-boot only (grubby, which xorg-x11-drv-nvidia requires, is
# labhf-stubs); nothing may have brought grub back
rpm -qa 'grub2-*' grubby | xargs -r rpm -e --nodeps
# own Secure Boot keys, no shim (dnf protects it, so rpm)
rpm -qa shim-x64 mokutil | xargs -r rpm -e
rm -rf /boot/grub2 /etc/grub.d /etc/default/grub /etc/systemd/user/timers.target.wants/grub-boot-success.timer

# akmods/kmods leave units around that try to build at boot
systemctl disable akmods.service 2>/dev/null || true

bootc --version
