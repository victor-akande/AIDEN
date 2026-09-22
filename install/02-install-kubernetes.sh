#!/bin/bash
# Install Kubernetes and create a cluster without kube-proxy, or join one as a worker.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/os.sh"

usage() { cat <<'U'
Usage: install/02-install-kubernetes.sh [options]
  --admin-user NAME    Also give this existing Linux user kubectl access
  --join               Join an existing cluster. Used by cluster/add-worker.sh, which
                       sends the address, token and key hash on standard input.
  --prepare            Install the packages and download what a worker needs, but do not join yet
  --yes                Ask nothing
U
}
ADMIN_USER='' JOIN=0 PREPARE=0 JOIN_ENDPOINT='' JOIN_TOKEN='' JOIN_HASH=''
while [ $# -gt 0 ]; do case $1 in
  --admin-user) need_value "$@"; ADMIN_USER=$2; shift 2;;
  --join) JOIN=1; shift;;
  --prepare) PREPARE=1; shift;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_root
if [ "$JOIN" = 1 ]; then
  # Through cat, because over SSH standard input can be a socket, which cannot be opened by name
  load_env <(cat) JOIN_ENDPOINT JOIN_TOKEN JOIN_HASH
  [ -n "$JOIN_ENDPOINT" ] && [ -n "$JOIN_TOKEN" ] && [ -n "$JOIN_HASH" ] || die "Incomplete details for joining. Use cluster/add-worker.sh on the main server."
  [ ! -f /etc/kubernetes/admin.conf ] || die "This server runs a cluster of its own, so it cannot join another."
fi
[ -z "$ADMIN_USER" ] || id "$ADMIN_USER" >/dev/null 2>&1 || die "User $ADMIN_USER does not exist. Create it first: useradd -m $ADMIN_USER && passwd $ADMIN_USER"
export KUBECONFIG=/etc/kubernetes/admin.conf

give_kubeconfig() { # user home
  local dir=$2/.kube
  mkdir -p "$dir"
  if [ -f "$dir/config" ] && ! cmp -s "$dir/config" /etc/kubernetes/admin.conf; then
    cp -a "$dir/config" "$dir/config.before-eden.$(date +%s)"
  fi
  install -m 0600 /etc/kubernetes/admin.conf "$dir/config"
  chown -R "$1:" "$dir"
  record_state kubeconfigs "$dir/config"
}

if [ -f /etc/kubernetes/admin.conf ]; then
  if kubectl get --raw /readyz >/dev/null 2>&1; then
    ver=$(kubectl version -o json | jq -r .serverVersion.gitVersion)
    echo "Kubernetes $ver is already running here; leaving it alone."
    [ -z "$ADMIN_USER" ] || give_kubeconfig "$ADMIN_USER" "$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
    exit 0
  fi
  die "/etc/kubernetes/admin.conf exists but the API does not answer.
       If this cluster should work, check: systemctl status kubelet
       If an earlier install failed part-way, run: kubeadm reset -f    then run this again."
fi
[ ! -f /etc/kubernetes/kubelet.conf ] || die "This server is already a worker in a cluster. Run setup on the main server instead."
[ -f "$EDEN_STATE_DIR/install.env" ] || die "Run install/01-prepare-host.sh first."
load_env "$EDEN_STATE_DIR/install.env" NODE_IFACE NODE_IP POD_CIDR
ip -o -4 addr show dev "$NODE_IFACE" | grep -F " $NODE_IP/" >/dev/null || die "$NODE_IFACE no longer has $NODE_IP. Run install/01-prepare-host.sh again."

step "Installing Kubernetes $K8S_VERSION packages"
os_detect || die "$OS_NAME is not supported."
install_kubernetes_packages "$K8S_VERSION"
systemctl enable kubelet

