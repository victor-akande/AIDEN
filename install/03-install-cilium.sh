#!/bin/bash
# Install Cilium with kube-proxy replacement, L2 announcements and Hubble,
# or switch on whichever of these an existing Cilium is missing.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/cluster.sh"

usage() { cat <<'U'
Usage: install/03-install-cilium.sh [options]
  --check    Report what is on or missing. Changes nothing.
  --yes      Ask nothing
U
}
CHECK=0
while [ $# -gt 0 ]; do case $1 in
  --check) CHECK=1; shift;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
use_cluster
[ "$CHECK" = 1 ] || need_root

install_clis() {
  local rel=https://github.com/cilium
  if ! command -v cilium >/dev/null; then
    info "Installing the cilium CLI $CILIUM_CLI_VERSION"
    install_release_bin cilium "$rel/cilium-cli/releases/download/$CILIUM_CLI_VERSION/cilium-linux-amd64"
  fi
  if ! command -v hubble >/dev/null; then
    info "Installing the hubble CLI $HUBBLE_CLI_VERSION"
    install_release_bin hubble "$rel/hubble/releases/download/$HUBBLE_CLI_VERSION/hubble-linux-amd64"
  fi
}
cfg() { kubectl -n kube-system get cm cilium-config -o json | jq -r --arg k "$1" '.data[$k] // "false"'; }
exists() { kubectl -n kube-system get "$1" >/dev/null 2>&1; }

if exists ds/cilium; then
  image=$(kubectl -n kube-system get ds cilium -o json | jq -r '.spec.template.spec.containers[]|select(.name=="cilium-agent").image')
  running=$(sed -E 's/@.*//; s/.*:v?//' <<<"$image")
  step "Cilium $running is already installed"
  [ "$(version_cmp "$running" "$CILIUM_VERSION")" = 0 ] || warn "versions.env pins $CILIUM_VERSION. This script never changes the version of a running Cilium."

  sets=() restart=0
  if [ "$(cfg kube-proxy-replacement)" = true ]; then ok "Replaces kube-proxy"
  else warn "Does not replace kube-proxy. L2 announcements need it. Changing this interrupts services, so this script leaves it to you."; fi
  if [ "$(cfg enable-l2-announcements)" = true ]; then ok "L2 announcements"
  else info "MISSING  L2 announcements"; sets+=(--set l2announcements.enabled=true); restart=1; fi
  if exists deploy/hubble-relay; then ok "Hubble relay (for the hubble CLI)"
  else info "MISSING  Hubble relay (for the hubble CLI)"; sets+=(--set hubble.enabled=true --set hubble.relay.enabled=true); fi
  if exists deploy/hubble-ui; then ok "Hubble UI"
  else info "MISSING  Hubble UI"; sets+=(--set hubble.enabled=true --set hubble.relay.enabled=true --set hubble.ui.enabled=true); fi
  for c in cilium hubble; do if command -v $c >/dev/null; then ok "$c command"; else info "MISSING  $c command"; fi; done
  if [ "$CHECK" = 1 ]; then echo; echo "Nothing was changed."; exit 0; fi

  install_clis
  if [ ${#sets[@]} -gt 0 ]; then
    confirm "Switch on the missing features? Networking may pause briefly" || die "Stopped. Cilium was not changed."
    cilium upgrade --version "$running" --reuse-values "${sets[@]}"
    if [ "$restart" = 1 ]; then
      kubectl -n kube-system rollout restart ds/cilium deploy/cilium-operator
      kubectl -n kube-system rollout status ds/cilium --timeout=5m
    fi
    cilium status --wait --wait-duration 10m
  fi
else
  cni=$(cluster_cni)
  if [ -n "$cni" ]; then
    step "This cluster already has a network plugin ($cni)"
    info "It stays as it is, and seats work with it: students connect to the server's address, with one port per seat."
    warn "LAN addresses for seats (l2) are not available. Only Cilium offers them, and changing the plugin of a running cluster is not safe."
    exit 0
  fi
  if [ "$CHECK" = 1 ]; then echo "Cilium is not installed."; exit 0; fi
  while read -r other; do
    [ -n "$other" ] || continue
    [ -f "$EDEN_STATE_DIR/original.env" ] || die "Another network plugin is configured ($other). Remove it before installing Cilium."
    # setup.sh made this cluster and no plugin runs in it, so the file is from a cluster this server was in before
    mv "$other" "$other.eden-old"; info "Set aside a setting from an earlier cluster: $other.eden-old"
  done <<<"$(find /etc/cni/net.d -maxdepth 1 -name '*.conf*' ! -name '*cilium*' ! -name '*.eden-old' 2>/dev/null || true)"
  ! exists ds/kube-proxy || die "kube-proxy is running. This script expects a cluster made by install/02-install-kubernetes.sh."
  install_clis
  step "Installing Cilium $CILIUM_VERSION"
  # Seats lose their LAN address when its lease is not renewed in time. The defaults (15s and 5s) are shorter
  # than the pause a busy disk can cause. The price: after a server dies, others take over its addresses later.
  cilium install --version "$CILIUM_VERSION" \
    --set l2announcements.leaseDuration=60s \
    --set l2announcements.leaseRenewDeadline=50s \
    --set l2announcements.leaseRetryPeriod=2s \
    --set kubeProxyReplacement=true \
    --set k8sServiceHost="$(node_ip)" \
    --set k8sServicePort=6443 \
    --set ipam.mode=kubernetes \
    --set operator.replicas=1 \
    --set socketLB.hostNamespaceOnly=true \
    --set l2announcements.enabled=true \
    --set k8sClientRateLimit.qps=50 \
    --set k8sClientRateLimit.burst=100 \
    --set hubble.enabled=true \
    --set hubble.relay.enabled=true \
    --set hubble.ui.enabled=true
  cilium status --wait --wait-duration 10m
fi
kubectl wait --for=condition=Ready node --all --timeout=5m

echo; echo "Cilium is ready."
echo "  Hubble UI:   see 'Watching traffic with Hubble' in README.md"
echo "  Next: install/04-install-kubevirt.sh"
