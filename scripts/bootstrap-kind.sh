#!/usr/bin/env bash
# Create the local kind bootstrap (management) cluster on rootless podman.
# Used as the temporary Cluster API management cluster before pivoting
# (clusterctl move) to the self-managed Proxmox cluster.
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-capmox-bootstrap}"
KIND_VERSION="${KIND_VERSION:-v0.33.0}"
KIND_NODE_IMAGE="${KIND_NODE_IMAGE:-}" # empty = kind's default for KIND_VERSION
INSTALL_DIR="${INSTALL_DIR:-/usr/local/bin}"
SUDO="${SUDO:-sudo}" # e.g. SUDO="sudo -A" for askpass
# Every change made by this script is recorded here so `revert` can undo
# exactly that (and leave pre-existing tools/config alone).
STATE_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/capmox-bootstrap/changes"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -ne 0 ]] || die "run as your normal user (rootless podman); sudo is used where needed"
command -v apt-get >/dev/null || die "this script supports Debian/apt only"

case "$(uname -m)" in
  x86_64) ARCH=amd64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac

record() {
  mkdir -p "$(dirname "$STATE_FILE")"
  echo "$*" >>"$STATE_FILE"
}

installed_pkgs() {
  dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' | awk '$1 == "ii" {print $2}' | sort
}

install_podman() {
  if command -v podman >/dev/null; then
    log "podman already installed: $(podman --version)"
    return
  fi
  log "Installing podman"
  local before new
  before="$(installed_pkgs)"
  $SUDO apt-get update
  $SUDO apt-get install -y podman uidmap slirp4netns fuse-overlayfs dbus-user-session
  new="$(comm -13 <(echo "$before") <(installed_pkgs) | xargs)"
  [[ -z $new ]] || record apt "$new"
}

ensure_subids() {
  local user file start changed=0
  user="$(id -un)"
  for file in /etc/subuid /etc/subgid; do
    grep -q "^${user}:" "$file" 2>/dev/null && continue
    # Allocate the next free 65536-id block after any existing ranges.
    start="$(awk -F: 'BEGIN{m=100000} {e=$2+$3; if (e>m) m=e} END{print m}' "$file" 2>/dev/null || echo 100000)"
    changed=1
    log "Allocating ${file##*/} range ${start}-$((start + 65535)) for $user"
    if [[ $file == /etc/subuid ]]; then
      $SUDO usermod --add-subuids "${start}-$((start + 65535))" "$user"
      record subuid "${start}-$((start + 65535))"
    else
      $SUDO usermod --add-subgids "${start}-$((start + 65535))" "$user"
      record subgid "${start}-$((start + 65535))"
    fi
  done
  [[ $changed -eq 0 ]] || podman system migrate
}

# Rootless kind needs the cpu, cpuset, io, memory and pids cgroup v2
# controllers delegated to the user session (Debian only delegates
# cpu/memory/pids by default). Scoped to this user and these controllers only.
# https://kind.sigs.k8s.io/docs/user/rootless/
KIND_CGROUP_CONTROLLERS=(cpu cpuset io memory pids)

delegation_configured() {
  local configured c
  configured=" $(systemctl show "user@$(id -u).service" -p DelegateControllers --value) "
  for c in "${KIND_CGROUP_CONTROLLERS[@]}"; do
    [[ $configured == *" $c "* ]] || return 1
  done
}

ensure_cgroup_delegation() {
  [[ "$(stat -fc %T /sys/fs/cgroup)" == cgroup2fs ]] || die "cgroup v2 is required for rootless kind"

  local user_svc conf
  user_svc="/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service"
  conf="/etc/systemd/system/user@$(id -u).service.d/delegate.conf"
  if ! delegation_configured; then
    log "Delegating cgroup controllers (${KIND_CGROUP_CONTROLLERS[*]}) to user@$(id -u).service"
    $SUDO mkdir -p "$(dirname "$conf")"
    printf '[Service]\nDelegate=%s\n' "${KIND_CGROUP_CONTROLLERS[*]}" | $SUDO tee "$conf" >/dev/null
    $SUDO systemctl daemon-reload
    record delegate "$conf"
  fi
  grep -qw cpuset "$user_svc/cgroup.controllers" 2>/dev/null ||
    die "cgroup delegation configured; log out and back in (or reboot), then re-run this script"

  # A user manager started before delegation was enabled won't pass the new
  # controllers down; re-exec it in place (no logout, running apps survive).
  if ! grep -qw cpuset "$user_svc/cgroup.subtree_control"; then
    log "Re-executing user systemd manager to pick up delegated controllers"
    systemctl --user daemon-reexec
    sleep 2
  fi
  log "cgroup delegation OK: $(cat "$user_svc/cgroup.subtree_control")"
}

# Netfilter modules kind nodes need when running rootless.
ensure_kernel_modules() {
  local conf=/etc/modules-load.d/kind-rootless.conf
  if [[ "$(systemd-detect-virt --container 2>/dev/null || true)" != none ]]; then
    log "Running in a container: ensure ip6_tables ip6table_nat ip_tables iptable_nat are loaded on the host"
    return
  fi
  if [[ ! -f $conf ]]; then
    printf 'ip6_tables\nip6table_nat\nip_tables\niptable_nat\n' | $SUDO tee "$conf" >/dev/null
    record modules
  fi
  log "Loading iptables kernel modules"
  $SUDO modprobe -a ip6_tables ip6table_nat ip_tables iptable_nat
}

