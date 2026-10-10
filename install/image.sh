#!/bin/bash
# Show the versions of the Windows image, and choose the one new seats use.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/image.sh"

usage() { cat <<'U'
Usage: install/image.sh [options]
  (no options)   List the versions and ask which one to use
  --check        Only show whether this server has the newest version, and which seats do not run it
  --use TAG      Use this version, such as latest or v2
  --yes          Ask nothing. Alone it takes the newest version.
Running seats keep their image until you rebuild them.
U
}
CHECK=0 USE=''
while [ $# -gt 0 ]; do case $1 in
  --check) CHECK=1; shift;;
  --use) need_value "$@"; USE=$2; shift 2;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_root; use_cluster; need_cmds ctr python3

say_old() {
  local list ns names
  list=$(old_seats) || list=''
  [ -n "$list" ] || return 0
  echo; warn "These seats still run an older copy of their image:"
  for ns in $(cut -d' ' -f1 <<<"$list" | sort -u); do
    names=$(awk -v n="$ns" '$1==n{printf "%s ", $2}' <<<"$list")
    info "${ns#eden-}: $names"
    info "   To update them, which erases the work on them: lab/apply.sh ${ns#eden-} --recreate"
  done
}
have=$(local_image_id "$LAB_IMAGE")
if [ "$CHECK" = 1 ]; then
  read -r new size _ <<<"$(remote_image "$LAB_IMAGE")" || true
  echo "New labs use: $LAB_IMAGE"
  rc=0
  if [ -z "$have" ]; then warn "It is not on this server yet. Get it with: install/image.sh --use $(image_tag "$LAB_IMAGE")"; rc=1
  elif [ -z "${new:-}" ]; then warn "Could not reach the registry, so it is not known whether a newer one exists."
  elif [ "$new" = "$have" ]; then ok "This server has the current copy"
  else warn "The registry has a newer copy ($(gb "$size")). Get it with: install/image.sh --use $(image_tag "$LAB_IMAGE")"; rc=1; fi
  say_old; exit $rc
fi
if [ -n "$USE" ]; then
  CHOSEN=$(image_ref "$USE")
  remote_image "$CHOSEN" >/dev/null || [ -n "$(local_image_id "$CHOSEN")" ] || die "$CHOSEN does not exist, or the registry cannot be reached."
else choose_image; fi
before=$LAB_IMAGE want=$(remote_image "$CHOSEN" | cut -d' ' -f1) || want=''
if [ -n "$(local_image_id "$CHOSEN")" ] && { [ -z "$want" ] || [ "$(local_image_id "$CHOSEN")" = "$want" ]; }; then
  bash "$EDEN_ROOT/install/04-install-kubevirt.sh" --image "$CHOSEN" --yes
else
  confirm "Download $CHOSEN now?" || die "Stopped. New labs keep using $LAB_IMAGE."
  bash "$EDEN_ROOT/install/04-install-kubevirt.sh" --image "$CHOSEN" --pull --yes
fi
echo; ok "New labs use $CHOSEN"
if [ "$CHOSEN" != "$before" ]; then info "Labs you already made keep $before. To change one: lab/create.sh NAME --image $(image_tag "$CHOSEN")"; fi
LAB_IMAGE=$CHOSEN; say_old
