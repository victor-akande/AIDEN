#!/bin/bash
# Remove Kubernetes and everything setup.sh added, and restore the host settings.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() { cat <<'U'
Usage: ./teardown.sh [options]
  --dry-run    Show what would be removed. Changes nothing.
  --force      Run even if setup.sh did not build this cluster
You must type the server's name to confirm. There is no way to skip that.
U
}
DRY=0 FORCE=0
while [ $# -gt 0 ]; do case $1 in
  --dry-run) DRY=1; shift;;
  --force) FORCE=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_root
OWN=0; if [ -f "$EDEN_STATE_DIR/original.env" ]; then OWN=1; fi
ORIG_SELINUX_RUNTIME='' ORIG_SELINUX_CONFIG='' ORIG_FIREWALLD_ENABLED='' ORIG_FIREWALLD_ACTIVE='' ORIG_CONTAINERD=present ORIG_DOCKER_REPO=present
if [ "$OWN" = 1 ]; then load_env "$EDEN_STATE_DIR/original.env" ORIG_SELINUX_RUNTIME ORIG_SELINUX_CONFIG ORIG_FIREWALLD_ENABLED ORIG_FIREWALLD_ACTIVE ORIG_CONTAINERD ORIG_DOCKER_REPO; fi
KEEP_CONTAINERD=0
if [ "$ORIG_CONTAINERD" = present ] || rpm -q docker-ce >/dev/null 2>&1; then KEEP_CONTAINERD=1; fi

host=$(hostname)
echo "${_R}${_B}This erases the Kubernetes cluster on $host.${_N}"
echo "  - Every lab, VM and Kubernetes setting is deleted. This cannot be undone."
echo "  - Kubernetes packages, network settings and tools added by setup are removed."
if [ "$KEEP_CONTAINERD" = 1 ]; then echo "  - containerd and its images stay, because they were here first or Docker uses them."
else echo "  - containerd and all cached images are removed."; fi
if [ "$OWN" = 1 ]; then echo "  - Swap, SELinux and firewalld go back to how they were."
else echo "  - Swap, SELinux and firewalld are left as they are (nothing was recorded)."; fi
if KUBECONFIG=/etc/kubernetes/admin.conf kubectl get --raw /readyz --request-timeout=5s >/dev/null 2>&1; then
  echo "Running now:"
  KUBECONFIG=/etc/kubernetes/admin.conf kubectl get vmi -A --no-headers 2>/dev/null | awk '{print "    " $1 "/" $2 "  " $4}'
fi
if [ "$OWN" = 0 ] && [ "$FORCE" = 0 ]; then
  echo; die "setup.sh did not build this cluster, so nothing was removed. Use --force only if you are certain."
fi
if [ "$DRY" = 1 ]; then echo; echo "Dry run. Nothing was changed."; exit 0; fi
echo; read -r -p "Type the server's name ($host) to erase it: " typed || typed=''
[ "$typed" = "$host" ] || die "That does not match. Nothing was changed."

step "Resetting Kubernetes"
if command -v kubeadm >/dev/null; then kubeadm reset -f --cri-socket=unix:///run/containerd/containerd.sock || warn "kubeadm reset reported problems; continuing."; fi

step "Removing network settings"
for l in $(ip -o link show | awk -F': ' '{print $2}' | cut -d@ -f1 | grep -E '^(cilium_.+|lxc.+)$' || true); do ip link delete "$l" 2>/dev/null || true; done
rm -rf /sys/fs/bpf/cilium /sys/fs/bpf/tc/globals/cilium_* /run/cilium 2>/dev/null || true
# Drop only Kubernetes and Cilium rules; libvirt, Docker and your own rules stay
for v in iptables ip6tables; do
  if command -v $v-save >/dev/null; then $v-save | grep -vE 'KUBE-|CILIUM_|cilium' | $v-restore || warn "Could not clean $v rules."; fi
done
rm -f /etc/cni/net.d/05-cilium.conflist /opt/cni/bin/cilium-cni

step "Removing packages and files"
if [ -f "$EDEN_STATE_DIR/kubeconfigs" ]; then
  while read -r f; do
    if cmp -s "$f" /etc/kubernetes/admin.conf || ! [ -f /etc/kubernetes/admin.conf ]; then rm -f "$f"; fi
  done < "$EDEN_STATE_DIR/kubeconfigs"
fi
dnf remove -y --disableexcludes=all kubelet kubeadm kubectl || true
rm -f /etc/yum.repos.d/kubernetes.repo
rm -rf /etc/kubernetes /var/lib/etcd /var/lib/kubelet
if [ "$KEEP_CONTAINERD" = 0 ]; then
  systemctl disable --now containerd 2>/dev/null || true
  dnf remove -y --disableexcludes=all containerd.io || true
  rm -rf /etc/containerd /var/lib/containerd
  if [ "$ORIG_DOCKER_REPO" = absent ]; then rm -f /etc/yum.repos.d/docker-ce.repo; fi
elif [ -f "$EDEN_STATE_DIR/containerd-config.orig" ]; then
  cp -a "$EDEN_STATE_DIR/containerd-config.orig" /etc/containerd/config.toml; systemctl restart containerd || warn "containerd did not restart."
fi
if [ -f "$EDEN_STATE_DIR/installed-bins" ]; then
  while read -r b; do case "$b" in /usr/local/bin/*) rm -f "$b"; info "Removed $b";; esac; done < "$EDEN_STATE_DIR/installed-bins"
fi

if [ "$OWN" = 1 ]; then
  step "Restoring host settings"
  rm -f /etc/modules-load.d/k8s.conf /etc/sysctl.d/99-eden-k8s.conf
  if grep -q '^#EDEN# ' /etc/fstab; then sed -i 's/^#EDEN# //' /etc/fstab; swapon -a || warn "Could not turn swap back on."; fi
  if [ -n "$ORIG_SELINUX_CONFIG" ] && [ -f /etc/selinux/config ]; then sed -i "s/^SELINUX=.*/SELINUX=$ORIG_SELINUX_CONFIG/" /etc/selinux/config; fi
  if [ "$ORIG_SELINUX_RUNTIME" = Enforcing ]; then setenforce 1 || true; fi
  if [ "$ORIG_FIREWALLD_ENABLED" = enabled ]; then systemctl enable firewalld || true; fi
  if [ "$ORIG_FIREWALLD_ACTIVE" = active ]; then systemctl start firewalld || true; fi
fi
rm -rf "$EDEN_STATE_DIR"
echo; echo "Done. Reboot this server to clear what is left in memory."