install_kind() {
  if command -v kind >/dev/null && [[ "$(kind version -q 2>/dev/null)" == "${KIND_VERSION#v}" ]]; then
    log "kind $KIND_VERSION already installed"
    return
  fi
  log "Installing kind $KIND_VERSION"
  command -v kind >/dev/null || record kind
  local tmp
  tmp="$(mktemp)"
  curl -fsSLo "$tmp" "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-${ARCH}"
  $SUDO install -m 0755 "$tmp" "$INSTALL_DIR/kind"
  rm -f "$tmp"
}

install_kubectl() {
  if command -v kubectl >/dev/null; then
    log "kubectl already installed"
    return
  fi
  log "Installing kubectl"
  local ver tmp
  ver="$(curl -fsSL https://dl.k8s.io/release/stable.txt)"
  tmp="$(mktemp)"
  curl -fsSLo "$tmp" "https://dl.k8s.io/release/${ver}/bin/linux/${ARCH}/kubectl"
  $SUDO install -m 0755 "$tmp" "$INSTALL_DIR/kubectl"
  rm -f "$tmp"
  record kubectl
}

create_cluster() {
  export KIND_EXPERIMENTAL_PROVIDER=podman
  if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
    log "kind cluster '$CLUSTER_NAME' already exists"
  else
    log "Creating kind cluster '$CLUSTER_NAME'"
    local args=(--name "$CLUSTER_NAME" --wait 5m) prev_ctx
    [[ -n $KIND_NODE_IMAGE ]] && args+=(--image "$KIND_NODE_IMAGE")
    prev_ctx="$(kubectl config current-context 2>/dev/null || true)"
    [[ -z $prev_ctx ]] || record kubecontext "$prev_ctx"
    systemd-run --user --scope --quiet -p Delegate=yes kind create cluster "${args[@]}"
    record cluster "$CLUSTER_NAME"
  fi
  kubectl --context "kind-$CLUSTER_NAME" get nodes -o wide
}

# Undo everything recorded in $STATE_FILE, newest first.
revert() {
  [[ -s $STATE_FILE ]] || die "nothing to revert ($STATE_FILE is missing or empty)"
  local key arg wiped=0
  # Rootless podman storage is owned by subuids, so it must be wiped (after
  # the cluster is gone) while the subuid mapping still exists.
  wipe_podman_data() {
    [[ $wiped -eq 0 ]] && grep -q '^apt ' "$STATE_FILE" && command -v podman >/dev/null || return 0
    log "Removing podman user data (containers, images)"
    podman system reset --force || true
    rm -rf "$HOME/.local/share/containers" "$HOME/.config/containers"
    wiped=1
  }

  while read -r key arg <&3; do
    case $key in
      cluster)
        log "Deleting kind cluster '$arg'"
        KIND_EXPERIMENTAL_PROVIDER=podman kind delete cluster --name "$arg"
        ;;
      kubecontext)
        log "Restoring kubectl context '$arg'"
        kubectl config use-context "$arg" || log "context '$arg' no longer exists, skipping"
        ;;
      kubectl | kind)
        log "Removing $INSTALL_DIR/$key"
        $SUDO rm -f "$INSTALL_DIR/$key"
        ;;
      modules)
        log "Removing kernel module autoload config"
        $SUDO rm -f /etc/modules-load.d/kind-rootless.conf
        ;;
      delegate)
        arg="${arg:-/etc/systemd/system/user@.service.d/delegate.conf}"
        log "Removing cgroup delegation override $arg"
        $SUDO rm -f "$arg"
        $SUDO rmdir --ignore-fail-on-non-empty "$(dirname "$arg")"
        $SUDO systemctl daemon-reload
        ;;
      subuid | subgid)
        wipe_podman_data
        log "Removing $key range $arg"
        # usermod --del-sub*ids refuses while the user has running processes.
        $SUDO sed -i "/^$(id -un):${arg%-*}:$((${arg#*-} - ${arg%-*} + 1))\$/d" "/etc/$key"
        ;;
      apt)
        wipe_podman_data
        log "Purging packages: $arg"
        # shellcheck disable=SC2086
        $SUDO apt-get purge -y $arg
        ;;
      *) log "Unknown state entry '$key $arg', skipping" ;;
    esac
    # Drop the entry once undone so a failed revert can be re-run.
    sed -i '$d' "$STATE_FILE"
  done 3< <(tac "$STATE_FILE")
  rm -f "$STATE_FILE"
  rmdir --ignore-fail-on-non-empty "$(dirname "$STATE_FILE")"
  log "Revert complete. Log out and back in to drop the user manager's delegated cgroup controllers."
}

up() {
  install_podman
  ensure_subids
  ensure_cgroup_delegation
  ensure_kernel_modules
  install_kind
  install_kubectl
  create_cluster

  log "Bootstrap cluster ready. kubectl context: kind-$CLUSTER_NAME"
  log "Remember: export KIND_EXPERIMENTAL_PROVIDER=podman when using kind directly"
}

case "${1:-up}" in
  up) up ;;
  revert) revert ;;
  *) die "usage: $0 [up|revert]" ;;
esac
