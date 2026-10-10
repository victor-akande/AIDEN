# shellcheck shell=bash
# Helpers for clusters with more than one server. The main server reaches workers over SSH keys.

WORKER_DIR=/var/lib/eden/scripts      # where a worker keeps its copy of these scripts
# shellcheck source=image.sh
source "$EDEN_ROOT/lib/image.sh"

IMAGE_LABEL=eden/image-ready          # seats only start on servers with this label
SSH_NOTE=eden/ssh                     # how to reach a worker, noted on its node
IFACE_NOTE=eden/interface             # the worker's LAN interface, noted on its node

# worker_target [USER@]ADDRESS -> USER@ADDRESS
worker_target() {
  [[ "$1" =~ ^([a-z_][a-z0-9_-]*@)?[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "'$1' is not a server address. Use ADDRESS or USER@ADDRESS."
  case $1 in *@*) echo "$1";; *) echo "root@$1";; esac
}
# on_worker TARGET COMMAND...   runs as root there; standard input is passed on
on_worker() {
  local t=$1 c; shift
  c=$(printf '%q ' "$@")
  case $t in root@*) ;; *) c="sudo -n $c";; esac
  ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
      -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR "$t" "$c"
}
need_worker() { # TARGET
  local e
  need_cmds ssh
  if e=$(on_worker "$1" true </dev/null 2>&1); then return 0; fi
  die "Cannot sign in to $1 with an SSH key: ${e:-no answer}
       Set up a key once from this server, then run this again:
         [ -f ~/.ssh/id_ed25519 ] || ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519
         ssh-copy-id $1
       A user other than root also needs sudo without a password."
}

# worker_facts TARGET MAIN_ADDRESS [INTERFACE] -> NAME MACHINE_ID CLOCK INTERFACE ADDRESS new|joined [PREPARED_FOR]
worker_facts() {
  on_worker "$1" bash -s "$2" "${3:-}" <<'R'
r=$(ip -4 route get "$1" 2>/dev/null | head -1)
dev=${2:-$(sed -nE 's/.* dev ([^ ]+).*/\1/p' <<<"$r")}
src=$(ip -o -4 addr show dev "$dev" 2>/dev/null | awk '{sub("/.*","",$4); print $4; exit}')
state=new; [ ! -f /etc/kubernetes/kubelet.conf ] || state=joined
echo "$(uname -n | tr '[:upper:]' '[:lower:]') $(cat /etc/machine-id) $(date +%s) ${dev:--} ${src:--} $state $(cat /var/lib/eden/prepared 2>/dev/null)"
R
}

# Every worker added by these scripts, as: NODE TARGET
workers() {
  kubectl get nodes -o json | jq -r --arg k "$SSH_NOTE" '.items[]|select(.metadata.annotations[$k])|"\(.metadata.name) \(.metadata.annotations[$k])"'
}
# The node this script runs on
local_node() {
  local mine
  mine=$(ip -o -4 addr show | awk '{sub("/.*","",$4); print $4}' | jq -Rn '[inputs]')
  kubectl get nodes -o json | jq -r --argjson mine "$mine" '[.items[]|select(any(.status.addresses[]; .type=="InternalIP" and (.address as $a|$mine|index($a)))).metadata.name][0] // empty'
}
# Seats running on a node, as: NAMESPACE/SEAT
seats_on() {
  kubectl get vmi -A -o json | jq -r --arg n "$1" '.items[]|select(.status.nodeName==$n)|"\(.metadata.namespace)/\(.metadata.name)"'
}

image_digest() { awk -v i="$LAB_IMAGE" '$1==i{print $3}'; }   # reads "ctr images ls"
label_image_ready() { kubectl label node "$1" "$IMAGE_LABEL=true" --overwrite >/dev/null; }

# wait_node NODE [SECONDS]: ready, with enough free disk for Kubernetes to accept seats
wait_node() {
  local end=$((SECONDS + ${2:-600})) s
  while [ "$SECONDS" -lt "$end" ]; do
    s=$(kubectl get node "$1" -o json 2>/dev/null | jq -r '[.status.conditions[]?|select(.type=="Ready" or .type=="DiskPressure")|"\(.type)=\(.status)"]|sort|join(" ")') || s=''
    if [ "$s" = "DiskPressure=False Ready=True" ]; then return 0; fi
    sleep "${EDEN_POLL:-5}"
  done
  return 1
}

