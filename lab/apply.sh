#!/bin/bash
# Deploy a lab. Running seats are left alone unless you ask otherwise.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/l2.sh"
source "$EDEN_ROOT/lib/lab.sh"
source "$EDEN_ROOT/lib/cluster.sh"
source "$EDEN_ROOT/lib/image.sh"
source "$EDEN_ROOT/lib/os.sh"
source "$EDEN_ROOT/lib/firewall.sh"

usage() { cat <<'U'
Usage: lab/apply.sh NAME [options]
  --dry-run        Check everything and show the plan. Changes nothing.
  --recreate       Rebuild running seats whose settings or image changed (erases work on them)
  --prune          Delete seats that are no longer in the lab (erases work on them)
  --no-wait        Do not wait for Windows to answer RDP
  --timeout SEC    How long to wait for RDP (default 600)
  --yes            Ask nothing
U
}
NAME='' DRY=0 RECREATE=0 PRUNE=0 WAIT=1 TIMEOUT=600
while [ $# -gt 0 ]; do case $1 in
  --dry-run) DRY=1; shift;;
  --recreate) RECREATE=1; shift;;
  --prune) PRUNE=1; shift;;
  --no-wait) WAIT=0; shift;;
  --timeout) need_value "$@"; TIMEOUT=$2; shift 2;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  -*) usage >&2; die "Unknown option: $1";;
  *) [ -z "$NAME" ] || die "Give one lab name."; NAME=$1; shift;;
esac; done
[ -n "$NAME" ] || { usage >&2; die "Which lab?"; }
[[ "$TIMEOUT" =~ ^[0-9]+$ ]] || die "--timeout must be a number of seconds."
need_cmds python3 ip
use_cluster; nodeport_range
lab_load "$NAME"; lab_validate; lab_lock
M=$LAB_DIR/manifests

# ---- The manifests must match lab.env -------------------------------------
stale() { die "The manifests do not match lab.env ($1). Run: lab/create.sh $LAB_NAME --regenerate"; }
[ -f "$LAB_DIR/endpoints" ] || stale "no endpoints"
declare -A endpoint=(); seats=()
while read -r s m e; do
  [ -n "$s" ] || continue
  [ "$m" = "$ACCESS" ] || stale "access mode"
  endpoint[$s]=$e; seats+=("$s")
