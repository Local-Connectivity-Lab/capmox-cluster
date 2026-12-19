# NixOS Proxmox VM template for CAPMOX (Cluster API Provider Proxmox) nodes.
#
#   nix-build   ->  result/vzdump-qemu-*.vma.zst  (qmrestore it, then `qm template`)
#
# Stripped down from ../kubernetes-code-and-maintenence/default.nix: everything
# cluster-specific (VIP, IPs, kube-vip, CNI) comes from CAPMOX/CAPI at clone time
# through a cloud-init NoCloud ISO, so the image only provides CRI-O, kubeadm,
# kubelet and what cloud-init/CAPMOX need to drive them.
let
  # Pinned NixOS 26.11 (stable), independent of the build machine's channels.
  # To bump: take the latest commit of the nixos-26.11 branch, set
  # sha256 = pkgs.lib.fakeHash, build, and copy the real hash from the error.
  nixpkgsSrc = builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/ff8c1669a92f2e940794464130164ea73ed8c9a6.tar.gz";
    sha256 = "sha256-8pBgmprtVWV3hA7J31K7NwHl9W8G9B27mjrBEAHa/yM=";
  };

  # Single place to bump Kubernetes (kubeadm/kubelet/kubectl) and CRI-O together.
  # CRI-O minor must match the Kubernetes minor; patch releases are independent.
  # KUBERNETES_VERSION in the CAPI cluster manifest must equal versions.kubernetes.version.
  # To bump: change the versions, set each hash = pkgs.lib.fakeHash, build, and
  # copy the real hashes from the errors.
  k8sMinor = "1.37";
  versions = {
    kubernetes = {
      version = "${k8sMinor}.4";
      hash = "sha256-0LvsFFb4hvgD55Z5LtUmYbas56nEl+LZeSMORn06lvs=";
    };
    crio = {
      version = "${k8sMinor}.5";
      hash = "sha256-D+n4118YAp+8y0Sxtl35dXivKd4zO1UWmxuYDVeAwtk=";
    };
  };

  configuration = { pkgs, lib, ... }:
  let
    # Prints this node's own IPv4 address on the default-route interface. kube-vip
    # adds the control-plane VIP to that interface as a /32, so skip /32s; otherwise
    # a restarted kubelet may report the VIP as its InternalIP.
    k8sNodeIp = pkgs.writeShellApplication {
      name = "k8s-node-ip";
      runtimeInputs = with pkgs; [ iproute2 gawk coreutils ];
      text = ''
        iface=$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
        [ -n "$iface" ] || { echo "k8s-node-ip: no default route" >&2; exit 1; }
        ip=$(ip -4 -o addr show dev "$iface" scope global \
          | awk '{split($4, a, "/"); if (a[2] != "32") { print a[1]; exit }}')
        [ -n "$ip" ] || { echo "k8s-node-ip: no address on $iface" >&2; exit 1; }
        echo "$ip"
      '';
    };

    # Tools kubeadm (preflight, init/join) and CAPI's bootstrap commands need on PATH.
    kubeadmTools = with pkgs; [
      kubernetes # kubeadm, kubelet
      cri-tools
      conntrack-tools socat ethtool iptables iproute2 util-linux
    ];
  in {
    nixpkgs.hostPlatform = "x86_64-linux";

    system.stateVersion = "26.11";

    # CAPMOX attaches its own NoCloud ISO (ide0) per VM. Proxmox's cloud-init drive
    # (ide2) would be a second `cidata` source, so the template must not have one.
    image.modules.proxmox = {
      proxmox.cloudInit.enable = false;
    };

    # What proxmox.cloudInit.enable would otherwise set up.
    networking.hostName = lib.mkForce ""; # set by cloud-init from CAPMOX's metadata
    networking.useDHCP = false; # static IPs from CAPMOX's network-config (IPAM)
    services.cloud-init = {
      enable = true;
      network.enable = true;
      extraPackages = kubeadmTools;
    };
    # CAPMOX's network-config puts DNS servers on the interface (networkd DNS=).
    services.resolved.enable = true;

    services.cloud-init.settings = {
      datasource_list = [ "NoCloud" ];

      # Leave SSH host keys to NixOS (generated per VM on first boot; the image has none).
      # cloud-init's default delete-and-regenerate races sshd's own key generation and
      # could leave only ssh-mldsa44-ed25519, which most ssh clients can't negotiate.
      ssh_deletekeys = false;
      ssh_genkeytypes = [ ];

      # Only modules that exist in this cloud-init and are needed for CAPI bootstrap.
      # NixOS's defaults include modules cloud-init no longer has (migrator,
      # rightscale_userdata); those warnings make `cloud-init status` exit non-zero,
      # which CAPMOX treats as a failed machine. Disk growth is done by NixOS itself.
      cloud_init_modules = [
        "seed_random"
        "bootcmd"
        "write_files"
        "set_hostname"
        "update_hostname"
        "users_groups"
        "ssh"
      ];
      cloud_config_modules = [ "runcmd" ];
      cloud_final_modules = [
        "scripts_per_once"
        "scripts_per_boot"
        "scripts_per_instance"
        "scripts_user" # runs CAPI's runcmd: kubeadm init/join
        "final_message"
      ];
    };

    # CAPMOX polls `cloud-init status` through the guest agent (guest-exec), which
    # searches qemu-ga's own PATH.
    systemd.services.qemu-guest-agent.path = [ pkgs.cloud-init ];

    # CAPMOX's cluster templates write `#!/bin/bash` scripts (/etc/kube-vip-prepare.sh).
    systemd.tmpfiles.rules = [ "L+ /bin/bash - - - - ${pkgs.bash}/bin/bash" ];

    services.openssh.settings.PermitRootLogin = "prohibit-password";

    # Pin CRI-O and Kubernetes to the versions defined in `versions` above.
    nixpkgs.overlays = [
      (final: prev: {
        cri-o-unwrapped = prev.cri-o-unwrapped.overrideAttrs (old: {
          inherit (versions.crio) version;
          src = prev.fetchFromGitHub {
            owner = "cri-o";
            repo = "cri-o";
            tag = "v${versions.crio.version}";
            inherit (versions.crio) hash;
          };
        });

        # kubectl is built from this same derivation, so it follows automatically.
        kubernetes = prev.kubernetes.overrideAttrs (old: {
          inherit (versions.kubernetes) version;
          src = prev.fetchFromGitHub {
            owner = "kubernetes";
            repo = "kubernetes";
            tag = "v${versions.kubernetes.version}";
            inherit (versions.kubernetes) hash;
          };
        });
      })
    ];

    virtualisation.cri-o.enable = true;
    # CNI providers (Cilium, Calico, ...) drop their plugin binaries into /opt/cni/bin.
    virtualisation.cri-o.settings.crio.network.plugin_dirs = lib.mkForce [
      "${pkgs.cni-plugins}/bin"
      "/opt/cni/bin"
    ];
    # Drop CRI-O's default bridge network so the node stays NotReady until the
    # real CNI is installed, instead of pods landing on 10.85.0.0/16.
    environment.etc."cni/net.d/10-crio-bridge.conflist".enable = lib.mkForce false;
    environment.etc."cni/net.d/99-loopback.conflist".enable = lib.mkForce false;

    # kubelet unit equivalent to upstream's kubelet.service + 10-kubeadm.conf.
    # It crash-loops until `kubeadm init`/`join` writes its config, which is expected.
    systemd.services.kubelet = {
      description = "kubelet: The Kubernetes Node Agent";
      documentation = [ "https://kubernetes.io/docs/" ];
      wants = [ "network-online.target" "crio.service" ];
      after = [ "network-online.target" "crio.service" ];
      wantedBy = [ "multi-user.target" ];
      path = with pkgs; [
        util-linux iproute2 iptables ethtool socat conntrack-tools
        coreutils findutils kmod e2fsprogs
      ];
      environment = {
        KUBELET_KUBECONFIG_ARGS = "--bootstrap-kubeconfig=/etc/kubernetes/bootstrap-kubelet.conf --kubeconfig=/etc/kubernetes/kubelet.conf";
        KUBELET_CONFIG_ARGS = "--config=/var/lib/kubelet/config.yaml";
      };
      unitConfig.StartLimitIntervalSec = 0;
      preStart = ''
        echo "KUBELET_NODE_IP_ARGS=--node-ip=$(${k8sNodeIp}/bin/k8s-node-ip)" > /run/kubelet-node-ip.env
      '';
      serviceConfig = {
        # Written by kubeadm; populates KUBELET_KUBEADM_ARGS (incl. CAPMOX's provider-id).
        EnvironmentFile = [
          "-/var/lib/kubelet/kubeadm-flags.env"
          "-/etc/default/kubelet"
          "-/run/kubelet-node-ip.env" # written by preStart
        ];
        ExecStart = "${pkgs.kubernetes}/bin/kubelet $KUBELET_KUBECONFIG_ARGS $KUBELET_CONFIG_ARGS $KUBELET_KUBEADM_ARGS $KUBELET_NODE_IP_ARGS $KUBELET_EXTRA_ARGS";
        Restart = "always";
        RestartSec = 10;
      };
    };

    # Node-to-node traffic depends on the CNI chosen at cluster creation; rely on
    # the VM network being private instead of a host firewall.
    networking.firewall.enable = false;

    swapDevices = lib.mkForce [ ];

    # Kubernetes networking prerequisites
    boot.kernelModules = [ "overlay" "br_netfilter" ];
    boot.kernel.sysctl = {
      "net.ipv4.ip_forward" = 1;
      "net.bridge.bridge-nf-call-iptables" = 1;
      "net.bridge.bridge-nf-call-ip6tables" = 1;
    };

    environment.systemPackages = kubeadmTools ++ [ pkgs.kubectl k8sNodeIp ];
  };

  nixosConfig = import "${nixpkgsSrc}/nixos" {
    configuration = configuration;
  };
in
  nixosConfig.config.system.build.images.proxmox