# On a server with several network cards, kubelet may otherwise register the wrong address
kubelet_env=/etc/sysconfig/kubelet; if [ "$OS_FAMILY" = debian ]; then kubelet_env=/etc/default/kubelet; fi
echo "KUBELET_EXTRA_ARGS=--node-ip=$NODE_IP" > "$kubelet_env"

if [ "$PREPARE" = 1 ]; then
  step "Downloading the images every worker needs"
  # Only to save time: Kubernetes downloads any that are missing
  printf '%s\n' "$(kubeadm config images list --kubernetes-version="v$K8S_VERSION" | grep /pause:)" \
      "quay.io/cilium/cilium:v$CILIUM_VERSION" "quay.io/kubevirt/virt-handler:$KUBEVIRT_VERSION" "quay.io/kubevirt/virt-launcher:$KUBEVIRT_VERSION" \
    | xargs -P 4 -I{} sh -c 'ctr -n k8s.io images pull "$1" >/dev/null && echo "    $1"' _ {} \
    || warn "Some images did not download. Kubernetes will try again."
  echo "$K8S_VERSION,$POD_CIDR,$NODE_IFACE" > "$EDEN_STATE_DIR/prepared"
  echo; echo "Prepared. It can join a cluster now."; exit 0
fi

# Download several images at once. By default a small one waits behind every big one.
patches=$(mktemp -d)
printf 'serializeImagePulls: false\nmaxParallelImagePulls: 5\n' > "$patches/kubeletconfiguration+merge.yaml"

if [ "$JOIN" = 1 ]; then
  step "Joining the cluster at $JOIN_ENDPOINT"
  # A file keeps the token out of the process list
  cat > "$patches/join.yaml" <<Y
apiVersion: kubeadm.k8s.io/v1beta4
kind: JoinConfiguration
nodeRegistration:
  criSocket: unix:///run/containerd/containerd.sock
patches:
  directory: $patches
discovery:
  bootstrapToken:
    apiServerEndpoint: "$JOIN_ENDPOINT"
    token: "$JOIN_TOKEN"
    caCertHashes: ["$JOIN_HASH"]
Y
  rc=0; kubeadm join --config "$patches/join.yaml" || rc=$?
  rm -rf "$patches"
  if [ "$rc" != 0 ]; then
    # Leave nothing half-joined, so the next try starts clean
    kubeadm reset -f --cri-socket=unix:///run/containerd/containerd.sock >/dev/null 2>&1 || true
    die "kubeadm join failed. The reason is above."
  fi
  echo; echo "Joined the cluster."; exit 0
fi

step "Downloading the Kubernetes images"
# kubeadm would download these one at a time. Any that fail here, kubeadm tries again.
kubeadm config images list --kubernetes-version="v$K8S_VERSION" | grep -v /kube-proxy: \
  | xargs -P 8 -I{} sh -c 'ctr -n k8s.io images pull "$1" >/dev/null && echo "    $1"' _ {} \
  || warn "Some images did not download. Trying again while creating the cluster."

step "Creating the cluster (Cilium will replace kube-proxy)"
kubeadm init \
  --patches="$patches" \
  --kubernetes-version="v$K8S_VERSION" \
  --skip-phases=addon/kube-proxy \
  --cri-socket=unix:///run/containerd/containerd.sock \
  --pod-network-cidr="$POD_CIDR" \
  --service-cidr="$SERVICE_CIDR" \
  --apiserver-advertise-address="$NODE_IP" \
  || die "kubeadm init failed. Read the messages above, run 'kubeadm reset -f', then run this again."

give_kubeconfig root /root
[ -z "$ADMIN_USER" ] || give_kubeconfig "$ADMIN_USER" "$(getent passwd "$ADMIN_USER" | cut -d: -f6)"

step "Letting seats run on this node"
kubectl taint nodes --all node-role.kubernetes.io/control-plane- || true

echo; echo "Cluster created. The node stays NotReady until Cilium is installed."
echo "Next: install/03-install-cilium.sh"
