#!/bin/bash
# Install KubeVirt and virtctl, and cache the Windows lab image on this node.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() { cat <<'U'
Usage: install/04-install-kubevirt.sh [options]
  --check        Report what is installed. Changes nothing.
  --upgrade      Allow upgrading an older KubeVirt to the pinned version
  --pull         Download the lab image again even if it is cached
  --image-file F Load the lab image from a file instead of downloading it
  --skip-image   Do not download the lab image
  --yes          Ask nothing
U
}
CHECK=0 UPGRADE=0 PULL=0 SKIP=0 IMAGE_FILE=''
while [ $# -gt 0 ]; do case $1 in
  --check) CHECK=1; shift;;
  --upgrade) UPGRADE=1; shift;;
  --pull) PULL=1; shift;;
  --skip-image) SKIP=1; shift;;
  --image-file) need_value "$@"; IMAGE_FILE=$2; shift 2;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_root
[ -z "$IMAGE_FILE" ] || [ -r "$IMAGE_FILE" ] || die "Cannot read $IMAGE_FILE."
use_cluster
need_cmds ctr curl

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
  else step "Downloading the lab image (about 21 GB)"; ctr -n k8s.io images pull "$LAB_IMAGE"; fi
  register_image "$LAB_IMAGE" || die "containerd has not registered $LAB_IMAGE, so seats could not start.
       The disk may still be busy. Wait a few minutes and run this again."
  # Unpacking keeps the disk so busy that Kubernetes can stop answering for a while
  wait_for_cluster || die "Kubernetes is not answering. Wait a few minutes and run this again."
fi
echo; echo "KubeVirt is ready. Next: network/configure-l2.sh (for one IP per seat) or lab/create.sh"
