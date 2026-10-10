#!/bin/bash
# Show labs, their seats, and whether RDP answers.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/l2.sh"
source "$EDEN_ROOT/lib/lab.sh"
source "$EDEN_ROOT/lib/image.sh"
case ${1:-} in -h|--help) echo "Usage: lab/status.sh [NAME]   (no name: every lab)"; exit 0;; esac
use_cluster; need_cmds python3

if [ -n "${1:-}" ]; then valid_lab_name "$1" || exit 1; labs=$1
else labs=$( { kubectl get ns -l eden/lab -o json | jq -r '.items[].metadata.labels["eden/lab"]'
               for f in "$LABS_DIR"/*/lab.env; do [ ! -f "$f" ] || basename "$(dirname "$f")"; done; } | sort -u); fi
[ -n "$labs" ] || { echo "No labs yet. Create one with lab/create.sh"; exit 0; }
nip=$(node_ip)
for LAB_NAME in $labs; do
  NS=eden-$LAB_NAME
  echo; echo "${_B}$LAB_NAME${_N}"
  if ! kubectl get ns "$NS" >/dev/null 2>&1; then echo "  not deployed"; continue; fi
  declare -A addr=() rdp=() where=(); targets=()
  while read -r s m e; do
    [ -n "$s" ] || continue
    if [ "$m" = l2 ]; then addr[$s]=$e:3389; else addr[$s]=$nip:$e; fi
    targets+=("$s=${addr[$s]}")
  done <<<"$(live_endpoints)"
  if [ ${#targets[@]} -gt 0 ]; then
    while read -r s word _; do if [ -n "$s" ]; then if [ "$word" = ready ]; then rdp[$s]=answers; else rdp[$s]='no answer'; fi; fi
    done <<<"$(python3 "$EDEN_ROOT/lib/rdp_wait.py" 0 "${targets[@]}" || true)"
  fi
  while read -r s n; do if [ -n "$s" ]; then where[$s]=$n; fi
  done <<<"$(kubectl -n "$NS" get vmi -o json | jq -r '.items[]|"\(.metadata.name) \(.status.nodeName//"-")"')"
  printf '  %-10s %-22s %-22s %-10s %s\n' SEAT STATE ADDRESS RDP SERVER
  while IFS='|' read -r s state; do
    [ -n "$s" ] || continue
    printf '  %-10s %-22s %-22s %-10s %s\n' "$s" "$state" "${addr[$s]:-none}" "${rdp[$s]:--}" "${where[$s]:--}"
  done <<<"$(kubectl -n "$NS" get vm -o json | jq -r '.items|sort_by(.metadata.name)[]|"\(.metadata.name)|\(.status.printableStatus//"Unknown")"')"
  older=$(old_seats "$NS" | awk '{print $2}' | tr '\n' ' ')
  [ -z "$older" ] || echo "  Running an older copy of the image: $older(update: lab/apply.sh $LAB_NAME --recreate)"
  unset addr rdp where
done
