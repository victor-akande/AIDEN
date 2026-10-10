#!/bin/bash
# Take a worker out of the cluster and restore its original settings. Run it on the main server.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/workers.sh"

usage() { cat <<'U'
Usage: cluster/remove-worker.sh NAME [options]
  --gone    The server is broken or switched off. Its seats start again on other servers.
            Make sure it really is off first, or a seat could run twice.
You must type the server's name to confirm.
U
}
NODE='' GONE=0
while [ $# -gt 0 ]; do case $1 in
  --gone) GONE=1; shift;;
  -h|--help) usage; exit 0;;
  -*) usage >&2; die "Unknown option: $1";;
  *) [ -z "$NODE" ] || die "Give one server at a time."; NODE=$1; shift;;
esac; done
need_root; use_cluster
list=$(workers)
[ -n "$NODE" ] || { usage >&2; echo "Workers: $(awk '{print $1}' <<<"$list" | tr '\n' ' ')" >&2; die "Which server?"; }
T=$(awk -v n="$NODE" '$1==n{print $2}' <<<"$list")
[ -n "$T" ] || die "'$NODE' is not a worker added by cluster/add-worker.sh. See: kubectl get nodes"
if [ "$GONE" = 0 ]; then need_worker "$T"; fi

seats=$(seats_on "$NODE")
echo "${_B}This removes $NODE from the cluster.${_N}"
if [ -n "$seats" ]; then
  echo "These seats are running on it. ${_R}Anything saved on them is lost.${_N} They start again, fresh, on another server if there is room:"
  while read -r s; do echo "    $s"; done <<<"$seats"
else echo "No seats are running on it."; fi
if [ "$GONE" = 0 ]; then echo "Kubernetes and the seat image are removed from it, and its own settings are restored."; fi
echo; read -r -p "Type the server's name ($NODE) to remove it: " typed || typed=''
[ "$typed" = "$NODE" ] || die "That does not match. Nothing was changed."

if [ "$GONE" = 0 ]; then
  step "Moving work off $NODE"
  kubectl drain "$NODE" --ignore-daemonsets --delete-emptydir-data --force --timeout=5m \
    || die "Some work is still on $NODE. Run this again, or put it back in use with: kubectl uncordon $NODE"
fi
old_ip=$(kubectl get node "$NODE" -o json | jq -r '[.status.addresses[]|select(.type=="InternalIP" and (.address|contains(":")|not)).address][0] // empty') || old_ip=''
kubectl delete node "$NODE"
if [ "$GONE" = 0 ]; then
  step "Cleaning $NODE"
  reset_worker "$T" || die "$NODE left the cluster but was not cleaned. On that server run: bash $WORKER_DIR/teardown.sh"
fi
if [ -n "$old_ip" ]; then
  step "Closing the other servers' firewalls to $old_ip"
  bash "$EDEN_ROOT/network/open-firewall.sh" --forget "$old_ip" || warn "Could not change the firewall here."
  while read -r w t <&4; do
    [ -n "$t" ] || continue
    on_worker "$t" bash "$WORKER_DIR/network/open-firewall.sh" --forget "$old_ip" </dev/null || warn "Could not change the firewall on $w."
  done 4<<<"$(workers)"
fi
echo; echo "$NODE is out of the cluster."
