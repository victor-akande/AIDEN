#!/bin/bash
# Install KubeVirt and virtctl, and cache the Windows lab image on this server.
# Workers get the image from here, never from the internet.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/workers.sh"

usage() { cat <<'U'
Usage: install/04-install-kubevirt.sh [options]
  --check        Report what is installed. Changes nothing.
  --upgrade      Allow upgrading an older KubeVirt to the pinned version
  --pull         Download the lab image again even if it is cached
  --download     Only download the lab image. Needs no cluster yet, so it can run early
  --image-file F Load the lab image from a file instead of downloading it
  --skip-image   Do not download the lab image
  --yes          Ask nothing
U
}
CHECK=0 UPGRADE=0 PULL=0 SKIP=0 DOWNLOAD=0 IMAGE_FILE=''
while [ $# -gt 0 ]; do case $1 in
  --check) CHECK=1; shift;;
  --upgrade) UPGRADE=1; shift;;
  --pull) PULL=1; shift;;
  --download) DOWNLOAD=1; shift;;
  --skip-image) SKIP=1; shift;;
  --image-file) need_value "$@"; IMAGE_FILE=$2; shift 2;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_root
[ -z "$IMAGE_FILE" ] || [ -r "$IMAGE_FILE" ] || die "Cannot read $IMAGE_FILE."
DL_DIR=$EDEN_STATE_DIR/download
one_download() { mkdir -p "$EDEN_STATE_DIR"; chmod 700 "$EDEN_STATE_DIR"; exec 9> "$EDEN_STATE_DIR/download.lock"; flock -n 9 || { info "Waiting for the download that is already running."; flock 9; }; }
if [ "$DOWNLOAD" = 1 ]; then
  need_cmds python3 flock
  one_download; exec python3 "$EDEN_ROOT/lib/fetch_layers.py" "$LAB_IMAGE" "$DL_DIR"
fi
use_cluster
need_cmds ctr curl

# Download an image so that a dropped connection costs one small piece. containerd alone starts the
# whole layer again. What is here already is kept, so running this script again continues.
pull_image() {
  local image=$1 dir=$DL_DIR list rc=0 n digest size file kept=()
  list=$(mktemp); one_download
  # shellcheck disable=SC2046
  python3 "$EDEN_ROOT/lib/fetch_layers.py" "$image" "$dir" $(ctr -n k8s.io content ls -q) > "$list" || rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 2 ] && [ "$rc" != 127 ]; then rm -f "$list"
    die "The download stopped. Check the internet connection and run this again: it continues where it stopped."; fi
  while read -r digest size file; do
    info "Checking the download"
    if ! ctr -n k8s.io content ingest --expected-size "$size" --expected-digest "$digest" "eden-$digest" < "$file"; then
      rm -rf "$dir" "$list"; die "The download is damaged and was deleted. Run this again."; fi
    # Until the image refers to it, containerd would see it as rubbish to clear
    ctr -n k8s.io content label "$digest" "containerd.io/gc.root=eden" >/dev/null; kept+=("$digest")
  done < "$list"
  rm -rf "$dir" "$list"
  for n in 1 2 3; do
    if ctr -n k8s.io images pull "$image" >/dev/null; then
      for digest in "${kept[@]}"; do ctr -n k8s.io content label "$digest" "containerd.io/gc.root=" >/dev/null; done
      return 0
    fi
    [ "$n" = 3 ] || { warn "The download failed. Trying again."; sleep 10; }
  done
  die "Could not download $image. Check the internet connection and run this again."
}