# Copy the seat image from this server to a worker, check it, protect it, and open the worker for seats.
# give_image NODE TARGET
give_image() {
  local node=$1 t=$2 want have
  want=$(ctr -n k8s.io images ls "name==$LAB_IMAGE" | image_digest)
  [ -n "$want" ] || die "This server does not have $LAB_IMAGE. Run install/04-install-kubevirt.sh first."
  have=$(on_worker "$t" ctr -n k8s.io images ls "name==$LAB_IMAGE" </dev/null | image_digest) || die "Cannot read the images on $node."
  if [ "$have" = "$want" ]; then info "$node already has the seat image."
  else
    kubectl label node "$node" "$IMAGE_LABEL-" >/dev/null
    info "Copying the seat image to $node over your network. This takes a few minutes."
    ctr -n k8s.io images export --platform linux/amd64 - "$LAB_IMAGE" | on_worker "$t" ctr -n k8s.io images import - >/dev/null \
      || die "The copy to $node failed. Run this again. No seat can start there until it works.
       If it says 'content digest ... not found', the copy on this server is incomplete.
       Repair it first with: install/04-install-kubevirt.sh --pull"
    have=$(on_worker "$t" ctr -n k8s.io images ls "name==$LAB_IMAGE" </dev/null | image_digest) || have=''
    [ "$have" = "$want" ] || die "The copy on $node does not match (${have:-missing}, expected $want). Run this again."
  fi
  # shellcheck disable=SC2016
  on_worker "$t" bash -c 'source "$1/lib/common.sh"; register_image "$2"' _ "$WORKER_DIR" "$LAB_IMAGE" </dev/null \
    || die "containerd on $node has not registered the image. Wait a few minutes and run this again."
  wait_node "$node" || die "$node is not ready, or is short of disk space. See: kubectl describe node $node"
  label_image_ready "$node"
  note_image "$node" "$LAB_IMAGE" "$(local_image_id "$LAB_IMAGE")"
  ok "$node has the seat image and is open for seats"
}

# Send a worker the scripts it needs, set to the version this cluster runs
send_scripts() { # TARGET KUBERNETES_VERSION
  local d; d=$(mktemp -d)
  cp -r "$EDEN_ROOT/install" "$EDEN_ROOT/lib" "$EDEN_ROOT/network" "$EDEN_ROOT/teardown.sh" "$EDEN_ROOT/versions.env" "$d/"
  sed -i "s/^K8S_VERSION=.*/K8S_VERSION=$2/" "$d/versions.env"
  # A minimal openEuler has no tar yet, but always has python3 (dnf needs it)
  # shellcheck disable=SC2016
  tar -C "$d" -cz . | on_worker "$1" bash -c 'umask 077; mkdir -p "$1" || exit
    if command -v tar >/dev/null; then exec tar -xz --no-same-owner -C "$1"; fi
    exec python3 -c "import sys,tarfile; tarfile.open(fileobj=sys.stdin.buffer, mode=\"r|gz\").extractall(sys.argv[1])" "$1"' _ "$WORKER_DIR" || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}
# Let every server through every other server's firewall. Servers without a firewall are left alone.
# open_firewalls PODS SERVICES [NEW_TARGET NEW_ADDRESS]
open_firewalls() {
  local pods=$1 services=$2 new=${3:-} nodes list t
  nodes=$( { kubectl get nodes -o json | jq -r '.items[].status.addresses[]|select(.type=="InternalIP" and (.address|contains(":")|not)).address'; echo "${4:-}"; } | grep . | sort -u | paste -sd,)
  pods=$(paste -sd, <<<"$pods"); services=$(paste -sd, <<<"$services")
  bash "$EDEN_ROOT/network/open-firewall.sh" --yes --nodes "$nodes" --pods "$pods" --services "$services" >/dev/null || return 1
  list=$(workers | awk '{print $2}'); [ -z "$new" ] || list=$(printf '%s\n%s\n' "$list" "$new" | grep . | sort -u)
  while read -r t <&4; do
    [ -n "$t" ] || continue
    if ! on_worker "$t" bash "$WORKER_DIR/network/open-firewall.sh" --yes --nodes "$nodes" --pods "$pods" --services "$services" </dev/null >/dev/null; then
      if [ "$t" = "$new" ]; then return 1; fi
      warn "The firewall on $t was not checked. If seats there stop working, run: cluster/add-worker.sh ${t#root@}"
    fi
  done 4<<<"$list"
}
# Remove Kubernetes from a worker and restore its settings
reset_worker() { # TARGET
  local h
  h=$(on_worker "$1" uname -n </dev/null) && on_worker "$1" bash "$WORKER_DIR/teardown.sh" <<<"$h"
}
