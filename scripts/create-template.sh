#!/usr/bin/env bash
# Run on a Proxmox VE node, from anywhere in this repo: builds the node image
# (default.nix) and turns it into a VM template for CAPMOX (TEMPLATE_VMID).
#
# The template is named after the VM name in the vzdump (nixos-<NixOS label>)
# plus the image's build date and time (YYYYMMDD-HHMM, local time; Proxmox VM
# names can't contain ':'), and gets the lowest free VMID >= VMID_START.
#
# The template must be on shared storage (e.g. NFS) so CAPMOX can full-clone it
# onto every node; Proxmox only clones to another node from shared storage.
#
# Usage: scripts/create-template.sh [storage]   (default: capi-templates)
set -euo pipefail

STORAGE="${1:-${STORAGE:-capi-templates}}"
VMID_START="${VMID_START:-2100}"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run as root on a Proxmox VE node"
command -v qm >/dev/null || die "qm not found; run this on a Proxmox VE node"
command -v nix-build >/dev/null || die "nix-build not found"

storage_type="$(pvesm status --storage "$STORAGE" 2>/dev/null | awk 'NR == 2 {print $2}' || true)"
[[ -n $storage_type ]] || die "storage '$STORAGE' not found or not active on this node (see: pvesm status)"
case $storage_type in
  nfs | cifs | rbd | cephfs | glusterfs) ;;
  *) grep -A20 -E "^[a-z]+: $STORAGE\$" /etc/pve/storage.cfg | sed '/^$/q' | grep -qE '^\s+shared 1' ||
    log "WARNING: storage '$STORAGE' ($storage_type) is not shared; CAPMOX can only clone this template on $(hostname)" ;;
esac

cd "$(dirname "$0")/.."

log "Building image (nix-build)"
nix-build

shopt -s nullglob
images=(result/vzdump-qemu-*.vma.zst)
[[ ${#images[@]} -eq 1 ]] || die "expected one result/vzdump-qemu-*.vma.zst, found ${#images[@]}"
image="${images[0]}"

# When the build output was registered in the Nix store, i.e. built (or
# downloaded); falls back to today. Store paths themselves have mtime 1970.
built_epoch="$(nix --extra-experimental-features nix-command path-info --json "$(readlink -f result)" 2>/dev/null |
  sed -n 's/.*"registrationTime":\([0-9]*\).*/\1/p' | head -n1 || true)"
build_date="$(date -d "@${built_epoch:-$(date +%s)}" +%Y%m%d-%H%M)"

vzdump_name="$(basename "$image" .vma.zst)"
vzdump_name="${vzdump_name#vzdump-qemu-}"
name="${vzdump_name}-${build_date}"

# Lowest VMID >= VMID_START used by no VM or container on any node of the
# cluster (/etc/pve/nodes holds every node's configs, not just this host's).
vmid="$VMID_START"
while compgen -G "/etc/pve/nodes/*/qemu-server/$vmid.conf" >/dev/null ||
  compgen -G "/etc/pve/nodes/*/lxc/$vmid.conf" >/dev/null; do
  vmid=$((vmid + 1))
done

log "Restoring $image as VM $vmid ($name) on storage $STORAGE"
qmrestore "$image" "$vmid" --storage "$STORAGE" --unique true
qm set "$vmid" --name "$name" --boot order=virtio0
qm template "$vmid"

log "Template ready: VMID $vmid, name $name"
log "Set TEMPLATE_VMID: \"$vmid\" and PROXMOX_SOURCENODE: \"$(hostname)\" in ~/.cluster-api/clusterctl.yaml"
