#!/bin/bash
# Set up a single-node EDEN server from start to finish. Safe to run again:
# finished steps are skipped.
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$HERE/lib/common.sh"

usage() { cat <<'U'
Usage: ./setup.sh [options]
  --check              Check this machine only. Changes nothing.
  --interface NAME     Network interface to use
  --pod-cidr CIDR      Internal pod network
  --admin-user NAME    Also give this existing Linux user kubectl access
  --l2 ADDRESSES       LAN addresses for seats: START-END or a block
  --image-file FILE    Load the Windows image from a file, not the internet
  --yes                Accept defaults, ask nothing
U
}
prep=() k8s=() kv=() yes=() l2=''
while [ $# -gt 0 ]; do case $1 in
  --check) exec bash "$HERE/install/01-prepare-host.sh" --check;;
  --interface|--pod-cidr) need_value "$@"; prep+=("$1" "$2"); shift 2;;
  --admin-user) need_value "$@"; k8s+=("$1" "$2"); shift 2;;
  --image-file) need_value "$@"; kv+=("$1" "$(readlink -f "$2")"); shift 2;;
  --l2) need_value "$@"; l2=$2; shift 2;;
  --yes) yes=(--yes); EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_root

echo "${_B}Step 1 of 4: prepare the host${_N}";     bash "$HERE/install/01-prepare-host.sh" "${prep[@]}" "${yes[@]}"
echo; echo "${_B}Step 2 of 4: Kubernetes${_N}";     bash "$HERE/install/02-install-kubernetes.sh" "${k8s[@]}" "${yes[@]}"
echo; echo "${_B}Step 3 of 4: Cilium and Hubble${_N}"; bash "$HERE/install/03-install-cilium.sh" "${yes[@]}"
echo; echo "${_B}Step 4 of 4: KubeVirt${_N}";       bash "$HERE/install/04-install-kubevirt.sh" "${kv[@]}" "${yes[@]}"
if [ -n "$l2" ]; then bash "$HERE/network/configure-l2.sh" --range "$l2" "${yes[@]}"
elif [ "$EDEN_YES" = 0 ] && confirm "Give each seat its own LAN address (L2)? You need reserved addresses"; then
  bash "$HERE/network/configure-l2.sh"
fi
echo; echo "${_G}EDEN is ready.${_N} Create a lab with: lab/create.sh"
