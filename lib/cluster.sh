# shellcheck shell=bash
# What this cluster looks like. Reads only, and works on clusters these scripts did not make.

K3S_CONFIGS="/etc/rancher/k3s/k3s.yaml /etc/rancher/rke2/rke2.yaml"

# The network plugin: cilium, calico, flannel ... or "unknown", or nothing if there is none yet
cluster_cni() {
  local names
  names=$(kubectl get ds -A -o json | jq -r '.items[].metadata.name')
  case $'\n'$names$'\n' in
    *$'\ncilium\n'*) echo cilium;;
    *$'\ncanal\n'*|*$'\nrke2-canal\n'*) echo canal;;
    *$'\ncalico-node\n'*) echo calico;;
    *$'\nkube-flannel'*) echo flannel;;
    *$'\nweave-net\n'*) echo weave;;
    *$'\nantrea-agent\n'*) echo antrea;;
    *$'\nkube-ovn-cni\n'*) echo kube-ovn;;
    *$'\nkube-router\n'*) echo kube-router;;
    *$'\naws-node\n'*) echo aws-vpc;;
    *) # Nodes only become ready once a plugin is set up. On a cluster these scripts made, that can also be a file
       # left from a cluster this server was in before, so there a pod must really have an address.
      if [ "$(kubectl get nodes -o json | jq '[.items[]|select(any(.status.conditions[]?; .type=="Ready" and .status=="True"))]|length')" -gt 0 ]; then
        if [ ! -f "$EDEN_STATE_DIR/original.env" ] || [ "$(kubectl get pods -A -o json | jq '[.items[]|select((.spec.hostNetwork|not) and .status.podIP)]|length')" -gt 0 ]; then echo unknown; fi
      fi;;
  esac
}
_kubeadm() { # KEY such as podSubnet
  kubectl -n kube-system get cm kubeadm-config --ignore-not-found -o json 2>/dev/null | jq -r '.data.ClusterConfiguration // empty' \
    | sed -nE "s/^ *$1: *\"?([^\" ]+)\"?.*/\1/p" | tr ',' '\n'
}
_v4() { grep -E '^[0-9.]+/[0-9]+$' || true; }

# Pod networks, one per line. The plugin decides them, and kubeadm's own setting can be out of date.
cluster_pod_cidrs() {
  local found='' cm ips ip c in
  case ${CNI:-$(cluster_cni)} in
    cilium)
      cm=$(kubectl -n kube-system get cm cilium-config -o json 2>/dev/null) || cm='{}'
      case $(jq -r '.data.ipam // empty' <<<"$cm") in cluster-pool*) found=$(jq -r '.data["cluster-pool-ipv4-cidr"] // empty' <<<"$cm" | tr ', ' '\n\n' | _v4);; esac;;
    calico|canal) found=$(kubectl get ippools.crd.projectcalico.org -o json 2>/dev/null | jq -r '.items[]|select(.spec.disabled!=true).spec.cidr' | _v4) || found='';;
    flannel) found=$(kubectl get cm -A -o json | jq -r '.items[]|select(.metadata.name=="kube-flannel-cfg").data["net-conf.json"]|fromjson.Network' 2>/dev/null | _v4) || found='';;
  esac
  [ -n "$found" ] || found=$(_kubeadm podSubnet | _v4)
  [ -n "$found" ] || found=$(kubectl get nodes -o json | jq -r '.items[].spec.podCIDR // empty' | _v4)
  # Trust the pods over any setting: add the network of a pod that sits outside what was found
  ips=$(kubectl get pods -A -o json | jq -r '.items[]|select(.spec.hostNetwork!=true)|.status.podIP // empty' | grep -v : | sort -u) || ips=''
  for ip in $ips; do
    in=0; for c in $found; do if cidrs_overlap "$ip/32" "$c"; then in=1; fi; done
    if [ "$in" = 0 ]; then found+=$'\n'${ip%.*}.0/24; fi
  done
  grep . <<<"$found" | sort -u || true
}
cluster_service_cidrs() {
  local found
  found=$(kubectl get servicecidrs.networking.k8s.io -o json 2>/dev/null | jq -r '.items[].spec.cidrs[]?' | _v4) || found=''
  [ -n "$found" ] || found=$(_kubeadm serviceSubnet | _v4)
  [ -n "$found" ] || found=$(_apiserver_flag service-cluster-ip-range | tr ',' '\n' | _v4)
  sort -u <<<"$found"
}
cluster_node_ips() { kubectl get nodes -o json | jq -r '.items[].status.addresses[]|select(.type=="InternalIP" and (.address|contains(":")|not)).address'; }
_apiserver_flag() { # FLAG
  kubectl -n kube-system get pods -o json 2>/dev/null | jq -r --arg f "--$1=" \
    '[.items[]|select(.metadata.name|startswith("kube-apiserver"))|.spec.containers[]?|(.command//[])[],(.args//[])[]|select(startswith($f))][0] // empty|ltrimstr($f)'
}
# First and last port Kubernetes hands out to services
cluster_nodeports() {
  local r; r=$(_apiserver_flag service-node-port-range) || r=''
  if [[ "$r" =~ ^([0-9]+)-([0-9]+)$ ]]; then echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"; else echo "30000 32767"; fi
}

# KubeVirt must be installed AND answering. Prints what is wrong and returns 1 otherwise.
kubevirt_problem() {
  local j down
  j=$(kubectl -n kubevirt get kubevirt kubevirt -o json 2>/dev/null) || j=''
  if [ -z "$j" ]; then echo "it is not installed"; return 1; fi
  if [ "$(jq -r '.status.phase // ""' <<<"$j")" != Deployed ]; then echo "it is still being installed"; return 1; fi
  if [ "$(jq -r '[.status.conditions[]?|select(.type=="Available").status][0] // "True"' <<<"$j")" = True ]; then return 0; fi
  down=$(kubectl -n kubevirt get pods -o json 2>/dev/null | jq -r '[.items[]|select(.status.phase!="Succeeded")|select(any(.status.containerStatuses[]?; .ready|not)).metadata.name]|join(" ")') || down=''
  echo "its parts are not running (${down:-see: kubectl -n kubevirt get pods})"; return 1
}
# need_kubevirt [SECONDS]: wait that long for it, then stop and say why
need_kubevirt() {
  local end=$((SECONDS + ${1:-0})) why
  while ! why=$(kubevirt_problem); do
    if [ "$SECONDS" -ge "$end" ]; then
      die "KubeVirt is not ready: $why.
       If it is not installed, run: install/04-install-kubevirt.sh
       If its parts keep restarting, a firewall is the usual cause: network/open-firewall.sh --check"
    fi
    sleep "${EDEN_POLL:-5}"
  done
}
