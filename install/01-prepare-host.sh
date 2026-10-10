#!/bin/bash
# Check this machine and prepare it for Kubernetes.
#   01-prepare-host.sh --check    run the checks only, change nothing
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$EDEN_ROOT/lib/os.sh"
source "$EDEN_ROOT/lib/firewall.sh"
source "$EDEN_ROOT/lib/storage.sh"

usage() { cat <<'U'
Usage: install/01-prepare-host.sh [options]
  --check              Run the checks only. Changes nothing.
  --interface NAME     Network interface Kubernetes should use
  --pod-cidr CIDR      Internal pod network (default in versions.env)
  --storage FOLDER     Disk or folder for the Windows image and the seats' disks
  --firewall-off       Turn the firewall off instead of opening it for the cluster
  --worker             This server joins an existing cluster (used by cluster/add-worker.sh)
  --nodes LIST         Addresses of the cluster's other servers, for the firewall (used by cluster/add-worker.sh)
  --yes                Accept defaults, ask nothing
U
}
CHECK=0 IFACE='' POD_CIDR='' WORKER=0 STORAGE_ANSWER='' FW_OFF=0 NODES=''
while [ $# -gt 0 ]; do case $1 in
  --check) CHECK=1; shift;;
  --interface) need_value "$@"; IFACE=$2; shift 2;;
  --pod-cidr) need_value "$@"; POD_CIDR=$2; shift 2;;
  --storage) need_value "$@"; STORAGE_ANSWER=$2; shift 2;;
  --firewall-off) FW_OFF=1; shift;;
  --nodes) need_value "$@"; NODES=${2//,/ }; shift 2;;
  --worker) WORKER=1; shift;;
  --yes) EDEN_YES=1; shift;;
  -h|--help) usage; exit 0;;
  *) usage >&2; die "Unknown option: $1";;
esac; done
need_root
need_cmds ip awk sed grep curl stat df

CLUSTER=0
# A worker has kubelet.conf but no admin.conf
if [ -f /etc/kubernetes/admin.conf ] || [ -f /etc/kubernetes/kubelet.conf ]; then CLUSTER=1; fi

# ---- Settings -------------------------------------------------------------
default_iface=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
valid_iface() {
  [ -n "$1" ] && ip -o -4 addr show dev "$1" 2>/dev/null | grep inet >/dev/null && return 0
  warn "'$1' is not an interface with an IPv4 address."; return 1
}
valid_pod_cidr() {
  if valid_cidr "$1" && [ "${1#*/}" -le 24 ]; then return 0; fi
  warn "'$1' is not a valid pod network (use something like $DEFAULT_POD_CIDR)."; return 1
}
if [ "$CHECK" = 1 ] || [ "$CLUSTER" = 1 ]; then
  IFACE=${IFACE:-$default_iface}; POD_CIDR=${POD_CIDR:-$DEFAULT_POD_CIDR}
else
  if [ -z "$IFACE" ]; then
    step "Network interfaces"
    ip -o -4 addr show | awk '$2!="lo"{print "    " $2 "  " $4}'
    ask IFACE "Interface Kubernetes should use" "$default_iface" valid_iface
  fi
  [ -n "$POD_CIDR" ] || ask POD_CIDR "Pod network (internal, must not overlap your LAN)" "$DEFAULT_POD_CIDR" valid_pod_cidr
fi
valid_iface "$IFACE" || die "Choose a valid interface."
valid_pod_cidr "$POD_CIDR" || die "Choose a valid pod network."
for n in $NODES; do valid_ip "$n" || die "'$n' is not an address."; done
STORAGE=''
if [ "$CLUSTER" = 0 ]; then
  if [ "$CHECK" = 0 ] || [ -n "$STORAGE_ANSWER" ]; then choose_storage "$STORAGE_ANSWER"; fi
fi
NODE_IP=$(ip -o -4 addr show dev "$IFACE" | awk '{sub("/.*","",$4); print $4; exit}')

# ---- Checks ---------------------------------------------------------------
FAILED=0
fail() { echo "${_R}    FAIL${_N}  $*"; FAILED=1; }

