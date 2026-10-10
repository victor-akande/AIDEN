#!/bin/bash
# Describe a lab, then write its settings and Kubernetes manifests to labs/NAME.
# Nothing is deployed until you run lab/apply.sh.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/l2.sh"
source "$EDEN_ROOT/lib/lab.sh"
source "$EDEN_ROOT/lib/cluster.sh"
source "$EDEN_ROOT/lib/image.sh"

usage() { cat <<'U'
Usage: lab/create.sh [NAME] [options]
  --seats N              Number of VMs
  --memory SIZE          Memory per VM, such as 8Gi
  --cores N              CPU cores per VM
  --access MODE          nodeport (server address, one port per seat)
                         l2       (one LAN address per seat, port 3389)
  --nodeport-start PORT  First port to try (default 30001)
  --ip-start IP          First address to try (default: first free in the pool)
  --image TAG            Version of the Windows image, such as v2 (see install/image.sh)
  --dry-run              Check the settings and show the result. Writes nothing.
  --regenerate           Rebuild the manifests from an edited lab.env, ask nothing
  --yes                  Accept defaults, ask nothing
Run it again on an existing lab to change it. Seats keep their addresses,
unless the lab is not running and you give another first port or address.
U
}
NAME='' REGEN=0 DRY=0
declare -A opt=()
while [ $# -gt 0 ]; do case $1 in
  --seats) need_value "$@"; opt[SEATS]=$2; shift 2;;
  --memory) need_value "$@"; opt[MEMORY]=$2; shift 2;;
  --cores) need_value "$@"; opt[CORES]=$2; shift 2;;
  --access) need_value "$@"; opt[ACCESS]=$2; shift 2;;
  --nodeport-start) need_value "$@"; opt[NODEPORT_START]=$2; shift 2;;
  --ip-start) need_value "$@"; opt[IP_START]=$2; shift 2;;
  --image) need_value "$@"; opt[IMAGE]=$(image_ref "$2"); shift 2;;
  --dry-run) DRY=1; shift;;
  --regenerate) REGEN=1; shift;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  -*) usage >&2; die "Unknown option: $1";;
  *) [ -z "$NAME" ] || die "Give one lab name."; NAME=$1; shift;;
esac; done
use_cluster; nodeport_range

if [ -z "$NAME" ]; then
  [ "$REGEN" = 0 ] || die "--regenerate needs a lab name."
  ask NAME "Lab name" "ensp-lab" valid_lab_name
fi
valid_lab_name "$NAME" || die "Choose another lab name."
existing=0
if [ -f "$LABS_DIR/$NAME/lab.env" ]; then
  existing=1; lab_load "$NAME"
  [ "$LAB_NAME" = "$NAME" ] || die "$LAB_DIR/lab.env says LAB_NAME=$LAB_NAME. It must match the folder name."
  [ "$REGEN" = 1 ] || echo "Lab '$NAME' exists. Its current settings are the defaults below."
else
  [ "$REGEN" = 0 ] || die "No lab called '$NAME' to regenerate."
  LAB_DIR=$LABS_DIR/$NAME LAB_NAME=$NAME SEATS=1 MEMORY=8Gi CORES=2 NODEPORT_START=$((NODEPORT_MIN + 1)) IP_START=''
  CPU_MODEL=host-passthrough IMAGE=$LAB_IMAGE IMAGE_PATH=$LAB_IMAGE_PATH
  ACCESS=nodeport; if l2_pools | grep ' ours$' >/dev/null; then ACCESS=l2; fi
fi

old_start=$NODEPORT_START old_ip=$IP_START

# An option answers its question; everything else is asked
q() { # VAR question validator
  if [ -n "${opt[$1]:-}" ]; then "$3" "${opt[$1]}" || die "Invalid value for $1."; printf -v "$1" '%s' "${opt[$1]}"
  elif [ "$REGEN" = 0 ]; then ask "$1" "$2" "${!1}" "$3"; fi
}
q SEATS "Number of seats (VMs)" valid_seats
q MEMORY "Memory per seat" valid_memory
q CORES "CPU cores per seat" valid_cores
if [ -z "${opt[ACCESS]:-}" ] && [ "$REGEN" = 0 ] && [ "$EDEN_YES" = 0 ]; then
  echo "Access:  nodeport = the server's address with one port per seat"
  echo "         l2       = every seat gets its own LAN address"
