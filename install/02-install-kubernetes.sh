#!/bin/bash
# Install Kubernetes and create a single-node cluster without kube-proxy.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() { cat <<'U'
Usage: install/02-install-kubernetes.sh [options]
  --admin-user NAME    Also give this existing Linux user kubectl access
  --yes                Ask nothing
U
}
ADMIN_USER=''
while [ $# -gt 0 ]; do case $1 in
  --admin-user) need_value "$@"; ADMIN_USER=$2; shift 2;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_root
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
[ -f "$EDEN_STATE_DIR/install.env" ] || die "Run install/01-prepare-host.sh first."
load_env "$EDEN_STATE_DIR/install.env" NODE_IFACE NODE_IP POD_CIDR
ip -o -4 addr show dev "$NODE_IFACE" | grep -F " $NODE_IP/" >/dev/null || die "$NODE_IFACE no longer has $NODE_IP. Run install/01-prepare-host.sh again."

step "Installing Kubernetes $K8S_VERSION packages"
minor=v${K8S_VERSION%.*}
cat > /etc/yum.repos.d/kubernetes.repo <<R
[kubernetes]
name=Kubernetes
baseurl=https://pkgs.k8s.io/core:/stable:/$minor/rpm/
enabled=1
gpgcheck=1
gpgkey=https://pkgs.k8s.io/core:/stable:/$minor/rpm/repodata/repomd.xml.key
exclude=kubelet kubeadm kubectl cri-tools kubernetes-cni
R
dnf install -y "kubelet-$K8S_VERSION" "kubeadm-$K8S_VERSION" "kubectl-$K8S_VERSION" --disableexcludes=kubernetes
systemctl enable kubelet

step "Creating the cluster (Cilium will replace kube-proxy)"
kubeadm init \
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
