# shellcheck shell=bash
# Helpers for the Cilium LAN address pool.

# l2_parse SPEC   SPEC is START-END, a CIDR block, or a single address.
# Sets L2_FIRST and L2_LAST (usable range, as integers) and L2_BLOCK (YAML).
l2_parse() {
  local spec=${1// /} a b lo hi p
  if [[ "$spec" == */* ]]; then
    if ! valid_cidr "$spec"; then warn "'$1' is not a valid block. Example: 10.1.1.32/27"; return 1; fi
    p=$((10#${spec#*/})); read -r lo hi <<<"$(cidr_bounds "$spec")"
    if [ "$p" -lt 20 ]; then warn "/$p is too large. Use /20 or smaller."; return 1; fi
    if [ "$(int2ip "$lo")" != "${spec%/*}" ]; then warn "Using the whole block $(int2ip "$lo")/$p that contains ${spec%/*}."; fi
    L2_BLOCK="  - cidr: $(int2ip "$lo")/$p"
    # Cilium leaves out a block's first and last address (allowFirstLastIPs: "No")
    if [ "$p" -le 30 ]; then lo=$((lo+1)); hi=$((hi-1)); fi
    L2_FIRST=$lo L2_LAST=$hi
  else
    a=${spec%%-*}; b=${spec#*-}
    if ! valid_ip "$a" || ! valid_ip "$b"; then warn "'$1' is not valid. Use START-END, for example 10.1.1.12-10.1.1.17"; return 1; fi
    L2_FIRST=$(ip2int "$a"); L2_LAST=$(ip2int "$b")
    if [ "$L2_FIRST" -gt "$L2_LAST" ]; then warn "The first address is higher than the last."; return 1; fi
    if [ $((L2_LAST - L2_FIRST)) -ge 4096 ]; then warn "That range is too large (4096 addresses at most)."; return 1; fi
    # shellcheck disable=SC2034
    L2_BLOCK="  - start: $a"$'\n'"    stop: $b"
  fi
}

# Every enabled pool as: NAME FIRST LAST LABEL   (usable range; LABEL is "ours" or "other")
l2_pools() {
  local name kind a b first label lo hi
  while read -r name label first kind a b; do
    [ -n "$name" ] || continue
    if [ "$kind" = cidr ]; then
      read -r lo hi <<<"$(cidr_bounds "$a")"
      if [ "$first" = No ] && [ "${a#*/}" -le 30 ]; then lo=$((lo+1)); hi=$((hi-1)); fi
    else lo=$(ip2int "$a"); hi=$(ip2int "$b"); fi
    echo "$name $lo $hi $label"
  done < <(kubectl get ciliumloadbalancerippools.cilium.io -o json 2>/dev/null | jq -r \
    --arg k "$L2_LABEL_KEY" --arg v "$L2_LABEL_VALUE" '
    .items[] | select(.spec.disabled != true) | . as $p
    | (if .spec.serviceSelector == null or .spec.serviceSelector == {} or .spec.serviceSelector.matchLabels[$k] == $v then "ours" else "other" end) as $l
    | .spec.blocks[]
    | [$p.metadata.name, $l, ($p.spec.allowFirstLastIPs // "No")] +
      (if .cidr then ["cidr", (.cidr|if contains("/") then . else .+"/32" end), "-"] else ["range", .start, (.stop // .start)] end)
    | join(" ")')
}

# LAN addresses held or requested by services, as: IP NAMESPACE/NAME
l2_used_ips() {
  kubectl get svc -A -o json | jq -r '
    .items[] | select(.spec.type=="LoadBalancer") | "\(.metadata.namespace)/\(.metadata.name)" as $n
    | ([.status.loadBalancer.ingress[]?.ip] + ((.metadata.annotations["lbipam.cilium.io/ips"] // "")|split(",")))
    | map(select(. != "" and . != null)) | unique[] | "\(.) \($n)"'
}

l2_enabled() {
  [ "$(kubectl -n kube-system get cm cilium-config -o json 2>/dev/null | jq -r '.data["enable-l2-announcements"] // "false"')" = true ]
}

l2_iface_regex() { echo "^${1//./\\.}\$"; }
# Every LAN interface seats' addresses are announced on: this server's, plus the ones noted for workers
l2_interfaces() { # iface of this server
  { echo "$1"; kubectl get nodes -o json | jq -r '.items[].metadata.annotations["eden/interface"] // empty'; } | sort -u
}
# Announce on a new worker's interface too, when L2 is in use
l2_add_interface() { # iface
  local re have
  re=$(l2_iface_regex "$1")
  have=$(kubectl get ciliuml2announcementpolicies.cilium.io -o json 2>/dev/null | jq -c --arg n "$L2_POLICY_NAME" '[.items[]|select(.metadata.name==$n)][0].spec.interfaces // empty') || have=''
  [ -n "$have" ] || return 0
  if jq -e --arg r "$re" 'index($r)' <<<"$have" >/dev/null; then return 0; fi
  kubectl patch ciliuml2announcementpolicies.cilium.io "$L2_POLICY_NAME" --type=merge \
    -p "$(jq -c --arg r "$re" '{spec:{interfaces:(.+[$r])}}' <<<"$have")" >/dev/null
  info "Seat addresses are now also announced on $1"
}

# Print the addresses on stdin that something on the LAN already answers for
l2_scan_in_use() { # iface
  xargs -r -P 32 -I{} sh -c 'arping -D -q -c 2 -w 3 -I "$1" "$2" >/dev/null 2>&1; [ $? -eq 1 ] && echo "$2"; true' _ "$1" {}
}
