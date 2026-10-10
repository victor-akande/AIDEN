#!/bin/bash
# Do everything on new workers that does not need the cluster yet, on all of them at the same time.
# setup.sh runs this while it sets up the main server. cluster/add-worker.sh then joins them.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/workers.sh"

usage() { cat <<'U'
Usage: cluster/prepare-workers.sh [USER@]ADDRESS... [options]
  --pod-cidr CIDR    Internal pod network the cluster will use (default in versions.env)
  --reboot           Restart a worker that has to switch to cgroup v2
  --cgroup-only      Only switch workers to cgroup v2, for when the main server has to restart too
  --logs FOLDER      Where to keep one log per worker
U
}
LIST=() POD_CIDR=$DEFAULT_POD_CIDR REBOOT=0 CGROUP_ONLY=0 LOGS=''
while [ $# -gt 0 ]; do case $1 in
  --pod-cidr) need_value "$@"; POD_CIDR=$2; shift 2;;
  --reboot) REBOOT=1; shift;;
  --cgroup-only) CGROUP_ONLY=1; shift;;
  --logs) need_value "$@"; LOGS=$2; shift 2;;
  -h|--help) usage; exit 0;;
  -*) usage >&2; die "Unknown option: $1";;
  *) LIST+=("$1"); shift;;
esac; done
[ ${#LIST[@]} -gt 0 ] || { usage >&2; die "Which servers?"; }
need_root; need_cmds ip ssh tar
LOGS=${LOGS:-$(mktemp -d)}

restart_worker() { # TARGET
  local old now end
  old=$(on_worker "$1" cat /proc/sys/kernel/random/boot_id </dev/null)
  echo "Restarting it to switch to cgroup v2."
  on_worker "$1" systemctl reboot </dev/null || true
  end=$((SECONDS + 900))
  while [ "$SECONDS" -lt "$end" ]; do
    sleep "${EDEN_POLL:-5}"
    now=$(on_worker "$1" cat /proc/sys/kernel/random/boot_id </dev/null 2>/dev/null) || now=''
    if [ -n "$now" ] && [ "$now" != "$old" ]; then echo "It is back."; return 0; fi
  done
  die "It did not come back after the restart."
}
prepare() { # TARGET INTERFACE MAIN_ADDRESS
  local rc=0 run=(bash "$WORKER_DIR/install/01-prepare-host.sh" --worker --interface "$2" --pod-cidr "$POD_CIDR" --nodes "$3" --yes)
  send_scripts "$1" "$K8S_VERSION" || die "Could not copy the scripts."
  if [ "$CGROUP_ONLY" = 1 ] && [ "$(on_worker "$1" stat -fc %T /sys/fs/cgroup </dev/null)" = cgroup2fs ]; then return 0; fi
  on_worker "$1" "${run[@]}" </dev/null || rc=$?
  if [ "$rc" = 3 ]; then
    [ "$REBOOT" = 1 ] || die "It needs a reboot to finish switching to cgroup v2."
    restart_worker "$1"; [ "$CGROUP_ONLY" = 0 ] || return 0
    rc=0; on_worker "$1" "${run[@]}" </dev/null || rc=$?
  fi
  [ "$rc" = 0 ] || die "It is not ready. The reason is above."
  on_worker "$1" bash "$WORKER_DIR/install/02-install-kubernetes.sh" --prepare </dev/null
}

# Clones and wrong servers must be found before anything changes
names=" $(uname -n | tr '[:upper:]' '[:lower:]') " ids=" $(cat /etc/machine-id) "
pids=() who=() failed=0
for a in "${LIST[@]}"; do
  t=$(worker_target "$a"); ip=$(getent ahostsv4 "${t#*@}" | awk '{print $1; exit}') || ip=''
  me=$(ip -4 route get "${ip:-0.0.0.0}" 2>/dev/null | sed -nE 's/.* src ([0-9.]+).*/\1/p' | head -1) || me=''
  problem=''
  if [ -z "$me" ]; then problem="cannot find a route to it"
  elif ! facts=$(worker_facts "$t" "$me" ''); then problem="cannot sign in to it"
  else
    read -r name mid clock dev wip state prepared <<<"$facts"
    skew=$(( $(date +%s) - clock )); skew=${skew#-}
    if [ "$state" = joined ]; then problem="it already belongs to a cluster"
    elif [ "$dev" = lo ] || [ "$wip" = "$me" ]; then problem="it is this server"
    elif [ "$wip" = - ]; then problem="cannot find its network interface"
    elif [[ "$names" == *" $name "* ]]; then problem="another server is also called '$name'"
    elif [[ "$ids" == *" $mid "* ]]; then problem="another server has the same machine ID, as cloned servers do"
    elif [ "$skew" -gt 60 ]; then problem="its clock differs by $skew seconds"; fi
  fi
  # Adding the worker later checks again, and explains what to do
  if [ -n "$problem" ]; then warn "$a was not prepared: $problem."; failed=1; continue; fi
  names+="$name "; ids+="$mid "
  if [ "$prepared" = "$K8S_VERSION,$POD_CIDR,$dev" ]; then ok "$name is already prepared"; continue; fi
  info "Preparing $name ($wip)"
  prepare "$t" "$dev" "$me" > "$LOGS/$name.log" 2>&1 & pids+=($!); who+=("$name")
done
for i in "${!pids[@]}"; do
  if wait "${pids[$i]}"; then ok "${who[$i]} $([ "$CGROUP_ONLY" = 1 ] && echo "uses cgroup v2" || echo "is prepared")"
  else
    failed=1; warn "${who[$i]} was not fully prepared. The end of $LOGS/${who[$i]}.log:"
    grep -v '^ *$' "$LOGS/${who[$i]}.log" | tail -4 | sed 's/^/        /' >&2
  fi
done
[ "$failed" = 0 ]
