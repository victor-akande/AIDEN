#!/bin/bash
# Choose which LAN addresses Cilium may give to lab seats.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/l2.sh"
source "$EDEN_ROOT/lib/cluster.sh"

usage() { cat <<'U'
Usage: network/configure-l2.sh [options]
  --range START-END     Address range, for example 10.1.1.12-10.1.1.17
  --cidr BLOCK          Whole block, for example 10.1.1.32/27
                        (its first and last addresses are left unused)
  --interface NAME      Interface to announce on (default: the one with the node's IP)
  --dry-run             Check everything and show the manifest. Changes nothing.
  --show                Show the current pool and exit
  --yes                 Ask nothing
With no --range or --cidr, it asks.
U
}
SPEC='' IFACE='' DRY=0 SHOW=0
while [ $# -gt 0 ]; do case $1 in
  --range|--cidr) need_value "$@"; [ -z "$SPEC" ] || die "Give either --range or --cidr, once."; SPEC=$2; shift 2;;
  --interface) need_value "$@"; IFACE=$2; shift 2;;
  --dry-run) DRY=1; shift;;
  --show) SHOW=1; shift;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_cmds ip awk
use_cluster

if [ "$SHOW" = 1 ]; then
  pools=$(l2_pools); [ -n "$pools" ] || { echo "No address pool is configured."; exit 0; }
  while read -r n lo hi label; do echo "$n: $(int2ip "$lo") - $(int2ip "$hi") ($((hi-lo+1)) addresses)$([ "$label" = ours ] || echo ', not used by labs')"; done <<<"$pools"
  echo "In use:"; l2_used_ips | sort -V | sed 's/^/  /'
  exit 0
fi

cni=$(cluster_cni)
[ "$cni" = cilium ] || die "This cluster uses ${cni:-no known network plugin}, and only Cilium can give seats their own LAN address. Labs work with --access nodeport."
l2_enabled || die "L2 announcements are off in Cilium. Run install/03-install-cilium.sh first."
NODE_IP=$(node_ip)
[ -n "$IFACE" ] || IFACE=$(ip -o -4 addr show | awk -v ip="$NODE_IP" '{split($4,a,"/"); if(a[1]==ip){print $2; exit}}')
[ -n "$IFACE" ] || die "Could not find the interface with $NODE_IP. Run this on the server, or pass --interface."
NODE_CIDR=$(ip -o -4 addr show dev "$IFACE" 2>/dev/null | awk '{print $4; exit}')
[ -n "$NODE_CIDR" ] || die "Interface $IFACE has no IPv4 address."

NODE_IPS=$(kubectl get nodes -o json | jq -r '.items[].status.addresses[]|select(.type=="InternalIP" and (.address|contains(":")|not)).address')

check_spec() {
  local net_lo net_hi bad=0 ip gw
  l2_parse "$1" || return 1
  read -r net_lo net_hi <<<"$(cidr_bounds "$NODE_CIDR")"
  if [ "$L2_FIRST" -le "$net_lo" ] || [ "$L2_LAST" -ge "$net_hi" ]; then
    warn "$(int2ip "$L2_FIRST") - $(int2ip "$L2_LAST") must sit inside this server's network, $(int2ip "$net_lo")/${NODE_CIDR#*/}."; return 1
  fi
  gw=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="via") print $(i+1)}')
  for ip in $gw $(ip -o -4 addr show | awk '{sub("/.*","",$4); print $4}') $NODE_IPS; do
    ip2=$(ip2int "$ip")
    if [ "$ip2" -ge "$L2_FIRST" ] && [ "$ip2" -le "$L2_LAST" ]; then warn "The range includes $ip, which is a server in this cluster or the router."; bad=1; fi
  done
  return $bad
}
if [ -n "$SPEC" ]; then check_spec "$SPEC" || die "Choose another range."
else
  echo "Reserve these addresses on your router first, outside the DHCP range."
  echo "Server network: $NODE_CIDR on $IFACE"
  ask SPEC "Addresses to use (START-END or a block such as 10.1.1.32/27)" "" check_spec
fi

