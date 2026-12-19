# capmox-cluster

Cluster API (CAPMOX) bootstrap of a self-managed 3-node Kubernetes cluster on Proxmox VE.

## 1. Bootstrap cluster (kind on rootless podman)

```bash
./scripts/bootstrap-kind.sh
```

Installs podman (Debian), kind and kubectl if missing, configures rootless
prerequisites (subuid/subgid, delegating the `cpu cpuset io memory pids`
cgroup v2 controllers to the current user only) and creates the kind
cluster `capmox-bootstrap` (kubectl context `kind-capmox-bootstrap`).

Overrides: `CLUSTER_NAME`, `KIND_VERSION`, `KIND_NODE_IMAGE`, `INSTALL_DIR`,
`SUDO` (e.g. `SUDO="sudo -A"`).

Every change the script makes is recorded in
`~/.local/state/capmox-bootstrap/changes`. To undo exactly those changes
(delete the cluster, restore the previous kubectl context, remove kind,
purge the podman packages and data, remove subuid/subgid ranges and cgroup
delegation):

```bash
./scripts/bootstrap-kind.sh revert
```

When using kind directly: `export KIND_EXPERIMENTAL_PROVIDER=podman`.
Delete with `KIND_EXPERIMENTAL_PROVIDER=podman kind delete cluster --name capmox-bootstrap`.


created proxmox admin user with token
```
pveum user add capmox@pve
pveum aclmod / -user capmox@pve -role PVEVMAdmin
pveum user token add capmox@pve capi -privsep 0
```

the cwd is ~/capmox on pve3
## 2. Node image ([default.nix](default.nix))

A NixOS Proxmox VM template with CRI-O, kubeadm and kubelet, stripped down from
`kubernetes-code-and-maintenence/default.nix`. Everything cluster-specific (IPs,
VIP, kube-vip, CNI) comes from CAPMOX through its cloud-init ISO.

Build it on a machine with Nix and KVM (it compiles Kubernetes and CRI-O):

```bash
nix-build    # -> result/vzdump-qemu-*.vma.zst
```

### Shared template storage (NFS)

Proxmox only clones a template onto another node if the template is on shared
storage (`qm clone --target`). A template on one node's local storage (e.g.
`local-zfs`) can only produce VMs on that node, so `ALLOWED_NODES` must be just
that node. To spread VMs across nodes, put the template on a small NFS share
(`capi-templates`) hosted on one node; the VMs are still cloned onto each node's
`local-zfs`.

Trade-off: losing one Proxmox node leaves etcd at 2/3 and the cluster keeps
running, but nothing replaces the lost VM until the node is back (CAPMOX can't
schedule while any allowed node is unreachable, and the template is unavailable
while the NFS node is down).

NFS setup, on the node hosting the share:

```bash
zfs create -o mountpoint=/srv/capi-templates rpool/capi-templates
apt install nfs-kernel-server
# Only the Proxmox nodes (not the VM network): the export allows root writes.
echo '/srv/capi-templates <pve1 IP>(rw,sync,no_subtree_check,no_root_squash) <pve2 IP>(rw,sync,no_subtree_check,no_root_squash) <pve3 IP>(rw,sync,no_subtree_check,no_root_squash)' >> /etc/exports
exportfs -ra
```

Then once, on any node (storage config is cluster-wide):

```bash
pvesm add nfs capi-templates --server <that node's IP> --export /srv/capi-templates --content images
pvesm status --storage capi-templates   # check on every node: should be active
```

The CAPMOX token also needs storage permissions (`PVEVMAdmin` has none): to
allocate the clones' disks, and to upload each VM's cloud-init ISO to the
node's ISO storage (normally `local`):

```bash
pveum aclmod /storage/local-zfs -user capmox@pve -role PVEDatastoreUser
pveum aclmod /storage/capi-templates -user capmox@pve -role PVEDatastoreUser
pveum aclmod /storage/local -user capmox@pve -role PVEDatastoreAdmin
```

### Creating the template

On a Proxmox node (as root, with Nix), build the image and turn it into a
template in one step:

```bash
scripts/create-template.sh [storage]   # default storage: capi-templates
```

It names the template `<vzdump VM name>-<build YYYYMMDD-HHMM>` (e.g.
`nixos-26.11.20261215.ff8c166-20261216-1600`), gives it the lowest VMID ≥ 2100
that is free on any node, warns if the storage isn't shared, and prints the
`TEMPLATE_VMID` / `PROXMOX_SOURCENODE` to use. Or by hand:

```bash
qmrestore vzdump-qemu-*.vma.zst 9000 --unique true --storage capi-templates
qm template 9000
```

CAPMOX settings that depend on this image:

- `KUBERNETES_VERSION` must equal `versions.kubernetes.version` in default.nix (`v1.37.4`).
- `BOOT_VOLUME_DEVICE: "virtio0"` (the image's disk is virtio0, not scsi0).
- In the generated cluster manifest's `ProxmoxMachineTemplate`s: add `storage: local-zfs`
  (clone target) and remove `format: "qcow2"` (ZFS stores disks as raw).