step "Checking this machine"
[ "$(uname -m)" = x86_64 ] && ok "x86_64 processor" || fail "The lab image needs an x86_64 processor."
if os_detect; then
  ok "$OS_NAME"
  if [ "$CLUSTER" = 0 ] && other=$(containerd_conflict); then fail "The package '$other' clashes with containerd.io. Remove it first."; fi
else fail "$OS_NAME is not supported. Use openEuler, RHEL, Rocky, Alma, Ubuntu or Debian."; fi

cgroup_fs=$(stat -fc %T /sys/fs/cgroup 2>/dev/null || true)
CGROUP_V2=1
if [ "$cgroup_fs" = cgroup2fs ]; then ok "cgroup v2"
else CGROUP_V2=0; fail "cgroup v1. Kubernetes $K8S_VERSION will not start on it (1.35 and newer need cgroup v2)."; fi

if [ -e /dev/kvm ]; then
  ok "Hardware virtualization"
  nested=$(cat /sys/module/kvm_intel/parameters/nested /sys/module/kvm_amd/parameters/nested 2>/dev/null | head -1 || true)
  case "$nested" in
    Y|1) ok "Nested virtualization (needed by eNSP)";;
    *) fail "Nested virtualization is off, so eNSP devices cannot start. Set 'options kvm_intel nested=1' (or kvm_amd) in /etc/modprobe.d/kvm.conf and reboot.";;
  esac
else fail "/dev/kvm is missing. Enable VT-x or AMD-V in the BIOS."; fi

mem_gib=$(awk '/^MemTotal/{print int($2/1048576)}' /proc/meminfo)
if [ "$mem_gib" -lt 7 ]; then fail "${mem_gib} GiB of memory. At least 8 GB is needed before any seat."
elif [ "$mem_gib" -lt 30 ]; then warn "${mem_gib} GiB of memory only fits a couple of 8 GiB seats."
else ok "${mem_gib} GiB of memory"; fi

# The image is about 10 GB to download and about as much again once unpacked
disk_dir=$(_near "${STORAGE:-/var/lib/containerd}"); disk_gib=$(free_gib "$disk_dir")
if [ "$CLUSTER" = 1 ] || [ "$disk_gib" -ge "$STORAGE_MIN_GIB" ]; then ok "${disk_gib} GiB free for images and seats (${STORAGE:-$disk_dir})"
else
  other=$(storage_disks | awk -v m="$STORAGE_MIN_GIB" '$1>=m{print $2; exit}')
  if [ -z "$other" ]; then fail "Only ${disk_gib} GiB free on $disk_dir. At least $STORAGE_MIN_GIB GiB is needed."
  elif storage_empty /var/lib/containerd && storage_empty /var/lib/kubelet; then
    if [ "$CHECK" = 1 ]; then warn "Only ${disk_gib} GiB free on $disk_dir. Setup will suggest $other, which has room."
    else fail "Only ${disk_gib} GiB free on $disk_dir. Choose $other, which has room: --storage $other"; fi
  else
    fail "Only ${disk_gib} GiB free on $disk_dir, and it is already in use (by Docker?). Move it to $other first:"
    storage_move_steps "$other" | sed 's/^/          /'
  fi
fi
# The scripts keep the firewall on. Without its rules, pods cannot even reach Kubernetes.
case $(active_firewall) in
  '') ok "No firewall is on";;
  *) ok "The firewall ($(active_firewall)) will be $([ "$FW_OFF" = 1 ] && echo "turned off" || echo "opened for the cluster and Remote Desktop, and stays on")";;
esac

