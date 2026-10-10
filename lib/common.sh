# shellcheck shell=bash
# Shared helpers. Sourced by every script, never run directly.

EDEN_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../versions.env
source "$EDEN_ROOT/versions.env"

EDEN_SETTINGS=${EDEN_SETTINGS:-$EDEN_ROOT/settings.env}   # this server's own choices, not in Git
EDEN_STATE_DIR=${EDEN_STATE_DIR:-/var/lib/eden}
EDEN_YES=${EDEN_YES:-0}

# Only services carrying this label get a LAN IP and are announced.
# shellcheck disable=SC2034
{
  L2_LABEL_KEY=l2-announce
  L2_LABEL_VALUE=true
  L2_POOL_NAME=lan-pool
  L2_POLICY_NAME=labelled-services
}

if [ -t 1 ]; then _R=$'\e[31m' _Y=$'\e[33m' _G=$'\e[32m' _B=$'\e[1m' _N=$'\e[0m'
else _R='' _Y='' _G='' _B='' _N=''; fi
step() { echo; echo "${_B}==> $*${_N}"; }
info() { echo "    $*"; }
ok()   { echo "${_G}    OK${_N}  $*"; }
warn() { echo "${_Y}    WARNING${_N}  $*" >&2; }
die()  { echo "${_R}ERROR${_N}  $*" >&2; exit 1; }

