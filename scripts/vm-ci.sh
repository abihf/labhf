#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# CI smoke test of the built image in QEMU (Secure Boot OVMF with our keys,
# swtpm): install it to vm/disk.raw, boot headless, type the LUKS passphrase
# through the QEMU monitor, ssh in and check the basics.
# Runs as root on the runner, after scripts/ci-build.sh (image in root's podman
# storage) and `make tools vm-vars`. Env: IMAGE (default localhost/labhf:ci).
set -euo pipefail
cd "$(dirname "$0")/.."
: "${IMAGE:=localhost/labhf:ci}" "${LUKS_WAIT:=45}" "${SSH_TIMEOUT:=240}"
# letters and digits only: typed with `sendkey`
luks=labhfcitestpassphrase
ssh_opts=(-p 2222 -i vm/ci-key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes)
vmssh() { ssh "${ssh_opts[@]}" abi@localhost "$@"; }

mkdir -p vm
rm -f vm/ci-key vm/ci-key.pub
ssh-keygen -q -t ed25519 -N '' -f vm/ci-key

# /dev of a container does not get nodes for new loop partitions: the real
# devtmpfs (one instance for the whole kernel) does
mkdir -p /run/hostdev
mountpoint -q /run/hostdev || mount -t devtmpfs devtmpfs /run/hostdev

PODMAN=podman INSTALL_RUN_ARGS=${INSTALL_RUN_ARGS:---pid=host} INSTALL_DEV=/run/hostdev INSTALL_DEBUG=1 INSTALL_SOURCE_ARCHIVE=1 IMAGE=$IMAGE SSH_PUBKEY="$(cat vm/ci-key.pub)" \
    LUKS_PASSWORD=$luks ABI_PASSWORD=$luks scripts/vm-install.sh

[[ -w /dev/kvm ]] || { echo "::error::no /dev/kvm: vm-run.sh needs KVM"; exit 1; }
dump() { echo "--- serial"; tail -n 60 vm/serial.log 2>/dev/null || true; echo "--- swtpm"; tail -n 20 vm/tpm/swtpm.log 2>/dev/null || true; }
trap 'echo quit | socat - UNIX-CONNECT:vm/mon >/dev/null 2>&1 || true' EXIT

rm -f vm/mon vm/serial.log
# guest size: 6G / 4 CPUs, less on a small runner (leave 1G for the host)
host_mb=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
vm_mb=$(( host_mb > 7168 ? 6144 : host_mb - 1024 ))
echo "host: $(nproc) CPUs, ${host_mb}M; guest: $(( $(nproc) < 4 ? $(nproc) : 4 )) CPUs, ${vm_mb}M"
(( vm_mb >= 3072 )) || echo "::warning::runner has little memory (${host_mb}M): the VM may be too slow or run out"
VM_GL=0 VM_DISPLAY=none VM_SERIAL=file:vm/serial.log VM_MEM=${vm_mb}M \
VM_CPUS=$(( $(nproc) < 4 ? $(nproc) : 4 )) \
VM_QEMU_ARGS="-daemonize -monitor unix:vm/mon,server,nowait" scripts/vm-run.sh

# the prompt is on the (virtual) screen only: wait, then type
sleep "$LUKS_WAIT"
{
    for ((i = 0; i < ${#luks}; i++)); do echo "sendkey ${luks:i:1}"; sleep 0.1; done
    echo "sendkey ret"; sleep 1
} | socat - UNIX-CONNECT:vm/mon >/dev/null

for ((t = 0; t < SSH_TIMEOUT; t += 5)); do
    vmssh true 2>/dev/null && break
    sleep 5
done
vmssh true || { echo "::error::VM did not come up (LUKS unlock or boot failed)"; dump; exit 1; }

fail=0
check() { # check NAME COMMAND...: command runs in the VM as root
    local name=$1; shift
    if out=$(vmssh sudo bash -c "$(printf '%q ' "$@")" 2>&1); then echo "ok   $name"
    else echo "FAIL $name: $out"; fail=1; fi
}
check "no failed units"      bash -c '[[ -z $(systemctl --failed --no-legend --plain) ]] || { systemctl --failed --plain; exit 1; }'
check "Secure Boot enabled"  bash -c 'bootctl status 2>/dev/null | grep -q "Secure Boot: enabled"'
check "composefs verity"     bash -c 'findmnt -no OPTIONS / | grep -q "verity=require"'
check "state is mounted"     findmnt /sysroot/state
check "lockdown"             bash -c 'grep -q "\[confidentiality\]" /sys/kernel/security/lockdown'
check "SELinux enforcing"    bash -c '[[ $(getenforce) == Enforcing ]]'
check "TPM present"          bash -c 'ls -l /dev/tpm* /sys/class/tpm 2>&1; cat /sys/class/tpm/tpm0/tpm_version_major 2>&1; dmesg 2>&1 | grep -i tpm | head -n 8; lsmod | grep -i tpm; test -c /dev/tpmrm0' 
check "no python3"           bash -c '! command -v python3'
check "k3s node ready"       bash -c 'for i in $(seq 60); do kubectl get --raw /readyz >/dev/null 2>&1 && break; sleep 3; done; kubectl wait --for=condition=Ready node --all --timeout=300s'
check "no SELinux denials"   bash -c '! ausearch --input-logs -m avc -ts boot 2>/dev/null | grep -q "avc:"'

(( fail == 0 )) || { dump; exit 1; }
echo "all checks passed"