fi
q ACCESS "Access" valid_access
if [ "$ACCESS" = l2 ] && ! l2_enabled; then
  cni=$(cluster_cni)
  if [ "$cni" != cilium ]; then die "This cluster uses ${cni:-no known network plugin}, and only Cilium can give seats their own LAN address. Use --access nodeport."; fi
  die "L2 announcements are off in Cilium. Run install/03-install-cilium.sh first, or use --access nodeport."
fi
if [ -n "${opt[IMAGE]:-}" ]; then IMAGE=${opt[IMAGE]}; fi
if [ "$ACCESS" = nodeport ]; then q NODEPORT_START "First port" valid_nodeport
elif [ -n "${opt[IP_START]:-}" ]; then q IP_START "" valid_ip_or_empty; fi
lab_validate
if [ "$(mem_mib "$MEMORY")" -lt 4096 ]; then warn "eNSP needs at least 4Gi. Smaller seats are only good for testing."; fi
mkdir -p "$LAB_DIR"; lab_lock
# A lab that was refused leaves nothing behind
cleanup() { rm -rf "$LAB_DIR/.new"; if [ ! -f "$LAB_DIR/lab.env" ]; then rm -rf "$LAB_DIR"; fi; }
trap cleanup EXIT
running=0; if ns_exists; then running=1; fi

# ---- Give every seat an address -------------------------------------------
# Seats keep what they have. Other labs' addresses count as taken even if not deployed.
declare -A endpoint=() taken=()
remember() { # seat mode value
  if [ "$2" = "$ACCESS" ] && [ "$3" != - ] && [ -z "${endpoint[$1]:-}" ]; then endpoint[$1]=$3; fi
}
while read -r s m e; do [ -z "$s" ] || remember "$s" "$m" "$e"; done <<<"$(live_endpoints)"
# A new first port or address moves the seats, but never under a running lab
moved=0
if [ -f "$LAB_DIR/endpoints" ]; then
  if [ "$ACCESS" = nodeport ]; then
    if [ "$NODEPORT_START" != "$old_start" ]; then moved=1; fi
    first=$NODEPORT_START
  else
    if [ -n "$IP_START" ] && [ "$IP_START" != "$old_ip" ]; then moved=1; fi
    first=${IP_START:-0.0.0.0}
  fi
  # Also after editing lab.env by hand
  while read -r s m e; do
    if [ -z "$s" ] || [ "$m" != "$ACCESS" ]; then continue; fi
    if [ "$m" = nodeport ] && [ "$e" -lt "$first" ]; then moved=1; fi
    if [ "$m" = l2 ] && [ "$(ip2int "$e")" -lt "$(ip2int "$first")" ]; then moved=1; fi
  done < "$LAB_DIR/endpoints"
fi
if [ "$moved" = 1 ] && [ "$running" = 1 ]; then
  moved=0
  warn "This lab is running, so its seats keep their addresses. Only added seats start from $first."
  info "To move them all, which erases the work on them: lab/delete.sh $LAB_NAME, then run this again."
