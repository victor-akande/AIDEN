# shellcheck shell=bash
# Everything that differs between Linux families lives here.
#   rhel    openEuler, RHEL, Rocky, Alma   (dnf)
#   debian  Ubuntu, Debian                 (apt)

os_detect() { # sets OS_FAMILY, OS_NAME, OS_ID, OS_CODENAME
  # shellcheck disable=SC1091
  eval "$(. /etc/os-release; printf 'OS_NAME=%q OS_ID=%q OS_CODENAME=%q' "${PRETTY_NAME:-Linux}" "${ID:-}" "${VERSION_CODENAME:-}")"
  if command -v dnf >/dev/null; then OS_FAMILY=rhel
  elif command -v apt-get >/dev/null && { [ "$OS_ID" = ubuntu ] || [ "$OS_ID" = debian ]; }; then OS_FAMILY=debian
  else OS_FAMILY=''; return 1; fi
}

# The daily refresh of the package lists holds dnf's lock, for many minutes on a slow line. It runs again later by itself.
free_dnf() { systemctl stop dnf-makecache.service 2>/dev/null && systemctl reset-failed dnf-makecache.service 2>/dev/null || true; }
# openEuler turns on its debug and source lists by default. They are large and not needed.
_dnf() {
  free_dnf
  local mirror=(); mapfile -t mirror < <(mirror_options)
  dnf --disablerepo='*debuginfo*' --disablerepo='*source*' --setopt=retries=20 --setopt=timeout=60 "${mirror[@]}" "$@"
}

# The official openEuler server can take ten minutes just to send the package lists. Its mirrors have the
# same signed packages, so use the fastest one for these installs. The server's own settings stay as they are.
OFFICIAL_MIRROR=https://repo.openeuler.org/
MIRRORS="https://repo.huaweicloud.com/openeuler/ https://mirrors.tuna.tsinghua.edu.cn/openeuler/ https://mirrors.aliyun.com/openeuler/ https://mirrors.ustc.edu.cn/openeuler/ $OFFICIAL_MIRROR"
REPO_DIR=${REPO_DIR:-/etc/yum.repos.d}

official_repos() { # prints "NAME PATH" for each list that comes from the official server
  cat "$REPO_DIR"/*.repo 2>/dev/null | awk -v o="$OFFICIAL_MIRROR" '/^\[/{id=$0; gsub(/[][]/,"",id)}
    /^baseurl=/{u=substr($0,9); if (index(u,o)==1 && id !~ /debuginfo|source/) print id, substr(u,length(o)+1)}'
}
rank_mirrors() { # PATH; prints the mirrors that answer, fastest first
  local file m
  file=$(curl -fsSL -m 20 "${OFFICIAL_MIRROR}$1repodata/repomd.xml" | grep -oE 'repodata/[^"]*-primary\.xml[^"]*' | head -1) || true
  [ -n "$file" ] || return 0
  for m in $MIRRORS; do
    { curl -sL -m 8 -r 0-7999999 -o /dev/null -w "%{http_code} %{speed_download} $m\n" "$m$1$file" || true; } &
  done | awk '($1==200 || $1==206) && $2>0{print int($2), $3}' | sort -rn | cut -d' ' -f2
}
mirror_options() { # prints dnf options, one per line
  local repos saved=$EDEN_STATE_DIR/mirrors list id path m urls
  repos=$(official_repos | sed "s/\$basearch/$(uname -m)/"); [ -n "$repos" ] || return 0
  if [ -z "$(find "$saved" -mmin -720 2>/dev/null)" ]; then
    list=$(rank_mirrors "$(awk '$1=="everything"{p=$2} END{print p ? p : $2}' <<<"$repos")")
    [ -n "$list" ] || return 0
    mkdir -p "$EDEN_STATE_DIR"; chmod 700 "$EDEN_STATE_DIR"; echo "$list" > "$saved"
    info "Fastest openEuler mirror: $(head -1 "$saved")" >&2
  fi
  while read -r id path; do
    urls=''; while read -r m; do urls+="${urls:+,}$m$path"; done < "$saved"
    # dnf goes to the next address if one fails
    printf '%s\n' "--setopt=$id.metalink=" "--setopt=$id.baseurl=$urls"
  done <<<"$repos"
}
# Wait for automatic updates to finish instead of failing, and never open a dialog
_apt() { DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get -o DPkg::Lock::Timeout=600 -o Acquire::Retries=3 "$@"; }

pkg_version() { # NAME; prints the installed version, or nothing
  case $OS_FAMILY in
    rhel) if rpm -q "$1" >/dev/null 2>&1; then rpm -q --qf '%{VERSION}\n' "$1" | tail -1; fi;;
    # Status is "ii" (installed) or "hi" (held). Drop the epoch and packaging suffix.
    debian) { dpkg-query -W -f='${db:Status-Abbrev} ${Version}' "$1" 2>/dev/null || true; } | sed -nE 's/^[ih]i +([0-9]+:)?([^-]*).*/\2/p';;
  esac
}

