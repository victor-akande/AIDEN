#!/bin/bash
# Add a server to this cluster so it can run seats. Run it on the main server.
# Safe to run again: it carries on where it stopped.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/l2.sh"
source "$EDEN_ROOT/lib/workers.sh"
source "$EDEN_ROOT/lib/cluster.sh"

usage() { cat <<'U'
Usage: cluster/add-worker.sh [USER@]ADDRESS [options]
  --check            Check the server only. Changes nothing in the cluster.
  --interface NAME   Network interface on the worker (default: the one that reaches this server)
  --storage FOLDER   Disk or folder on that server for the Windows image and seats (default: the one with the most room)
  --yes              Ask nothing
Signs in with an SSH key, as root unless you name a user.
U
}
ADDR='' CHECK=0 WIFACE=''
STORE=''
while [ $# -gt 0 ]; do case $1 in
  --check) CHECK=1; shift;;
  --interface) need_value "$@"; WIFACE=$2; shift 2;;
  --storage) need_value "$@"; STORE=$2; shift 2;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  -*) usage >&2; die "Unknown option: $1";;
  *) [ -z "$ADDR" ] || die "Give one server at a time."; ADDR=$1; shift;;
esac; done
[ -n "$ADDR" ] || { usage >&2; die "Which server?"; }
need_root; T=$(worker_target "$ADDR")
use_cluster; need_cmds ctr ip tar
MAIN_IP=$(node_ip)
ip -o -4 addr show | grep -F " $MAIN_IP/" >/dev/null || die "Run this on the main server ($MAIN_IP)."
[ -n "$(ctr -n k8s.io images ls "name==$LAB_IMAGE" | image_digest)" ] || die "This server does not have the seat image yet. Run install/04-install-kubevirt.sh first."

step "Reaching $T"
need_worker "$T"
facts=$(worker_facts "$T" "$MAIN_IP" "$WIFACE")
read -r NODE MID CLOCK WIFACE WIP STATE PREPARED <<<"$facts"
[ "$WIFACE" != lo ] && [ "$WIP" != "$MAIN_IP" ] || die "$ADDR is this server."
[ "$WIP" != - ] || die "Could not find the network interface on $ADDR that reaches $MAIN_IP. Pass --interface."
ok "$NODE, $WIP on $WIFACE"

look() {
  nodes=$(kubectl get nodes -o json)
  known=$(jq -r --arg n "$NODE" '[.items[]|select(.metadata.name==$n)|.status.addresses[]|select(.type=="InternalIP").address][0] // empty' <<<"$nodes")
}
look
# A repaired worker of this cluster reports back by itself, but not in the first seconds after it is switched on
if [ -z "$known" ] && [ "$STATE" = joined ] && on_worker "$T" cat /etc/kubernetes/pki/ca.crt </dev/null 2>/dev/null | cmp -s - "${EDEN_CA:-/etc/kubernetes/pki/ca.crt}"; then
  info "$NODE was in this cluster before. Waiting for it to report back."
  for _ in $(seq 60); do sleep "${EDEN_POLL:-2}"; look; if [ -n "$known" ]; then break; fi; done
  [ -n "$known" ] || die "$NODE did not report back. On $NODE, look at: systemctl status kubelet    then run this again."