running=$(kubectl -n kubevirt get kubevirt kubevirt -o json 2>/dev/null | jq -r '.status.observedKubeVirtVersion // empty') || running=''
cached=0; if ctr -n k8s.io images ls -q | grep -xF "$LAB_IMAGE" >/dev/null; then cached=1; fi
if [ "$CHECK" = 1 ]; then
  echo "KubeVirt:   ${running:-not installed} (pinned: $KUBEVIRT_VERSION)"
  echo "Lab image:  $([ $cached = 1 ] && echo cached || echo 'not cached') ($LAB_IMAGE)"
  echo "virtctl:    $(virtctl version --client 2>/dev/null | grep -oE 'GitVersion:"[^"]+"' | cut -d'"' -f2 || echo missing)"
  exit 0
fi

want=$KUBEVIRT_VERSION install=1
if [ -n "$running" ]; then
  case $(version_cmp "$running" "$KUBEVIRT_VERSION") in
    0)  info "KubeVirt $running is already installed."; install=0;;
    1)  warn "KubeVirt $running is newer than the pinned $KUBEVIRT_VERSION. Keeping it; downgrades are not supported."; install=0; want=$running;;
    -1) if [ "$UPGRADE" = 1 ]; then confirm "Upgrade KubeVirt $running to $KUBEVIRT_VERSION?" || die "Stopped."
        else warn "KubeVirt $running is older than the pinned $KUBEVIRT_VERSION. Keeping it. Use --upgrade to change it."; install=0; want=$running; fi;;
  esac
fi
rel=https://github.com/kubevirt/kubevirt/releases/download/$want
if [ "$install" = 1 ]; then
  [ -e /dev/kvm ] || die "/dev/kvm is missing. Enable virtualization in the BIOS."
  step "Installing KubeVirt $want"
  kubectl apply -f "$rel/kubevirt-operator.yaml"
  kubectl wait --for=condition=Established crd/kubevirts.kubevirt.io --timeout=2m
  kubectl -n kubevirt rollout status deploy/virt-operator --timeout=5m
  kubectl apply -f "$rel/kubevirt-cr.yaml"
  info "Downloading and starting its parts. This takes a few minutes, or longer on a slow link."
  if ! kubectl -n kubevirt wait kubevirt/kubevirt --for=condition=Available --timeout=30m; then
    kubectl -n kubevirt get pods | grep -v Running || true
    kubectl -n kubevirt get events --field-selector type=Warning -o json | jq -r '[.items[].message|select(test("pull"))]|last // empty' | cut -c1-300
    die "KubeVirt is not ready. Kubernetes keeps trying, so if this is a slow download, wait and run this again."
  fi
fi

have=$(virtctl version --client 2>/dev/null | grep -oE 'GitVersion:"[^"]+"' | cut -d'"' -f2) || have=''
if [ "$have" != "$want" ]; then
  step "Installing virtctl $want"
  [ -e /usr/local/bin/virtctl ] || record_state installed-bins /usr/local/bin/virtctl
  tmp=$(mktemp); fetch_big "$rel/virtctl-$want-linux-amd64" "$tmp"
  install -m 0755 "$tmp" /usr/local/bin/virtctl; rm -f "$tmp"
fi

if [ "$SKIP" = 0 ]; then
  if [ "$cached" = 1 ] && [ "$PULL" = 0 ]; then info "Lab image is already cached."
  elif [ -n "$IMAGE_FILE" ]; then
    step "Loading the lab image from $IMAGE_FILE (a few minutes)"
    ctr -n k8s.io images import "$IMAGE_FILE"
    ctr -n k8s.io images ls -q | grep -xF "$LAB_IMAGE" >/dev/null || die "$IMAGE_FILE does not contain $LAB_IMAGE."
  else step "Downloading the lab image (about 10 GB)"; pull_image "$LAB_IMAGE"; fi
  register_image "$LAB_IMAGE" || die "containerd has not registered $LAB_IMAGE, so seats could not start.
       The disk may still be busy. Wait a few minutes and run this again."
  # Unpacking keeps the disk so busy that Kubernetes can stop answering for a while
  wait_for_cluster || die "Kubernetes is not answering. Wait a few minutes and run this again."
  me=$(local_node); [ -n "$me" ] || die "Run this on a server of the cluster."
  wait_node "$me" || die "$me is not ready, or is short of disk space. See: kubectl describe node $me"
  label_image_ready "$me"
  if [ -n "$(workers)" ]; then bash "$EDEN_ROOT/cluster/sync-image.sh"; fi
fi
echo; echo "KubeVirt is ready. Next: network/configure-l2.sh (for one IP per seat) or lab/create.sh"