if [ "$CLUSTER" = 0 ]; then
  # All at once, because a slow link can take a while per site
  net=$(mktemp -d)
  i=0
  urls=(https://pkgs.k8s.io https://download.docker.com https://quay.io https://registry.k8s.io)
  # A worker gets the seat image and its scripts from the main server
  if [ "$WORKER" = 0 ]; then urls+=(https://github.com https://registry-1.docker.io); fi
  for url in "${urls[@]}"; do
    i=$((i+1))
    ( if curl -sS -o /dev/null --retry 1 --retry-all-errors --connect-timeout 30 --max-time 40 "$url" 2>/dev/null; then echo "ok $url"; else echo "fail $url"; fi > "$net/$i" ) &
  done
  wait
  while read -r result url; do
    if [ "$result" = ok ]; then ok "Can reach $url"; else fail "Cannot reach $url"; fi
  done < <(cat "$net"/*)
  rm -rf "$net"
fi

if [ "$CLUSTER" = 1 ]; then
  ok "Kubernetes is already set up here"
else
  cidrs_overlap "$POD_CIDR" "$SERVICE_CIDR" && fail "Pod network $POD_CIDR overlaps the service network $SERVICE_CIDR."
  clash=0
  while read -r net; do
    [[ "$net" == */* ]] || net=$net/32
    for c in "$POD_CIDR" "$SERVICE_CIDR"; do
      if cidrs_overlap "$c" "$net"; then fail "Cluster network $c overlaps existing network $net."; clash=1; fi
    done
  done < <(ip -4 route show | awk '$1!="default" && $1 ~ /^[0-9]/ {print $1}')
  [ "$clash" = 1 ] || ok "Cluster networks do not overlap existing routes"
  if command -v ss >/dev/null; then
    ports=(10250); if [ "$WORKER" = 0 ]; then ports+=(6443 2379 2380 10257 10259); fi
    for p in "${ports[@]}"; do
      if [ -n "$(ss -Hltn "sport = :$p")" ]; then fail "Port $p is already in use."; fi
    done
  fi
fi

if [ "$CGROUP_V2" = 0 ] && [ "$CHECK" = 0 ] && [ "$CLUSTER" = 0 ]; then
  if confirm "Switch this machine to cgroup v2? It takes effect after a reboot"; then
    enable_cgroup_v2 || die "Add 'systemd.unified_cgroup_hierarchy=1' to the kernel command line yourself, then reboot."
    echo; echo "cgroup v2 is set. Reboot, then run this script again."; exit 3
  fi
fi
[ "$FAILED" = 0 ] || die "Fix the failed checks above, then run this again. Nothing was changed."
if [ "$CHECK" = 1 ]; then echo; echo "All checks passed. Nothing was changed."; exit 0; fi
if [ "$CLUSTER" = 1 ]; then echo; echo "Host already prepared; leaving it alone."; exit 0; fi

# ---- Changes --------------------------------------------------------------
echo
fw=$(active_firewall)
echo "This will turn off swap, set SELinux (if used) to permissive, and install containerd."
if [ -n "$fw" ] && [ "$FW_OFF" = 1 ]; then echo "It turns the firewall ($fw) off."
elif [ -n "$fw" ]; then echo "The firewall ($fw) stays on. It will allow the cluster's own traffic, and Remote Desktop to the seats."; fi
[ -z "$STORAGE" ] || echo "The Windows image and the seats' disks go to $STORAGE."
confirm "Prepare this machine?" || die "Stopped. Nothing was changed."

mkdir -p "$EDEN_STATE_DIR"; chmod 700 "$EDEN_STATE_DIR"
if [ ! -f "$EDEN_STATE_DIR/original.env" ]; then
  {
    echo "ORIG_SELINUX_RUNTIME=$(getenforce 2>/dev/null || echo Disabled)"
    echo "ORIG_SELINUX_CONFIG=$(sed -n 's/^SELINUX=//p' /etc/selinux/config 2>/dev/null || true)"
    echo "ORIG_FIREWALLD_ENABLED=$(systemctl is-enabled firewalld 2>/dev/null || true)"
    echo "ORIG_FIREWALLD_ACTIVE=$(systemctl is-active firewalld 2>/dev/null || true)"
    echo "ORIG_UFW_ACTIVE=$([ "$(active_firewall)" = ufw ] && echo active || echo inactive)"
    echo "ORIG_CONTAINERD=$([ -n "$(pkg_version containerd.io)" ] && echo present || echo absent)"
    echo "ORIG_DOCKER_REPO=$(docker_repo_present && echo present || echo absent)"
  } > "$EDEN_STATE_DIR/original.env.tmp"
  mv "$EDEN_STATE_DIR/original.env.tmp" "$EDEN_STATE_DIR/original.env"
fi
printf 'NODE_IFACE=%s\nNODE_IP=%s\nPOD_CIDR=%s\n' "$IFACE" "$NODE_IP" "$POD_CIDR" > "$EDEN_STATE_DIR/install.env"

if [ -n "$STORAGE" ]; then step "Storage in $STORAGE"; storage_use "$STORAGE"; ok "/var/lib/containerd and /var/lib/kubelet are kept there"; fi

step "Turning off swap"
swapoff -a
# Tag the lines so teardown restores exactly these
sed -i -E '/^[^#].*[[:space:]]swap[[:space:]]/ s/^/#EDEN# /' /etc/fstab
# systemd also finds swap partitions by itself at boot, and kubelet will not start with swap on
if [ "$(systemctl is-enabled swap.target 2>/dev/null)" != masked ]; then
  touch "$EDEN_STATE_DIR/swap-masked"; systemctl mask swap.target
fi

step "Firewall and SELinux"
setenforce 0 2>/dev/null || true
if [ -f /etc/selinux/config ]; then sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config; fi
if [ "$FW_OFF" = 1 ]; then
  case $fw in firewalld) systemctl disable --now firewalld;; ufw) ufw disable;; esac
