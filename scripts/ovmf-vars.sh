#!/usr/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Create OVMF vars with our PK/KEK/db enrolled and Secure Boot on (tools container).
# Fedora's TPM-enabled firmware is the 4M build, shipped as qcow2 only (the raw
# 2M OVMF_CODE.secboot.fd has no TPM support: PCRs stay zero, no event log).
# CI has only db.key/db.crt and the public .auth files (PK/KEK stay offline):
# without keys/PK.crt a throwaway PK/KEK is generated, enough to boot the image.
set -euo pipefail
ovmf=/usr/share/edk2/ovmf
if [[ -f /work/keys/PK.crt && -f /work/keys/KEK.crt && -f /work/keys/GUID ]]; then
    guid=$(cat /work/keys/GUID); pk=/work/keys/PK.crt; kek=/work/keys/KEK.crt
else
    echo "no keys/PK.crt: using a throwaway PK/KEK (test VM only)" >&2
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    guid=$(uuidgen --random)
    openssl req -newkey rsa:2048 -nodes -keyout "$tmp/k.key" -new -x509 -sha256 \
        -days 30 -subj "/CN=labhf ci PK/" -out "$tmp/k.crt"
    pk=$tmp/k.crt; kek=$tmp/k.crt
fi
virt-fw-vars \
    --input "$ovmf/OVMF_VARS_4M.qcow2" \
    --secure-boot \
    --set-pk  "$guid" "$pk" \
    --add-kek "$guid" "$kek" \
    --add-db  "$guid" /work/keys/db.crt \
    --output /work/vm/OVMF_VARS.qcow2
cp "$ovmf/OVMF_CODE_4M.secboot.qcow2" /work/vm/OVMF_CODE.secboot.qcow2
rm -f /work/vm/OVMF_CODE.secboot.fd
