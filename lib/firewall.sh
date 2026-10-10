# shellcheck shell=bash
# Let Kubernetes and Remote Desktop through firewalld or ufw, without turning the firewall off.
# Needs lib/common.sh and lib/os.sh.
#
# firewalld: a zone "eden" trusts the addresses of the servers, pods and services, and a policy "eden-seats"
# lets anyone reach Remote Desktop on pods. Opening the seats' own ports (30001 and up) would do nothing:
# by the time the firewall looks, the traffic is already addressed to port 3389 of a pod.

FW_ZONE=eden FW_POLICY=eden-seats FW_NOTE='EDEN'

# fw_commands NODE_IPS POD_CIDRS SERVICE_CIDRS   prints what is still missing, one command per line
fw_commands() {
  case $(active_firewall) in
    firewalld) _fw_firewalld "$@";;
    ufw) _fw_ufw "$@";;
  esac
}
_fw_firewalld() {
  local r z out='' have src zones='' p new=0
  have=" $(firewall-cmd --permanent --get-zones) "
  for r in $1 $2 $3; do
    src=${r%/32}
    # Someone may already have allowed this range in another zone. A range can only be in one.
    z=$(_fw_zone_of "$src")
    if [ -n "$z" ]; then
      if [ "$(firewall-cmd --permanent --zone="$z" --get-target)" != ACCEPT ]; then
        out+="firewall-cmd --permanent --zone=$z --remove-source=$src"$'\n'; z=''
      elif [ "$(firewall-cmd --get-zone-of-source="$src" 2>/dev/null)" != "$z" ]; then new=1; fi
    fi
    if [ -z "$z" ]; then
      z=$FW_ZONE
      if [[ "$have" != *" $z "* ]]; then
        out+="firewall-cmd --permanent --new-zone=$z"$'\n'"firewall-cmd --permanent --zone=$z --set-target=ACCEPT"$'\n'; have+="$z "
      fi
      out+="firewall-cmd --permanent --zone=$z --add-source=$src"$'\n'
    fi
    for p in $2; do if [ "$p" = "$r" ] && [[ " $zones " != *" $z "* ]]; then zones+=" $z"; fi; done
  done
  # From the LAN to Remote Desktop on a pod
  p="firewall-cmd --permanent --policy=$FW_POLICY"
  if [[ " $(firewall-cmd --permanent --get-policies) " != *" $FW_POLICY "* ]]; then
    out+="firewall-cmd --permanent --new-policy=$FW_POLICY"$'\n'"$p --add-ingress-zone=ANY"$'\n'"$p --add-port=3389/tcp"$'\n'
    for z in $zones; do out+="$p --add-egress-zone=$z"$'\n'; done
  else
    # The policy may come from another hand, so check each part of it
    $p --query-ingress-zone=ANY >/dev/null 2>&1 || out+="$(for z in $($p --list-ingress-zones); do echo "$p --remove-ingress-zone=$z"; done; echo "$p --add-ingress-zone=ANY")"$'\n'
    $p --query-port=3389/tcp >/dev/null 2>&1 || out+="$p --add-port=3389/tcp"$'\n'
    for z in $zones; do $p --query-egress-zone="$z" >/dev/null 2>&1 || out+="$p --add-egress-zone=$z"$'\n'; done
    [[ " $(firewall-cmd --get-policies) " == *" $FW_POLICY "* ]] || new=1
  fi
  if [ -n "$out" ] || [ "$new" = 1 ]; then printf '%s' "$out"; echo "firewall-cmd --reload"; fi
}
_fw_zone_of() { # SOURCE -> the zone it is permanently in, or nothing
  firewall-cmd --permanent --list-all-zones | awk -v s="$1" '/^[^ ]/{z=$1} $1=="sources:"{for(i=2;i<=NF;i++) if($i==s){print z; exit}}'
}
_fw_ufw() {
  local r rules
  rules=$(LC_ALL=C ufw show added)
  _ufw_need() { grep -qF -- "$1" <<<"$rules" || echo "$1 comment '$FW_NOTE'"; }
  for r in $1 $2 $3; do _ufw_need "ufw allow from ${r%/32}"; done
  for r in $2; do
    _ufw_need "ufw route allow from $r"
    _ufw_need "ufw route allow to $r port 3389 proto tcp"
  done
}
# Run the commands printed by fw_commands
fw_apply() { # COMMANDS
  local c
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    if ! bash -c "$c" >/dev/null; then warn "This firewall command failed: $c"; return 1; fi
  done <<<"$1"
}
# Stop trusting a server that left the cluster, if these scripts allowed it
fw_forget() { # ADDRESS
  case $(active_firewall) in
    firewalld)
      if [ "$(_fw_zone_of "$1")" = "$FW_ZONE" ]; then
        firewall-cmd --permanent --zone=$FW_ZONE --remove-source="$1" >/dev/null && firewall-cmd --reload >/dev/null
      fi;;
    ufw) if LC_ALL=C ufw show added | grep -qxF "ufw allow from $1 comment '$FW_NOTE'"; then ufw delete allow from "$1" >/dev/null </dev/null; fi;;
  esac
}
# Take out only what these scripts added
fw_remove() {
  local r
  if command -v firewall-cmd >/dev/null && systemctl is-active --quiet firewalld; then
    if [[ " $(firewall-cmd --permanent --get-policies) " == *" $FW_POLICY "* ]]; then firewall-cmd --permanent --delete-policy=$FW_POLICY >/dev/null; r=1; fi
    if [[ " $(firewall-cmd --permanent --get-zones) " == *" $FW_ZONE "* ]]; then firewall-cmd --permanent --delete-zone=$FW_ZONE >/dev/null; r=1; fi
    [ -z "${r:-}" ] || firewall-cmd --reload >/dev/null
  elif [ "$(active_firewall)" = ufw ]; then
    # ufw deletes by the rule itself
    LC_ALL=C ufw show added | sed -n "s/^ufw \(.*\) comment '$FW_NOTE'$/\1/p" | while read -r r; do
      if [[ "$r" == route\ * ]]; then r="route delete ${r#route }"; else r="delete $r"; fi
      # shellcheck disable=SC2086
      ufw $r >/dev/null </dev/null || true
    done
  fi
}
