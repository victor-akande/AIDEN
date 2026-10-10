# shellcheck shell=bash
# Versions of the Windows image: on this server, in the registry, and under each seat. Needs lib/common.sh.
# An image is recognised by the ID of its configuration, which stays the same whatever tag or index points to it.

IMAGE_NOTE=eden/images      # on each node: "REF=ID REF=ID", so labs can be checked without root

image_repo() { sed -E 's/@.*//; s/:[^:/]*$//' <<<"$1"; }     # docker.io/a/b:tag -> docker.io/a/b
image_tag() { local t=${1#"$(image_repo "$1")"}; echo "${t#:}"; }
# A bare tag means a version of the usual image
image_ref() { case $1 in */*) echo "$1";; *) echo "$(image_repo "$LAB_IMAGE"):$1";; esac; }

local_image_id() { # REF -> ID, or nothing
  local d m
  d=$(ctr -n k8s.io images ls "name==$1" 2>/dev/null | awk -v i="$1" '$1==i{print $3}') || return 0
  [ -n "$d" ] || return 0
  m=$(ctr -n k8s.io content get "$d" 2>/dev/null) || return 0
  d=$(jq -r '[.manifests[]?|select(.platform.os=="linux" and .platform.architecture=="amd64").digest][0] // empty' <<<"$m" 2>/dev/null) || return 0
  if [ -n "$d" ]; then m=$(ctr -n k8s.io content get "$d" 2>/dev/null) || return 0; fi
  jq -r '.config.digest // empty' <<<"$m" 2>/dev/null || true
}
registry() { EDEN_FETCH_TRIES=${EDEN_FETCH_TRIES:-2} python3 "$EDEN_ROOT/lib/fetch_layers.py" "$@"; }
# remote_image REF -> ID SIZE LAYER,LAYER     fails quietly without internet
remote_image() { registry --info "$1" 2>/dev/null; }
# Every version in the registry, newest first, as: ID SIZE TAG,TAG. "latest" decides which one is newest.
remote_versions() { # REPO
  registry --tags "$1" 2>/dev/null | awk '
    {if (!($2 in tags)) order[++n]=$2; tags[$2]=tags[$2] (tags[$2]?",":"") $1; size[$2]=$3; if ($1=="latest") top=$2}
    END {if (top) print top, size[top], tags[top]; for (i=n;i>0;i--) if (order[i]!=top) print order[i], size[order[i]], tags[order[i]]}'
}
gb() { awk -v b="$1" 'BEGIN{printf "%.1f GB", b/1e9}'; }

# Note on a node which image each name means there
note_image() { # NODE REF ID
  local old
  [ -n "$3" ] || return 0
  old=$(kubectl get node "$1" -o json 2>/dev/null | jq -r --arg k "$IMAGE_NOTE" '.metadata.annotations[$k] // ""') || old=''
  kubectl annotate node "$1" "$IMAGE_NOTE=$(tr ' ' '\n' <<<"$old" | grep -vF "$2=" | tr '\n' ' ' | sed 's/^ *//')$2=$3" --overwrite >/dev/null
}
# Seats running something else than their image's name means now, as: NAMESPACE SEAT
old_seats() { # [NAMESPACE]
  { kubectl get nodes -o json; kubectl get pods -A -l kubevirt.io=virt-launcher -o json; } | jq -s -r --arg k "$IMAGE_NOTE" --arg ns "${1:-}" '
    ([.[0].items[] | {key:.metadata.name, value:((.metadata.annotations[$k] // "") | split(" ") | map(select(contains("=")) | split("=") | {key:.[0], value:.[1]}) | from_entries)}] | from_entries) as $want
    | .[1].items[] | select(.metadata.labels["eden/seat"] and .status.phase=="Running" and ($ns=="" or .metadata.namespace==$ns)) | . as $p
    | ([.spec.containers[]?, .spec.initContainers[]? | select(.name|startswith("volumebootdisk")) | .image][0] // "") as $ref
    | ([.status.containerStatuses[]?, .status.initContainerStatuses[]? | select(.name|startswith("volumebootdisk")) | .imageID][0] // "") as $id
    | $want[$p.spec.nodeName // ""][$ref] as $now
    # An ID after "@" is of another kind and cannot be compared
    | select($now and ($id|startswith("sha256:")) and $id != $now)
    | "\(.metadata.namespace) \(.metadata.labels["eden/seat"])"' | sort -u
}
save_image_choice() { # REF
  local t; t=$(mktemp)
  { echo "# Written by install/image.sh. Overrides versions.env on this server."; echo "LAB_IMAGE=$1"; } > "$t"
  install -m 0644 "$t" "$EDEN_SETTINGS"; rm -f "$t"; LAB_IMAGE=$1
}
# Show the versions and ask which one to use. Sets CHOSEN to a full name.
choose_image() {
  local list n=0 id size tags mark cached now answer names=()
  # shellcheck disable=SC2034
  CHOSEN=$LAB_IMAGE
  now=$(local_image_id "$LAB_IMAGE")
  list=$(remote_versions "$(image_repo "$LAB_IMAGE")") || list=''
  [ -n "$list" ] || { warn "Could not read the list of versions from the internet. Keeping $LAB_IMAGE."; return 0; }
  step "Versions of the Windows image"
  while read -r id size tags; do
    n=$((n+1)); mark=''; cached=0
    # Prefer the name "latest", so that later updates are noticed
    if [[ ",$tags," == *,latest,* ]]; then names+=(latest); mark='  newest, recommended'; else names+=("${tags%%,*}"); fi
    if [ "$id" = "$now" ]; then cached=1; elif [ -n "$(local_image_id "$(image_ref "${tags%%,*}")")" ]; then cached=1; fi
    [ "$cached" = 0 ] || mark+='  (on this server)'
    printf '    %d) %-22s %9s%s\n' "$n" "${tags//,/, }" "$(gb "$size")" "$mark"
  done <<<"$list"
  _valid_pick() { if [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le ${#names[@]} ]; then return 0; fi; warn "Type a number from the list."; return 1; }
  ask answer "Which one" 1 _valid_pick
  CHOSEN=$(image_ref "${names[$((answer-1))]}")
}