done < "$LAB_DIR/endpoints"
[ ${#seats[@]} -eq "$SEATS" ] || stale "seat count"
for s in "${seats[@]}"; do
  cmp -s "$M/$s-vm.yaml" <(render_vm "$s") || stale "$s VM"
  cmp -s "$M/$s-service.yaml" <(render_service "$s" "${endpoint[$s]}") || stale "$s service"
done

# ---- Compare with what is running -----------------------------------------
need_kubevirt "${EDEN_KUBEVIRT_WAIT:-0}"
NS_NEW=0; ns_exists || NS_NEW=1
declare -A hash=() strategy=() svc_mode=() svc_end=(); live=()
if [ "$NS_NEW" = 0 ]; then
  while IFS='|' read -r s h r d; do
    [ -n "$s" ] || continue
    [ -z "$d" ] || die "$s is still being deleted. Try again shortly."
    live+=("$s"); hash[$s]=$h; strategy[$s]=$r
  done <<<"$(kubectl -n "$NS" get vm -o json | jq -r '.items[]|select(.metadata.labels["eden/seat"])|[.metadata.name,(.metadata.annotations["eden/spec-hash"]//"none"),(.spec.runStrategy//""),(.metadata.deletionTimestamp//"")]|join("|")')"
  while read -r s m e; do if [ -n "$s" ]; then svc_mode[$s]=$m; svc_end[$s]=$e; fi; done <<<"$(live_endpoints)"
fi
older=''; if [ "$NS_NEW" = 0 ]; then older=" $(old_seats "$NS" | awk '{print $2}' | tr '\n' ' ')"; fi
create=() changed=() outdated=() same=() stopped=() extra=() services=()
for s in "${seats[@]}"; do
  if [ -z "${hash[$s]:-}" ]; then create+=("$s")
  elif [ "${hash[$s]}" != "$(sed -n 's/^    eden\/spec-hash: "\(.*\)"$/\1/p' "$M/$s-vm.yaml")" ]; then changed+=("$s")
  elif [ "${strategy[$s]}" = Halted ]; then stopped+=("$s")
  elif [[ "$older" == *" $s "* ]]; then outdated+=("$s")
  else same+=("$s"); fi
  if [ "${svc_mode[$s]:-}" != "$ACCESS" ] || [ "${svc_end[$s]:-}" != "${endpoint[$s]}" ]; then services+=("$s"); fi
done
for s in "${live[@]}" "${!svc_mode[@]}"; do
  if [ -z "${endpoint[$s]:-}" ] && [[ " ${extra[*]} " != *" $s "* ]]; then extra+=("$s"); fi
done
rebuild=(); if [ "$RECREATE" = 1 ]; then rebuild=("${changed[@]}" "${outdated[@]}"); fi

step "Plan for lab '$LAB_NAME' (namespace $NS)"
line() { local what=$1; shift; [ $# -eq 0 ] || echo "    $what ($#): $*"; }
line "Create" "${create[@]}"
line "Already running, left alone" "${same[@]}"
line "Stopped by someone, left alone" "${stopped[@]}"
if [ "$RECREATE" = 1 ]; then line "REBUILD, erasing work" "${rebuild[@]}"
else
  line "Settings changed, NOT applied (use --recreate)" "${changed[@]}"
  line "Running an older copy of the image, left alone (use --recreate)" "${outdated[@]}"
fi
if [ "$PRUNE" = 1 ]; then line "DELETE, erasing work" "${extra[@]}"
else line "No longer in the lab, NOT deleted (use --prune)" "${extra[@]}"; fi
line "New or changed address" "${services[@]}"

# ---- Check there is room and nothing clashes ------------------------------
if [ ${#create[@]} -gt 0 ]; then
  { read -r fits; read -r why; } <<<"$(seat_capacity $(( $(mem_mib "$MEMORY") + SEAT_OVERHEAD_MIB )))"
  [ "$fits" -ge ${#create[@]} ] || die "${#create[@]} new seats needed, but only $fits fit ($why). Nothing was changed."
  ok "Room for ${#create[@]} new seats (up to $fits fit)"
fi
if [ ${#services[@]} -gt 0 ]; then
  if [ "$ACCESS" = l2 ]; then
    l2_enabled || die "L2 announcements are off in Cilium. Run install/03-install-cilium.sh"
    used=$(l2_used_ips); pools=$(l2_pools | awk '$4=="ours"')
  else used=$(used_nodeports); fi
  declare -A owner=(); while read -r e o; do if [ -n "$e" ]; then owner[$e]=$o; fi; done <<<"$used"
  probe=()
  for s in "${services[@]}"; do
    e=${endpoint[$s]}; o=${owner[$e]:-}
    if [ -n "$o" ] && [ "${o%%/*}" != "$NS" ]; then die "$e ($s) is already used by $o. Run lab/create.sh $LAB_NAME --regenerate to pick another."; fi
    if [ "$ACCESS" = l2 ]; then
      awk -v i="$(ip2int "$e")" '$2<=i && i<=$3{f=1} END{exit !f}' <<<"$pools" || die "$e ($s) is not in the address pool. Run lab/create.sh $LAB_NAME --regenerate"
      [ -n "$o" ] || probe+=("$e")
    fi
  done
  if [ ${#probe[@]} -gt 0 ] && command -v arping >/dev/null && [ "$(id -u)" -eq 0 ]; then
    nip=$(node_ip); iface=$(ip -o -4 addr show | awk -v ip="$nip" '{split($4,a,"/"); if(a[1]==ip){print $2; exit}}')
    if [ -n "$iface" ]; then
      busy=$(printf '%s\n' "${probe[@]}" | l2_scan_in_use "$iface" | sort -V | tr '\n' ' ')
      [ -z "$busy" ] || die "Another device on the network already uses: $busy"
    fi
  fi
  ok "Addresses are free"
fi
todo=("${create[@]}" "${rebuild[@]}")
if [ ${#todo[@]} -gt 0 ]; then
  notes=$(kubectl get nodes -o json | jq -r --arg k "$IMAGE_NOTE" '.items[].metadata.annotations[$k] // empty')
  if [ -n "$notes" ] && ! grep -qF "$IMAGE=" <<<"$notes"; then
    warn "$IMAGE is not on any server yet, so the first seats wait for a large download. Better first: install/image.sh --use $(image_tag "$IMAGE")"
  fi
fi
# Seats answer from this server even when its firewall keeps everyone else out
fw=$(active_firewall)
if [ -n "$fw" ] && [ "$(id -u)" -eq 0 ] && [ -n "$(fw_commands "$(cluster_node_ips)" "$(cluster_pod_cidrs)" "$(cluster_service_cidrs)")" ]; then
  warn "The firewall ($fw) on this server blocks seats or parts of the cluster. Open it with: network/open-firewall.sh"
elif [ -n "$fw" ] && [ "$(id -u)" -ne 0 ]; then info "A firewall is on. If students cannot connect: sudo network/open-firewall.sh --check"; fi
validate() { # namespace must exist for a server-side check
  local f args=()
  for s in "${todo[@]}"; do args+=(-f "$M/$s-vm.yaml"); done
  for s in "${services[@]}"; do if [ "${svc_mode[$s]:-$ACCESS}" = "$ACCESS" ]; then args+=(-f "$M/$s-service.yaml"); fi; done
  [ ${#args[@]} -eq 0 ] || kubectl apply --dry-run=server "${args[@]}" >/dev/null || die "Kubernetes rejected the manifests. No seat was changed."
}
if [ "$DRY" = 1 ]; then
  if [ "$NS_NEW" = 0 ]; then validate; ok "Kubernetes accepts the manifests"
  else info "Kubernetes will check the manifests once the namespace exists."; fi
  echo; echo "Dry run. Nothing was changed."; exit 0
fi

# ---- Do it ----------------------------------------------------------------
if [ ${#rebuild[@]} -gt 0 ]; then confirm "Rebuild ${#rebuild[@]} seats? Anything saved on them is lost" || die "Stopped. Nothing was changed."; fi
if [ "$PRUNE" = 1 ] && [ ${#extra[@]} -gt 0 ]; then confirm "Delete ${#extra[@]} seats? Anything saved on them is lost" || die "Stopped. Nothing was changed."; fi

if [ "$NS_NEW" = 1 ]; then
  kubectl create -f "$M/namespace.yaml" >/dev/null
  for _ in $(seq 20); do kubectl -n "$NS" get sa default >/dev/null 2>&1 && break; sleep 0.5; done
fi
validate
if [ "$PRUNE" = 1 ]; then for s in "${extra[@]}"; do kubectl -n "$NS" delete "vm/$s" "svc/$s-rdp" --ignore-not-found --timeout=3m; done; fi
if [ ${#rebuild[@]} -gt 0 ]; then kubectl -n "$NS" delete vm "${rebuild[@]}" --timeout=5m; fi
args=()
for s in "${services[@]}"; do
  # Changing the service type or swapping addresses in place can clash, so replace it
  if [ -n "${svc_mode[$s]:-}" ]; then kubectl -n "$NS" delete svc "$s-rdp" --timeout=1m; fi
  args+=(-f "$M/$s-service.yaml")
done
for s in "${todo[@]}"; do args+=(-f "$M/$s-vm.yaml"); done
[ ${#args[@]} -eq 0 ] || { step "Deploying"; kubectl apply "${args[@]}"; }

# ---- Report ---------------------------------------------------------------
nip=$(node_ip); targets=()
echo "seat,address,port" > "$LAB_DIR/connections.csv"
for s in "${seats[@]}"; do
  if [ "$ACCESS" = l2 ]; then h=${endpoint[$s]} p=3389; else h=$nip p=${endpoint[$s]}; fi
  echo "$s,$h,$p" >> "$LAB_DIR/connections.csv"
  if [[ " ${stopped[*]} " != *" $s "* ]]; then targets+=("$s=$h:$p"); fi
done
if [ "$ACCESS" = l2 ] && [ ${#services[@]} -gt 0 ]; then
  for _ in $(seq 30); do
    pending=$(kubectl -n "$NS" get svc -o json | jq -r '[.items[]|select(.spec.type=="LoadBalancer" and ((.status.loadBalancer.ingress//[])|length==0)).metadata.name]|join(" ")')
    [ -n "$pending" ] || break; sleep 1
  done
  [ -z "$pending" ] || die "Cilium did not assign an address to: $pending. Check: network/configure-l2.sh --show"
fi
rc=0
if [ "$WAIT" = 1 ] && [ ${#targets[@]} -gt 0 ]; then
  step "Waiting for Windows to answer RDP (up to ${TIMEOUT}s)"
  python3 "$EDEN_ROOT/lib/rdp_wait.py" "$TIMEOUT" "${targets[@]}" || rc=1
fi
step "Connections (also in labs/$LAB_NAME/connections.csv)"
tail -n +2 "$LAB_DIR/connections.csv" | while IFS=, read -r s h p; do
  if [ "$p" = 3389 ]; then echo "    $s  $h"; else echo "    $s  $h:$p"; fi
done
if [ $rc -ne 0 ]; then warn "Some seats are not answering yet. Check: lab/status.sh $LAB_NAME"; fi
exit $rc