pkg_tools() {
  case $OS_FAMILY in
    rhel) _dnf install -y -q dnf-plugins-core jq python3 tar iproute iputils openssl conntrack-tools;;
    debian) _apt update -q; _apt install -y -q ca-certificates curl gnupg jq python3 tar iproute2 iptables iputils-arping openssl conntrack;;
  esac
}

# Full apt version for a plain one, such as 2.2.4 -> 2.2.4-1~ubuntu.24.04~noble
_apt_version() { # NAME VERSION
  apt-cache madison "$1" | awk -v v="$2" '{x=$3; sub(/^[0-9]+:/,"",x); if (index(x, v "-")==1 && !f) {print $3; f=1}}'
}
_apt_install_pinned() { # VERSION NAME...
  local v=$1 n full args=(); shift
  for n in "$@"; do
    full=$(_apt_version "$n" "$v"); [ -n "$full" ] || die "$n $v is not available for $OS_NAME."
    args+=("$n=$full")
  done
  _apt install -y --allow-downgrades --allow-change-held-packages "${args[@]}"
  apt-mark hold "$@" >/dev/null
}
_apt_repo() { # NAME KEY_URL "URL SUITE COMPONENT"
  local key; install -d -m 0755 /etc/apt/keyrings; key=$(mktemp)
  fetch -o "$key" "$2"
  gpg --dearmor --yes -o "/etc/apt/keyrings/eden-$1.gpg" "$key"; rm -f "$key"
  chmod 0644 "/etc/apt/keyrings/eden-$1.gpg"
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/eden-$1.gpg] $3" > "/etc/apt/sources.list.d/eden-$1.list"
  _apt update -q
}

docker_repo_present() {
  case $OS_FAMILY in
    rhel) [ -f /etc/yum.repos.d/docker-ce.repo ];;
    debian) grep -rqs --exclude='eden-*' download.docker.com /etc/apt/sources.list /etc/apt/sources.list.d;;
  esac
}
# The distribution's own containerd cannot sit beside containerd.io
containerd_conflict() {
  local n
  for n in containerd docker.io docker-engine; do
    if [ -n "$(pkg_version "$n")" ]; then echo "$n"; return 0; fi
  done
  return 1
}

install_containerd() { # VERSION
  local f=/etc/yum.repos.d/docker-ce.repo
  case $OS_FAMILY in
    rhel)
      docker_repo_present || fetch -o $f https://download.docker.com/linux/centos/docker-ce.repo
      # openEuler reports its own release number, so use the EL9 packages
      sed -i 's/\$releasever/9/g' $f
      _dnf install -y "containerd.io-$1" --disableexcludes=docker-ce-stable;;
    debian)
      docker_repo_present || _apt_repo docker "https://download.docker.com/linux/$OS_ID/gpg" "https://download.docker.com/linux/$OS_ID $OS_CODENAME stable"
      _apt_install_pinned "$1" containerd.io;;
  esac
}
# Stop a routine system update from changing containerd
hold_containerd() {
  local f=/etc/yum.repos.d/docker-ce.repo
  case $OS_FAMILY in
    rhel) if [ -f $f ] && ! grep -q '^exclude=containerd.io' $f; then sed -i '/^\[docker-ce-stable\]$/a exclude=containerd.io' $f; fi;;
    debian) apt-mark hold containerd.io >/dev/null;;
  esac
}