fi
if [ -f "$LAB_DIR/endpoints" ] && [ "$moved" = 0 ]; then while read -r s m e; do [ -z "$s" ] || remember "$s" "$m" "$e"; done < "$LAB_DIR/endpoints"; fi
if [ "$ACCESS" = l2 ]; then used=$(l2_used_ips); else used=$(used_nodeports); fi
while read -r e owner; do [ -z "$e" ] || [ "${owner%%/*}" = "$NS" ] || taken[$e]=$owner; done <<<"$used"
for f in "$LABS_DIR"/*/endpoints; do
  [ -f "$f" ] && [ "$f" != "$LAB_DIR/endpoints" ] || continue
  while read -r _ m e; do if [ "$m" = "$ACCESS" ]; then taken[$e]="lab $(basename "$(dirname "$f")")"; fi; done < "$f"
done

pools=''
if [ "$ACCESS" = l2 ]; then
  pools=$(l2_pools | awk '$4=="ours"' | sort -n -k2)
  [ -n "$pools" ] || die "No LAN address pool yet. Run network/configure-l2.sh first, or use --access nodeport."
fi
in_pool() { local i lo hi; i=$(ip2int "$1"); while read -r _ lo hi _; do if [ "$i" -ge "$lo" ] && [ "$i" -le "$hi" ]; then return 0; fi; done <<<"$pools"; return 1; }

for s in "${!endpoint[@]}"; do
  e=${endpoint[$s]}
  if [ -n "${taken[$e]:-}" ]; then warn "$s loses $e: it now belongs to ${taken[$e]}."; unset "endpoint[$s]"
  elif [ "$ACCESS" = l2 ] && ! in_pool "$e"; then warn "$s loses $e: it is no longer in the pool."; unset "endpoint[$s]"; fi
done
# Reserve kept addresses, but only for seats that still exist
for ((n=1; n<=SEATS; n++)); do s=$(seat_name "$n"); if [ -n "${endpoint[$s]:-}" ]; then taken[${endpoint[$s]}]=$s; fi; done

missing=0; for ((n=1; n<=SEATS; n++)); do if [ -z "${endpoint[$(seat_name "$n")]:-}" ]; then missing=$((missing+1)); fi; done
free=()
if [ "$missing" -gt 0 ]; then
  if [ "$ACCESS" = l2 ]; then
    from=0; if [ -n "$IP_START" ]; then in_pool "$IP_START" || die "$IP_START is not in the address pool."; from=$(ip2int "$IP_START"); fi
    while read -r _ lo hi _; do
      for ((i = lo > from ? lo : from; i<=hi && ${#free[@]}<missing; i++)); do e=$(int2ip "$i"); if [ -z "${taken[$e]:-}" ]; then free+=("$e"); fi; done
    done <<<"$pools"
    what="free addresses in the pool"
  else
    for ((e=NODEPORT_START; e<=NODEPORT_MAX && ${#free[@]}<missing; e++)); do if [ -z "${taken[$e]:-}" ]; then free+=("$e"); fi; done
    what="free ports from $NODEPORT_START up"
  fi
  [ ${#free[@]} -ge "$missing" ] || die "This lab needs $missing more, but there are only ${#free[@]} $what. Nothing was written."
fi

# ---- Write everything, then swap it in ------------------------------------
new=$LAB_DIR/.new; rm -rf "$new"; mkdir -p "$new/manifests"
cat > "$new/lab.env" <<Y
# Settings for this lab. After editing, run:
#   lab/create.sh $LAB_NAME --regenerate
#   lab/apply.sh $LAB_NAME
LAB_NAME=$LAB_NAME
SEATS=$SEATS
MEMORY=$MEMORY
CORES=$CORES

# nodeport or l2
ACCESS=$ACCESS
NODEPORT_START=$NODEPORT_START
IP_START=$IP_START

# host-passthrough gives eNSP the nested virtualization it needs
CPU_MODEL=$CPU_MODEL
IMAGE=$IMAGE
IMAGE_PATH=$IMAGE_PATH
Y
render_namespace > "$new/manifests/namespace.yaml"
k=0
for ((n=1; n<=SEATS; n++)); do
  s=$(seat_name "$n"); e=${endpoint[$s]:-}
  if [ -z "$e" ]; then e=${free[$k]}; k=$((k+1)); fi
  echo "$s $ACCESS $e" >> "$new/endpoints"
  render_vm "$s" > "$new/manifests/$s-vm.yaml"
  render_service "$s" "$e" > "$new/manifests/$s-service.yaml"
done
if [ "$DRY" = 1 ]; then
  echo; echo "labs/$LAB_NAME would have $SEATS seats, $CORES cores and $MEMORY each, $ACCESS access, image $IMAGE:"
  awk '{print "    " $1 "  " $3}' "$new/endpoints"
  { read -r fits; read -r why; } <<<"$(seat_capacity $(( $(mem_mib "$MEMORY") + SEAT_OVERHEAD_MIB )))"
  echo "Seats of this size that fit right now: $fits ($why)."
  echo; echo "Dry run. Nothing was written."; exit 0
fi
rm -rf "$LAB_DIR/manifests"
mv "$new/manifests" "$LAB_DIR/manifests"; mv "$new/endpoints" "$LAB_DIR/endpoints"; mv "$new/lab.env" "$LAB_DIR/lab.env"

{ read -r fits; read -r why; } <<<"$(seat_capacity $(( $(mem_mib "$MEMORY") + SEAT_OVERHEAD_MIB )))"
echo
echo "$([ $existing = 1 ] && echo Updated || echo Created) labs/$LAB_NAME: $SEATS seats, $CORES cores and $MEMORY each, $ACCESS access."
if [ "$existing" = 0 ] && [ "$fits" -lt "$SEATS" ]; then warn "Only $fits seats of this size fit right now ($why)."; fi
echo "Nothing is deployed yet. Next:"
echo "  lab/apply.sh $LAB_NAME --dry-run     see what would happen"
echo "  lab/apply.sh $LAB_NAME               deploy it"
