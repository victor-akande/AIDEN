#!/bin/bash
# Give every worker the same seat image as this server, for example after an image update.
# Workers never download it from the internet.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/workers.sh"
case ${1:-} in '') ;; -h|--help) echo "Usage: cluster/sync-image.sh"; exit 0;; *) die "Unknown option: $1";; esac
need_root; use_cluster; need_cmds ctr
list=$(workers); [ -n "$list" ] || { echo "This cluster has no workers."; exit 0; }
failed=()
while read -r node target <&3; do
  step "$node"
  ( need_worker "$target"; give_image "$node" "$target" ) || failed+=("$node")
done 3<<<"$list"
[ ${#failed[@]} -eq 0 ] || die "Not up to date: ${failed[*]}. The other workers are."
echo; echo "Every worker has the current seat image."