fi
if [ -n "$known" ] && [ "$known" != "$WIP" ]; then die "The cluster already has a server called '$NODE' ($known). Give this one another name: hostnamectl set-hostname NAME"; fi
if [ -z "$known" ]; then
  [ "$STATE" = new ] || die "$NODE already belongs to a Kubernetes cluster. Remove it from there first."
  other=$(jq -r --arg i "$WIP" '[.items[]|select(any(.status.addresses[]; .address==$i)).metadata.name][0] // empty' <<<"$nodes")
  [ -z "$other" ] || die "$WIP already belongs to the server '$other' in this cluster."
  twin=$(jq -r --arg m "$MID" '[.items[]|select(.status.nodeInfo.machineID==$m).metadata.name][0] // empty' <<<"$nodes")
  [ -z "$twin" ] || die "$NODE has the same machine ID as '$twin', as cloned servers do. On $NODE run:
       rm -f /etc/machine-id && systemd-machine-id-setup    then reboot it and try again."
  skew=$(( $(date +%s) - CLOCK )); skew=${skew#-}
  [ "$skew" -le 60 ] || die "The clocks differ by $skew seconds. Set the time on both servers first."
  while read -r n lo hi _; do
    if [ -n "$n" ] && [ "$(ip2int "$WIP")" -ge "$lo" ] && [ "$(ip2int "$WIP")" -le "$hi" ]; then die "$WIP is inside the address pool for seats ('$n'). Give this server another address."; fi
  done <<<"$(l2_pools)"
fi
POD_CIDR=$(cluster_pod_cidrs | head -1); SVC_CIDR=$(cluster_service_cidrs); SVC_CIDR=${SVC_CIDR:-$SERVICE_CIDR}
valid_cidr "$POD_CIDR" || die "Could not read the cluster's pod network."
# Every server takes a /24 out of the pod network
max=$(( ${POD_CIDR#*/} >= 24 ? 1 : 1 << (24 - ${POD_CIDR#*/}) ))
[ -n "$known" ] || [ "$(jq '.items|length' <<<"$nodes")" -lt "$max" ] || die "The pod network $POD_CIDR only has room for $max server(s). It is chosen when the cluster is created."
VERSION=$(kubectl version -o json | jq -r '.serverVersion.gitVersion' | sed 's/^v//')

prep=(bash "$WORKER_DIR/install/01-prepare-host.sh" --worker --interface "$WIFACE" --pod-cidr "$POD_CIDR" --nodes "$(cluster_node_ips | paste -sd,)")
[ -z "$STORE" ] || prep+=(--storage "$STORE")
if [ -n "$known" ]; then
  ok "$NODE is already in the cluster"
  [ "$CHECK" = 0 ] || exit 0
  send_scripts "$T" "$VERSION" || die "Could not copy the scripts to $NODE."
  open_firewalls "$POD_CIDR" "$SVC_CIDR" "$T" "$WIP" || die "Could not open the firewall. See: network/open-firewall.sh --check"
else
  need_cmds kubeadm
  send_scripts "$T" "$VERSION" || die "Could not copy the scripts to $NODE."
  if [ "$CHECK" = 1 ]; then on_worker "$T" "${prep[@]}" --check </dev/null; exit; fi
  echo; echo "This prepares $NODE and adds it to the cluster. Its swap is turned off, and its firewall is opened for the cluster."
  confirm "Add $NODE?" || die "Stopped. $NODE was not added."

  rc=0
  if [ "$PREPARED" = "$VERSION,$POD_CIDR,$WIFACE" ]; then info "$NODE is already prepared."
  else on_worker "$T" "${prep[@]}" --yes </dev/null || rc=$?; fi
  [ "$rc" != 3 ] || die "$NODE needs a reboot to finish switching to cgroup v2. Reboot it, then run this again."
  [ "$rc" = 0 ] || die "$NODE is not ready to join. Fix what is listed above, then run this again."

  # Before it joins: until every server lets it in, it cannot reach the cluster
  open_firewalls "$POD_CIDR" "$SVC_CIDR" "$T" "$WIP" || die "Could not open the firewall. See: network/open-firewall.sh --check"

  step "Joining the cluster"
  # The token travels through the encrypted connection, never on a command line
  join=$(kubeadm token create --ttl 1h --description "EDEN: adding $NODE" --print-join-command)
  token=$(sed -nE 's/.*--token ([^ ]+).*/\1/p' <<<"$join"); hash=$(sed -nE 's/.*--discovery-token-ca-cert-hash ([^ ]+).*/\1/p' <<<"$join")
  [ -n "$token" ] && [ -n "$hash" ] || die "Could not create a join token."
  rc=0
  printf 'JOIN_ENDPOINT=%s:6443\nJOIN_TOKEN=%s\nJOIN_HASH=%s\n' "$MAIN_IP" "$token" "$hash" \
    | on_worker "$T" bash "$WORKER_DIR/install/02-install-kubernetes.sh" --join || rc=$?
  kubeadm token delete "${token%%.*}" >/dev/null || warn "Could not delete the join token. It expires within the hour."
  [ "$rc" = 0 ] || die "$NODE did not join. Run this again after fixing the cause above."
fi
# A server that has just joined takes a moment to appear
for _ in $(seq 30); do
  if [ -n "$(kubectl get node "$NODE" --ignore-not-found -o name)" ]; then break; fi
  sleep "${EDEN_POLL:-2}"
done
kubectl annotate node "$NODE" "$SSH_NOTE=$T" "$IFACE_NOTE=$WIFACE" --overwrite >/dev/null

step "Waiting for the network on $NODE"
wait_node "$NODE" 900 || die "$NODE is not ready yet. Look at: kubectl describe node $NODE    then run this again."
ok "$NODE is ready"
l2_add_interface "$WIFACE"

step "Seat image"
give_image "$NODE" "$T"
info "Waiting for KubeVirt on $NODE"
kubectl wait --for=jsonpath='{.metadata.labels.kubevirt\.io/schedulable}'=true "node/$NODE" --timeout=15m >/dev/null \
  || die "KubeVirt has not started on $NODE yet. See: kubectl -n kubevirt get pods -o wide"
echo; echo "${_G}$NODE is ready for seats.${_N} New seats are spread over all servers. Running seats stay where they are."
