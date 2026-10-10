#!/bin/bash
# Set up EDEN from start to finish: one main server, and workers if you list them. Safe to run again:
# finished steps are skipped.
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$HERE/lib/common.sh"
source "$HERE/lib/workers.sh"
source "$HERE/lib/cluster.sh"
source "$HERE/lib/storage.sh"
source "$HERE/lib/os.sh"
source "$HERE/lib/l2.sh"

usage() { cat <<'U'
Usage: ./setup.sh [options]
  --check              Check this machine only. Changes nothing.
  --interface NAME     Network interface to use
  --pod-cidr CIDR      Internal pod network
  --storage FOLDER     Disk or folder for the Windows image and the seats' disks
  --image TAG          Version of the Windows image, such as v2 (default: the newest)
  --firewall-off       Turn the firewall off instead of opening it for the cluster
  --admin-user NAME    Also give this existing Linux user kubectl access
  --l2 ADDRESSES       LAN addresses for seats: START-END or a block
  --workers LIST       More servers for seats, as ADDRESS,ADDRESS (needs SSH keys)
  --reboot-workers     Restart workers that have to switch to cgroup v2
  --image-file FILE    Load the Windows image from a file, not the internet
  --yes                Accept defaults, ask nothing
U
}
prep=() k8s=() kv=() yes=() l2='' workers=() reboot=() pod_cidr=$DEFAULT_POD_CIDR storage='' image=''
while [ $# -gt 0 ]; do case $1 in
  --check) exec bash "$HERE/install/01-prepare-host.sh" --check;;
  --interface|--pod-cidr) need_value "$@"; prep+=("$1" "$2"); [ "$1" = --interface ] || pod_cidr=$2; shift 2;;
  --storage) need_value "$@"; storage=$2; shift 2;;
  --image) need_value "$@"; image=$2; shift 2;;
  --firewall-off) prep+=("$1"); shift;;
  --admin-user) need_value "$@"; k8s+=("$1" "$2"); shift 2;;
  --image-file) need_value "$@"; kv+=("$1" "$(readlink -f "$2")"); shift 2;;
  --l2) need_value "$@"; l2=$2; shift 2;;
  --workers) need_value "$@"; IFS=', ' read -r -a workers <<<"$2"; shift 2;;
  --reboot-workers) reboot=(--reboot); shift;;
  --yes) yes=(--yes); EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_root
# Find a missing key now, not after half an hour of installing
for w in "${workers[@]}"; do t=$(worker_target "$w"); need_worker "$t"; done