need_root() { [ "$(id -u)" -eq 0 ] || die "Run this script as root."; }
need_cmds() {
  local c missing=()
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  [ ${#missing[@]} -eq 0 ] || die "Missing commands: ${missing[*]}"
}
# Usage: need_value "$@"   (first argument is the option, second its value)
need_value() { [ $# -ge 2 ] && [ -n "$2" ] || die "$1 needs a value."; }

use_cluster() {
  if [ -z "${KUBECONFIG:-}" ] && [ -r /etc/kubernetes/admin.conf ]; then
    export KUBECONFIG=/etc/kubernetes/admin.conf
  fi
  if [ -z "${KUBECONFIG:-}" ] && [ ! -r "${HOME:-/root}/.kube/config" ]; then
    # K3s and RKE2 keep it elsewhere
    local f
    for f in /etc/rancher/k3s/k3s.yaml /etc/rancher/rke2/rke2.yaml; do if [ -r "$f" ]; then export KUBECONFIG=$f; fi; done
    if [ -z "${KUBECONFIG:-}" ] && [ -e /etc/kubernetes/admin.conf ]; then
      die "Your user ($(id -un)) has no access to the cluster yet. Run this with sudo, or give yourself access once:
         mkdir -p ~/.kube
         sudo install -m 600 -o $(id -un) /etc/kubernetes/admin.conf ~/.kube/config"
    fi
  fi
  need_cmds kubectl jq
  # Kubernetes can pause for some seconds while many seats start, so do not give up at once
  local end=$((SECONDS + ${EDEN_API_WAIT:-30}))
  until kubectl get --raw /readyz --request-timeout=5s >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || break
    sleep "${EDEN_POLL:-2}"
  done
  kubectl get --raw /readyz --request-timeout=5s >/dev/null 2>&1 \
    || die "Cannot reach the Kubernetes API. Is the cluster installed and running?"
}

# Wait until the API has answered several times in a row. wait_for_cluster [SECONDS]
wait_for_cluster() {
  local end=$((SECONDS + ${1:-600})) ok=0 told=0
  while [ "$SECONDS" -lt "$end" ]; do
    if kubectl get --raw /readyz --request-timeout=5s >/dev/null 2>&1; then ok=$((ok + 1)); else
      ok=0; if [ "$told" = 0 ]; then info "Waiting for Kubernetes to answer again."; told=1; fi
    fi
    if [ "$ok" -ge 3 ]; then return 0; fi
    sleep "${EDEN_POLL:-2}"
  done
  return 1
}

# register_image IMAGE [SECONDS]: make sure Kubernetes can find a downloaded image, then protect it.
# containerd adds an entry under the image's ID and marks it "managed" when it is done. It skips images
# that already carry that mark, so never set it here: clear it, and wait for containerd to put it back.
register_image() {
  local end=$((SECONDS + ${2:-600})) labels
  ctr -n k8s.io images label "$1" io.cri-containerd.image= >/dev/null || return 1
  while [ "$SECONDS" -lt "$end" ]; do
    labels=$(ctr -n k8s.io images ls "name==$1") || labels=''
    if grep -F 'io.cri-containerd.image=managed' <<<"$labels" >/dev/null; then
      # Without this label Kubernetes may delete the image when the disk fills up
      ctr -n k8s.io images label "$1" io.cri-containerd.pinned=pinned >/dev/null; return
    fi
    sleep "${EDEN_POLL:-2}"
  done
  return 1
}

confirm() {
  [ "$EDEN_YES" = 1 ] && return 0
  local reply
  read -r -p "$1 [y/N]: " reply || return 1
  [[ "$reply" =~ ^[yY]([eE][sS])?$ ]]
}

# ask VAR "Question" default [validator]; repeats until the validator passes
ask() {
  local __var=$1 __q=$2 __def=$3 __check=${4:-} __in
  while :; do
    if [ "$EDEN_YES" = 1 ]; then
      __in=$__def
    else
      read -r -p "$__q${__def:+ [$__def]}: " __in || die "No input available. Pass options and --yes instead."
      __in=${__in:-$__def}
    fi
    if [ -z "$__check" ] || "$__check" "$__in"; then
      printf -v "$__var" '%s' "$__in"
      return 0
    fi
    [ "$EDEN_YES" = 1 ] && die "Invalid value for: $__q"
  done
}

# ---- IPv4 arithmetic ------------------------------------------------------
valid_ip() {
  local o
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do
    [[ "$o" = 0 || "$o" != 0* ]] || return 1
    [ "$o" -le 255 ] || return 1
  done
}
ip2int() { local a b c d; IFS=. read -r a b c d <<<"$1"; echo $(( (a<<24) + (b<<16) + (c<<8) + d )); }
int2ip() { echo "$(( ($1>>24)&255 )).$(( ($1>>16)&255 )).$(( ($1>>8)&255 )).$(( $1&255 ))"; }
valid_cidr() {
  [[ "$1" =~ ^([0-9.]+)/([0-9]{1,2})$ ]] || return 1
  [ "$((10#${BASH_REMATCH[2]}))" -le 32 ] && valid_ip "${BASH_REMATCH[1]}"
}
# "10.0.0.5/24" -> "first last" as integers, including network and broadcast
cidr_bounds() {
  local ip=${1%/*} p=${1#*/} n mask
  n=$(ip2int "$ip"); mask=$(( p == 0 ? 0 : (0xFFFFFFFF << (32 - p)) & 0xFFFFFFFF ))
  echo "$(( n & mask )) $(( (n & mask) + (0xFFFFFFFF ^ mask) ))"
}
ranges_overlap() { [ "$1" -le "$4" ] && [ "$3" -le "$2" ]; }
cidrs_overlap() {
  local a b c d
  read -r a b <<<"$(cidr_bounds "$1")"; read -r c d <<<"$(cidr_bounds "$2")"
  ranges_overlap "$a" "$b" "$c" "$d"
}

# version_cmp A B -> prints -1, 0 or 1 (a leading "v" is ignored)
version_cmp() {
  local a=${1#v} b=${2#v}
  if [ "$a" = "$b" ]; then echo 0
  elif [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -1)" = "$a" ]; then echo -1
  else echo 1; fi
}

# Read KEY=value lines without executing them. Only the listed keys are accepted.
# Usage: load_env FILE KEY...
load_env() {
  local file=$1 line k v allowed; shift
  allowed=" $* "
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]] || die "$file: cannot read line: $line"
    k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
    [[ "$allowed" == *" $k "* ]] || die "$file: unknown setting $k"
    if [[ "$v" =~ ^\"(.*)\"$ ]]; then v=${BASH_REMATCH[1]}; fi
    printf -v "$k" '%s' "$v"
  done < "$file"
}

# Address of the main server (the control plane), whatever order the nodes are listed in
node_ip() {
  kubectl get nodes -o json | jq -r '([.items[]|select(.metadata.labels["node-role.kubernetes.io/control-plane"]!=null)] + .items)[0]
    | [.status.addresses[]|select(.type=="InternalIP").address][0]'
}

# Remember what the installer added, so teardown removes only that
record_state() { mkdir -p "$EDEN_STATE_DIR"; chmod 700 "$EDEN_STATE_DIR"; grep -qxF "$2" "$EDEN_STATE_DIR/$1" 2>/dev/null || echo "$2" >> "$EDEN_STATE_DIR/$1"; }

# Download, but drop a stalled connection after 20 seconds and try again
fetch() { curl -fsSL --connect-timeout 30 --speed-limit 1024 --speed-time 20 --retry 6 --retry-all-errors --retry-delay 2 "$@"; }

# fetch_big URL FILE: download in 8 pieces at once, much faster on a distant or lossy line.
# Falls back to one plain download if the server cannot send pieces.
fetch_big() {
  local url=$1 out=$2 n=8 size part i ok=1 pids=()
  size=$(fetch -I "$url" | tr -d '\r' | awk 'tolower($1)=="content-length:"{s=$2} END{print s+0}') || size=0
  if [ "$size" -ge 8388608 ]; then
    part=$(( size / n + 1 ))
    for ((i = 0; i < n; i++)); do
      fetch -r "$(( i * part ))-$(( i == n - 1 ? size - 1 : (i + 1) * part - 1 ))" -o "$out.part$i" "$url" & pids+=($!)
    done
    for i in "${pids[@]}"; do wait "$i" || ok=0; done
    if [ "$ok" = 1 ]; then for ((i = 0; i < n; i++)); do cat "$out.part$i"; done > "$out"; fi
    rm -f "$out".part*
    if [ "$ok" = 1 ] && [ "$(stat -c %s "$out")" = "$size" ]; then return 0; fi
  fi
  fetch -o "$out" "$url"
}

# install_release_bin NAME BASE_URL   (expects BASE_URL.tar.gz and .sha256sum)
install_release_bin() {
  local name=$1 base=$2 tmp file existed=0
  file=$(basename "$base").tar.gz
  [ -e "/usr/local/bin/$name" ] && existed=1
  tmp=$(mktemp -d)
  ( set -e; cd "$tmp"
    fetch_big "$base.tar.gz" "$file"
    fetch -o "$file.sha256sum" "$base.tar.gz.sha256sum"
    sha256sum --check --quiet "$file.sha256sum"
    tar xzf "$file" "$name"
    install -m 0755 "$name" "/usr/local/bin/$name" ) || { rm -rf "$tmp"; die "Could not install $name."; }
  rm -rf "$tmp"
  [ "$existed" = 1 ] || record_state installed-bins "/usr/local/bin/$name"
}

# The image chosen with install/image.sh, if any
if [ -f "$EDEN_SETTINGS" ]; then load_env "$EDEN_SETTINGS" LAB_IMAGE; fi
