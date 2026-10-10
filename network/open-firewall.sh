#!/bin/bash
# Let the cluster and Remote Desktop through this server's firewall (firewalld or ufw), leaving it on.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/os.sh"
source "$EDEN_ROOT/lib/cluster.sh"
source "$EDEN_ROOT/lib/firewall.sh"

usage() { cat <<'U'
Usage: network/open-firewall.sh [options]
  --check              Show the commands that are still needed. Changes nothing.
  --remove             Take out the rules these scripts added
  --forget ADDRESS     Stop trusting a server that left the cluster
  --nodes LIST         Addresses of the servers, separated by commas  (default: read from the cluster)
  --pods LIST          Pod networks                                   (default: read from the cluster)
  --services LIST      Service networks                               (default: read from the cluster)
  --yes                Ask nothing
It allows all traffic between the servers, pods and services, and Remote Desktop (3389) to the seats.
U
}
CHECK=0 REMOVE=0 FORGET='' NODES='' PODS='' SERVICES=''
while [ $# -gt 0 ]; do case $1 in
  --check) CHECK=1; shift;;
  --remove) REMOVE=1; shift;;
  --forget) need_value "$@"; valid_ip "$2" || die "'$2' is not an address."; FORGET=$2; shift 2;;
  --nodes) need_value "$@"; NODES=${2//,/ }; shift 2;;
  --pods) need_value "$@"; PODS=${2//,/ }; shift 2;;
  --services) need_value "$@"; SERVICES=${2//,/ }; shift 2;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_root; os_detect || die "$OS_NAME is not supported."
if [ "$REMOVE" = 1 ]; then fw_remove; echo "EDEN's firewall rules are gone."; exit 0; fi
if [ -n "$FORGET" ]; then fw_forget "$FORGET"; ok "The firewall no longer trusts $FORGET"; exit 0; fi
fw=$(active_firewall)
[ -n "$fw" ] || { echo "No firewall is on (firewalld or ufw), so there is nothing to open."; exit 0; }
if [ -z "$NODES" ] || [ -z "$PODS" ] || [ -z "$SERVICES" ]; then
  use_cluster
  [ -n "$NODES" ] || NODES=$(cluster_node_ips)
  [ -n "$PODS" ] || PODS=$(cluster_pod_cidrs)
  [ -n "$SERVICES" ] || SERVICES=$(cluster_service_cidrs)
fi
for r in $NODES; do valid_ip "$r" || die "'$r' is not an address."; done
for r in $PODS $SERVICES; do valid_cidr "$r" || die "'$r' is not a network such as 172.16.0.0/16."; done
[ -n "$NODES" ] && [ -n "$PODS" ] || die "Could not read the cluster's networks. Pass --nodes, --pods and --services."
info "Servers:   $(echo $NODES)"
info "Pods:      $(echo $PODS)"
info "Services:  $(echo ${SERVICES:-none})"
todo=$(fw_commands "$NODES" "$PODS" "$SERVICES")
[ -n "$todo" ] || { ok "$fw already lets the cluster and Remote Desktop through"; exit 0; }
if [ "$CHECK" = 1 ]; then
  warn "$fw blocks part of the cluster. Still needed:"
  sed 's/^/    /' <<<"$todo"
  echo; echo "Nothing was changed. To run these: network/open-firewall.sh"; exit 1
fi
echo "These commands open $fw for the cluster:"; sed 's/^/    /' <<<"$todo"
confirm "Run them?" || die "Stopped. The firewall was not changed."
fw_apply "$todo" || die "The firewall is only partly open. Fix the cause above and run this again."
[ -z "$(fw_commands "$NODES" "$PODS" "$SERVICES")" ] || die "Some rules did not stay. Run: network/open-firewall.sh --check"
ok "$fw lets the cluster and Remote Desktop through"
