#!/bin/bash
# Delete a lab's seats and addresses. The saved settings stay unless --purge.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/lab.sh"
usage() { cat <<'U'
Usage: lab/delete.sh NAME [options]
  --purge    Also delete the saved settings in labs/NAME
  --yes      Ask nothing
U
}
NAME='' PURGE=0
while [ $# -gt 0 ]; do case $1 in
  --purge) PURGE=1; shift;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  -*) usage >&2; die "Unknown option: $1";;
  *) [ -z "$NAME" ] || die "Give one lab name."; NAME=$1; shift;;
esac; done
[ -n "$NAME" ] || { usage >&2; die "Which lab?"; }
valid_lab_name "$NAME" || exit 1
use_cluster
LAB_NAME=$NAME NS=eden-$NAME LAB_DIR=$LABS_DIR/$NAME
if [ -d "$LAB_DIR" ]; then lab_lock; fi

if ns_exists; then
  echo "This deletes every VM in lab '$NAME' and anything saved on them:"
  kubectl -n "$NS" get vm -o json | jq -r '.items[]|"    \(.metadata.name)  \(.status.printableStatus//"")"'
  other=$(kubectl -n "$NS" get vm,svc,deploy,sts,ds,pvc -o json | jq -r '[.items[]|select(.metadata.labels["eden/lab"]==null)|"\(.kind)/\(.metadata.name)"]|join(" ")')
  [ -z "$other" ] || die "The namespace also holds things these scripts did not create: $other. Remove them first."
  confirm "Delete lab '$NAME'?" || die "Stopped. Nothing was deleted."
  kubectl delete ns "$NS" --timeout=5m
  echo "Lab '$NAME' is gone. The cached Windows image stays ready for the next one."
else echo "Lab '$NAME' is not deployed."; fi
if [ "$PURGE" = 1 ] && [ -d "$LAB_DIR" ]; then
  confirm "Delete the saved settings in labs/$NAME too?" || exit 0
  rm -rf "$LAB_DIR"; echo "Deleted labs/$NAME."
fi