# ---- Work that can run beside the rest: the seat image download, and preparing the workers
tmp=$(mktemp -d) dl='' wp=''
finish() {
  local rc=$?
  if [ -n "$dl" ]; then kill "$dl" 2>/dev/null || true; fi   # what it has is kept
  if [ -n "$wp" ] && kill -0 "$wp" 2>/dev/null; then echo; echo "Waiting for the workers to finish what they are doing."; workers_done || true; fi
  rm -f "$tmp"/setup-*; rmdir "$tmp" 2>/dev/null || true
  exit "$rc"
}
workers_done() { local rc=0; wait "$wp" || rc=$?; wp=''; cat "$tmp/setup-workers"; return "$rc"; }
trap finish EXIT
if [ ! -f /etc/kubernetes/admin.conf ]; then
  if [ -f /etc/kubernetes/kubelet.conf ]; then die "This server is already a worker in a cluster. Run setup on the main server instead."; fi
  choose_storage "$storage"
  if [ -n "$STORAGE" ]; then prep+=(--storage "$STORAGE"); mkdir -p "$STORAGE"; export EDEN_STORAGE=$STORAGE; else prep+=(--storage "$(mount_of /var/lib)"); fi
  if [ -z "$image" ] && [ "$EDEN_YES" = 0 ] && [ ${#kv[@]} = 0 ] && command -v python3 >/dev/null; then choose_image; image=$CHOSEN; fi
elif [ ! -f "$EDEN_STATE_DIR/original.env" ]; then
  echo "This server already runs a Kubernetes cluster that these scripts did not make. It is kept: only what is"
  echo "missing for the labs is added, and each step asks first."
  bash "$HERE/check-cluster.sh" || { echo; confirm "Continue anyway?" || die "Stopped. Nothing was changed."; }
  use_cluster
  if [ -n "$(active_firewall)" ]; then bash "$HERE/network/open-firewall.sh" "${yes[@]}"; fi
fi
if [ -n "$image" ]; then
  source "$HERE/lib/image.sh"; image=$(image_ref "$image")
  if [ "$image" != "$LAB_IMAGE" ]; then save_image_choice "$image"; fi
fi
if [ ! -f /etc/kubernetes/admin.conf ]; then
  check=0; bash "$HERE/install/01-prepare-host.sh" --check "${prep[@]}" > "$tmp/setup-check" 2>&1 || check=1
  if [ "$check" = 0 ] && [ ${#kv[@]} = 0 ] && ! ctr -n k8s.io images ls -q 2>/dev/null | grep -xF "$LAB_IMAGE" >/dev/null; then
    echo "The seat image downloads in the background while the rest is installed."
    bash "$HERE/install/04-install-kubevirt.sh" --download > /dev/null 2> "$tmp/setup-image" & dl=$!
  fi
  only=(); [ "$check" = 0 ] || only=(--cgroup-only)
  # A main server that only has to switch to cgroup v2 need not hold up the workers
  if [ ${#workers[@]} -gt 0 ] && { [ "$check" = 0 ] || [ "$(grep -F FAIL "$tmp/setup-check" | sed 's/.*FAIL[^ ]*  *//' | cut -c1-9)" = "cgroup v1" ]; }; then
    echo "Workers can be prepared at the same time. Swap is turned off on them, their firewall is opened, and a worker"
    echo "that still uses cgroup v1 has to restart once."
    if confirm "Prepare ${workers[*]} now?"; then
      if [ "$EDEN_YES" = 0 ] && [ ${#reboot[@]} = 0 ] && confirm "Restart a worker if it needs that?"; then reboot=(--reboot); fi
      echo "Preparing the workers in the background. Logs: $tmp"
      bash "$HERE/cluster/prepare-workers.sh" "${workers[@]}" --pod-cidr "$pod_cidr" --logs "$tmp" "${reboot[@]}" "${only[@]}" > "$tmp/setup-workers" 2>&1 & wp=$!
    fi
  fi
  echo
fi

echo "${_B}Step 1 of 4: prepare the host${_N}";     bash "$HERE/install/01-prepare-host.sh" "${prep[@]}" "${yes[@]}"
echo; echo "${_B}Step 2 of 4: Kubernetes${_N}";     bash "$HERE/install/02-install-kubernetes.sh" "${k8s[@]}" "${yes[@]}"
echo; echo "${_B}Step 3 of 4: Cilium and Hubble${_N}"; bash "$HERE/install/03-install-cilium.sh" "${yes[@]}"
if [ -n "$dl" ] && ! kill -0 "$dl" 2>/dev/null; then dl=''; fi
echo; echo "${_B}Step 4 of 4: KubeVirt${_N}";       bash "$HERE/install/04-install-kubevirt.sh" "${kv[@]}" "${yes[@]}"
dl=''
if [ -n "$wp" ]; then echo; echo "${_B}Workers prepared in the background${_N}"; workers_done || true; fi
failed=()
for w in "${workers[@]}"; do
  echo; echo "${_B}Adding the worker $w${_N}"
  bash "$HERE/cluster/add-worker.sh" "$w" "${yes[@]}" || failed+=("$w")
done
l2_possible() { ( use_cluster; l2_enabled ); }
if [ -n "$l2" ] && ! l2_possible; then warn "This cluster cannot give seats LAN addresses, so --l2 was ignored. Seats use the server's address, with one port each."
elif [ -n "$l2" ]; then bash "$HERE/network/configure-l2.sh" --range "$l2" "${yes[@]}"
elif [ "$EDEN_YES" = 0 ] && l2_possible && confirm "Give each seat its own LAN address (L2)? You need reserved addresses"; then
  bash "$HERE/network/configure-l2.sh"
fi
if [ ${#failed[@]} -gt 0 ]; then warn "Not added: ${failed[*]}. The rest works. Try each again with: cluster/add-worker.sh ADDRESS"; fi
echo; echo "${_G}EDEN is ready.${_N} Create a lab with: lab/create.sh"
