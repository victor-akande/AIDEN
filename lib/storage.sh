# shellcheck shell=bash
# Where the Windows image, its downloads and the seats' disks go. Needs lib/common.sh.
# Kubernetes keeps them in /var/lib/containerd and /var/lib/kubelet. On another disk, those two folders
# are mounted from there, so every program still finds them in the usual place.

STORAGE_MIN_GIB=80
STORAGE_MARK=x-eden.storage      # marks our lines in /etc/fstab; mount ignores it

_near() { local d=$1; while [ ! -d "$d" ]; do d=$(dirname "$d"); done; echo "$d"; }
free_gib() { echo $(( $(df -Pk "$(_near "$1")" | awk 'NR==2{print $4}') / 1048576 )); }   # PATH
mount_of() { df -P "$(_near "$1")" | awk 'NR==2{print $6}'; }                              # PATH
# Disks that can hold images, most free space first, as: FREE_GIB MOUNTPOINT
storage_disks() {
  local free kind dir
  df -lPkT 2>/dev/null | awk 'NR>1 && $2 ~ /^(ext4|xfs|btrfs)$/ && $7 !~ /^\/(boot|var\/lib\/(containerd|kubelet))/ {print int($5/1048576), $2, $7}' \
    | sort -rn | while read -r free kind dir; do
      # Old XFS disks cannot hold container images
      if [ "$kind" = xfs ] && command -v xfs_info >/dev/null && xfs_info "$dir" 2>/dev/null | grep -q 'ftype=0'; then continue; fi
      echo "$free $dir"
    done
}
storage_empty() { [ ! -d "$1" ] || [ -z "$(find "$1" -mindepth 1 -maxdepth 1 ! -name eden-download ! -name lost+found -print -quit)" ]; }
valid_storage() {
  if [[ "$1" != /* ]] || [[ "$1" =~ [[:space:]\'\"\\] ]] || [ ! -d "$1" ]; then warn "'$1' is not a folder on this server."; return 1; fi
  if ! grep -qE "^[0-9]+ $(mount_of "$1")\$" <<<"$(storage_disks)"; then warn "$1 is not on a local ext4, xfs or btrfs disk."; return 1; fi
  if [ "$(free_gib "$1")" -lt "$STORAGE_MIN_GIB" ]; then warn "$1 has only $(free_gib "$1") GiB free. At least $STORAGE_MIN_GIB GiB is needed."; return 1; fi
}
# Asks where to keep everything. Sets STORAGE to a folder, or to nothing for the usual place.
choose_storage() { # [ANSWER]
  local disks now best answer=${1:-} free dir
  # shellcheck disable=SC2034
  STORAGE=''
  now=$(mount_of /var/lib/containerd)
  if mountpoint -q /var/lib/containerd || ! storage_empty /var/lib/containerd || ! storage_empty /var/lib/kubelet; then
    [ -z "$answer" ] || warn "/var/lib/containerd or /var/lib/kubelet is already in use, so --storage was ignored. To move it, see: ./check-cluster.sh"
    return 0
  fi
  disks=$(storage_disks); best=$(head -1 <<<"$disks" | cut -d' ' -f2-)
  if [ -z "$answer" ]; then
    if [ -z "$best" ] || [ "$(wc -l <<<"$disks")" -lt 2 ]; then return 0; fi
    step "Where to keep the Windows image and the seats' disks"
    while read -r free dir; do echo "    $dir  $free GiB free$([ "$dir" != "$best" ] || echo '  (recommended)')"; done <<<"$disks"
    ask answer "Folder or disk" "$best" valid_storage
  elif [ -d "$answer" ] && [ "$(mount_of "$answer")" = "$now" ]; then return 0
  else valid_storage "$answer" || die "Choose another place for --storage."; fi
  answer=${answer%/}
  # shellcheck disable=SC2034
  if [ "$(mount_of "${answer:-/}")" != "$now" ]; then STORAGE=${answer%/eden}/eden; fi
}
# Mount the two folders from STORAGE, now and at every start
storage_use() { # STORAGE
  local n
  for n in containerd kubelet; do
    if mountpoint -q "/var/lib/$n"; then continue; fi
    mkdir -p "$1/$n" "/var/lib/$n"
    if ! grep -qE "[[:space:]]/var/lib/$n[[:space:]]" /etc/fstab; then
      [ -z "$(tail -c1 /etc/fstab)" ] || echo >> /etc/fstab
      echo "$1/$n /var/lib/$n none bind,x-systemd.requires-mounts-for=$1,$STORAGE_MARK 0 0" >> /etc/fstab
    fi
    mount "/var/lib/$n"
  done
  systemctl daemon-reload
  echo "$1" > "$EDEN_STATE_DIR/storage"
}
storage_release() { # NAME...   undo storage_use for these folders and delete what they hold
  local n s; s=$(cat "$EDEN_STATE_DIR/storage" 2>/dev/null) || return 0
  for n in "$@"; do
    grep -qE "[[:space:]]/var/lib/$n[[:space:]].*$STORAGE_MARK" /etc/fstab || continue
    findmnt -rno TARGET | awk -v d="/var/lib/$n/" 'index($0,d)==1' | sort -r | while read -r m; do umount -l "$m" 2>/dev/null || true; done
    umount "/var/lib/$n" 2>/dev/null || umount -l "/var/lib/$n" 2>/dev/null || true
    if mountpoint -q "/var/lib/$n"; then warn "/var/lib/$n is still in use, so $s/$n was not deleted."; continue; fi
    sed -i "\\#[[:space:]]/var/lib/$n[[:space:]].*$STORAGE_MARK#d" /etc/fstab
    rm -rf "${s:?}/$n"
  done
  systemctl daemon-reload; rmdir "$s" 2>/dev/null || true
}
# How to move a cluster's storage by hand. It has to stop, so no script does it.
storage_move_steps() { # NEW_PLACE
  local s=${1%/}/eden u
  u=$(for u in kubelet docker.socket docker containerd; do if systemctl is-enabled --quiet "$u" 2>/dev/null; then echo "$u"; fi; done | tr '\n' ' ')
  cat <<S
systemctl disable $u&& reboot
mkdir -p $s && cp -ax /var/lib/containerd /var/lib/kubelet $s/
mv /var/lib/containerd /var/lib/containerd.old && mv /var/lib/kubelet /var/lib/kubelet.old && mkdir /var/lib/containerd /var/lib/kubelet
echo '$s/containerd /var/lib/containerd none bind,x-systemd.requires-mounts-for=$s 0 0' >> /etc/fstab
echo '$s/kubelet /var/lib/kubelet none bind,x-systemd.requires-mounts-for=$s 0 0' >> /etc/fstab
systemctl daemon-reload && mount -a && systemctl enable --now $u
S
}
# Where the image download goes: the chosen storage, or else whichever disk has more room
download_dir() {
  local s=${EDEN_STORAGE:-}
  [ -n "$s" ] || s=$(cat "$EDEN_STATE_DIR/storage" 2>/dev/null) || s=''
  if [ -n "$s" ]; then echo "$s/download"
  elif [ -d /var/lib/containerd ] && [ "$(free_gib /var/lib/containerd)" -gt "$(free_gib "$EDEN_STATE_DIR")" ]; then echo /var/lib/containerd/eden-download
  else echo "$EDEN_STATE_DIR/download"; fi
}