step "Checking $(int2ip "$L2_FIRST") - $(int2ip "$L2_LAST") ($((L2_LAST-L2_FIRST+1)) addresses)"
while read -r n lo hi _; do
  [ -n "$n" ] && [ "$n" != "$L2_POOL_NAME" ] || continue
  if ranges_overlap "$L2_FIRST" "$L2_LAST" "$lo" "$hi"; then die "Overlaps the existing pool '$n' ($(int2ip "$lo") - $(int2ip "$hi"))."; fi
done <<<"$(l2_pools)"

# Never pull an address from under a running seat
declare -A held=(); lost=()
old=$(l2_pools | awk -v n="$L2_POOL_NAME" '$1==n')
while read -r ip svc; do
  [ -n "$ip" ] || continue
  held[$ip]=$svc; i=$(ip2int "$ip")
  if [ "$i" -lt "$L2_FIRST" ] || [ "$i" -gt "$L2_LAST" ]; then
    while read -r _ lo hi _; do
      if [ -n "$lo" ] && [ "$i" -ge "$lo" ] && [ "$i" -le "$hi" ]; then lost+=("$ip ($svc)"); fi
    done <<<"$old"
  fi
done <<<"$(l2_used_ips)"
[ ${#lost[@]} -eq 0 ] || die "These addresses are in use but not in the new range: ${lost[*]}"
ok "No conflict with other pools or running seats"

if command -v arping >/dev/null && [ "$(id -u)" -eq 0 ]; then
  taken=$(for ((i=L2_FIRST; i<=L2_LAST; i++)); do ip=$(int2ip "$i"); [ -n "${held[$ip]:-}" ] || echo "$ip"; done | l2_scan_in_use "$IFACE" | sort -V)
  [ -z "$taken" ] || die "Already in use on the network: $(tr '\n' ' ' <<<"$taken")"
  ok "Nothing on the network answers for the free addresses (devices that are off cannot be seen)"
else warn "arping is not available, so addresses already in use on the LAN were not checked."; fi

if kubectl get ciliuml2announcementpolicies.cilium.io -o json | jq -e --arg n "$L2_POLICY_NAME" \
   '[.items[]|select(.metadata.name!=$n and (.spec.serviceSelector==null or .spec.serviceSelector=={}))]|length>0' >/dev/null; then
  warn "Another L2 policy has no service selector, so it announces every LoadBalancer service."
fi

out=$EDEN_ROOT/network/generated; mkdir -p "$out"
manifest=$(mktemp); trap 'rm -f "$manifest"' EXIT
cat > "$manifest" <<Y
# Generated by network/configure-l2.sh. Run it again to change the range.
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: $L2_POOL_NAME
spec:
  allowFirstLastIPs: "No"
  blocks:
$L2_BLOCK
  serviceSelector:
    matchLabels:
      $L2_LABEL_KEY: "$L2_LABEL_VALUE"
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: $L2_POLICY_NAME
spec:
  serviceSelector:
    matchLabels:
      $L2_LABEL_KEY: "$L2_LABEL_VALUE"
  interfaces:
$(l2_interfaces "$IFACE" | while read -r i; do echo "  - $(l2_iface_regex "$i")"; done)
  loadBalancerIPs: true
  externalIPs: false
Y
kubectl apply --dry-run=server -f "$manifest" >/dev/null || die "Kubernetes rejected the manifest."
if [ "$DRY" = 1 ]; then echo; cat "$manifest"; echo; echo "Dry run. Nothing was changed."; exit 0; fi
confirm "Apply this pool?" || die "Stopped. Nothing was changed."
kubectl apply -f "$manifest"
install -m 0644 "$manifest" "$out/l2.yaml"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  state=$(kubectl get ciliumloadbalancerippools.cilium.io "$L2_POOL_NAME" -o json | jq -r '.status.conditions[]?|select(.type=="cilium.io/PoolConflict").status')
  [ "$state" = False ] && break; sleep 1
done
[ "$state" != True ] || die "Cilium reports that the pool conflicts with another one."
echo; echo "Ready. Create a lab with: lab/create.sh --access l2"