install_kubernetes_packages() { # VERSION
  local url=https://pkgs.k8s.io/core:/stable:/v${1%.*}
  case $OS_FAMILY in
    rhel)
      cat > /etc/yum.repos.d/kubernetes.repo <<R
[kubernetes]
name=Kubernetes
baseurl=$url/rpm/
enabled=1
gpgcheck=1
gpgkey=$url/rpm/repodata/repomd.xml.key
exclude=kubelet kubeadm kubectl cri-tools kubernetes-cni
R
      _dnf install -y "kubelet-$1" "kubeadm-$1" "kubectl-$1" --disableexcludes=kubernetes;;
    debian)
      _apt_repo kubernetes "$url/deb/Release.key" "$url/deb/ /"
      _apt_install_pinned "$1" kubelet kubeadm kubectl;;
  esac
  copy_cni_plugins
}
# openEuler and RHEL can install the standard network plugins from their own package, in a folder containerd
# does not look in. Cilium brings its own, but Flannel, Calico and others need them.
copy_cni_plugins() {
  local f
  mkdir -p /opt/cni/bin
  for f in /usr/libexec/cni/*; do
    if [ -f "$f" ] && [ -x "$f" ] && [ ! -e "/opt/cni/bin/${f##*/}" ]; then cp "$f" /opt/cni/bin/; fi
  done
}

remove_kubernetes_packages() {
  local f
  for f in /usr/libexec/cni/*; do if cmp -s "$f" "/opt/cni/bin/${f##*/}"; then rm -f "/opt/cni/bin/${f##*/}"; fi; done
  case $OS_FAMILY in
    rhel) free_dnf; dnf remove -y --disableexcludes=all kubelet kubeadm kubectl || true; rm -f /etc/yum.repos.d/kubernetes.repo;;
    debian)
      apt-mark unhold kubelet kubeadm kubectl >/dev/null 2>&1 || true
      _apt purge -y kubelet kubeadm kubectl kubernetes-cni cri-tools || true
      rm -f /etc/apt/sources.list.d/eden-kubernetes.list /etc/apt/keyrings/eden-kubernetes.gpg;;
  esac
}
remove_containerd_package() { # present|absent: was the Docker repository here first?
  case $OS_FAMILY in
    rhel) free_dnf; dnf remove -y --disableexcludes=all containerd.io || true
          if [ "$1" = absent ]; then rm -f /etc/yum.repos.d/docker-ce.repo; fi;;
    debian) apt-mark unhold containerd.io >/dev/null 2>&1 || true; _apt purge -y containerd.io || true
            rm -f /etc/apt/sources.list.d/eden-docker.list /etc/apt/keyrings/eden-docker.gpg;;
  esac
}

# Add the kernel option for cgroup v2. Takes effect after a reboot.
enable_cgroup_v2() {
  local opt=systemd.unified_cgroup_hierarchy=1
  if command -v grubby >/dev/null; then
    grubby --update-kernel=ALL --args="$opt"
    # On servers that start without UEFI, grubby can change the UEFI menu instead of the one in use
    if [ ! -d /sys/firmware/efi ] && [ -f /boot/grub2/grub.cfg ]; then
      sed -i -E "/^[[:space:]]*linux(16)?[[:space:]]/{/$opt/! s/[[:space:]]*\$/ $opt/}" /boot/grub2/grub.cfg
    fi
    # For kernels installed later
    if [ -f /etc/default/grub ] && ! grep -q "$opt" /etc/default/grub; then sed -i -E "s/^(GRUB_CMDLINE_LINUX=\"[^\"]*)\"/\1 $opt\"/" /etc/default/grub; fi
  elif command -v update-grub >/dev/null; then
    mkdir -p /etc/default/grub.d
    echo "GRUB_CMDLINE_LINUX=\"\$GRUB_CMDLINE_LINUX $opt\"" > /etc/default/grub.d/99-eden-cgroup.cfg
    update-grub
  else return 1; fi
}

# firewalld or ufw, whichever is on. Prints its name.
active_firewall() {
  if systemctl is-active --quiet firewalld 2>/dev/null; then echo firewalld
  elif command -v ufw >/dev/null && LC_ALL=C ufw status 2>/dev/null | grep '^Status: active' >/dev/null; then echo ufw; fi
}