elif [ -n "$fw" ]; then
  fw_apply "$(fw_commands "$NODE_IP $NODES" "$POD_CIDR" "$SERVICE_CIDR")" || die "Could not open the firewall. To install without it: --firewall-off"
  ok "$fw lets the cluster and Remote Desktop through"
fi
# One that is installed but not running would start at the next boot, without these rules
if [ "$fw" != firewalld ]; then systemctl disable firewalld 2>/dev/null || true; fi

step "Kernel modules and forwarding"
printf 'overlay\nbr_netfilter\n' > /etc/modules-load.d/k8s.conf
modprobe overlay; modprobe br_netfilter
cat > /etc/sysctl.d/99-eden-k8s.conf <<'S'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
S
sysctl -q -p /etc/sysctl.d/99-eden-k8s.conf
[ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] || die "Could not turn on IP forwarding."

step "Tools and containerd $CONTAINERD_VERSION"
pkg_tools
have=$(pkg_version containerd.io)
if [ -n "$have" ] && [ "$(version_cmp "$have" "$CONTAINERD_VERSION")" -ge 0 ]; then
  info "containerd $have is already installed; keeping it."
else install_containerd "$CONTAINERD_VERSION"; fi
hold_containerd
mkdir -p /etc/containerd
if [ -f /etc/containerd/config.toml ] && [ ! -f "$EDEN_STATE_DIR/containerd-config.orig" ]; then
  cp -a /etc/containerd/config.toml "$EDEN_STATE_DIR/containerd-config.orig"
fi
containerd config default > /etc/containerd/config.toml
if grep -q SystemdCgroup /etc/containerd/config.toml; then
  sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
else
  sed -i -E '/runtimes\.runc\.options\][[:space:]]*$/a\            SystemdCgroup = true' /etc/containerd/config.toml
fi
# Download big layers in several pieces at once. The Windows image is one 10 GB
# layer, and a single connection rarely fills the link.
sed -i -E "/^[[:space:]]*\[plugins\.'io\.containerd\.transfer\.v1\.local'\]/,/^[[:space:]]*\[plugins\./{
  s/max_concurrent_downloads = .*/max_concurrent_downloads = 8/
  s/concurrent_layer_fetch_buffer = .*/concurrent_layer_fetch_buffer = 8388608/
}" /etc/containerd/config.toml
grep -q 'SystemdCgroup = true' /etc/containerd/config.toml || die "Could not set SystemdCgroup in the containerd config."
systemctl enable containerd; systemctl restart containerd
systemctl is-active --quiet containerd || die "containerd did not start. See: journalctl -u containerd"

echo; echo "Host ready."
[ "$WORKER" = 1 ] || echo "Next: install/02-install-kubernetes.sh"
