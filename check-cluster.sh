#!/bin/bash
# Look at an existing Kubernetes cluster and say what it needs before it can run seats.
# Prints the commands to run. Changes nothing.
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$HERE/lib/common.sh"
source "$HERE/lib/os.sh"
source "$HERE/lib/l2.sh"
source "$HERE/lib/lab.sh"
source "$HERE/lib/cluster.sh"
source "$HERE/lib/firewall.sh"
source "$HERE/lib/storage.sh"
source "$HERE/lib/workers.sh"
case ${1:-} in '') ;; -h|--help) echo "Usage: ./check-cluster.sh     (changes nothing)"; exit 0;; *) die "Unknown option: $1";; esac
need_root; use_cluster; need_cmds ip df awk

# must = seats cannot run without it; advice = they can
must=() advice=()
must()   { echo "${_R}    FIX${_N}  $1"; must+=("$1" "$2"); }
advise() { warn "$1" 2>&1; advice+=("$1" "$2"); }
nodes=$(kubectl get nodes -o json); os_detect || true
me=$(local_node); main=$(node_ip)

step "Kubernetes"
version=$(kubectl version -o json | jq -r .serverVersion.gitVersion)
ok "$version, $(jq '.items|length' <<<"$nodes") server(s): $(jq -r '[.items[].metadata.name]|join(", ")' <<<"$nodes")"
if [ "$(version_cmp "${version%%+*}" "$K8S_VERSION")" = 1 ]; then advise "Kubernetes $version is newer than the tested $K8S_VERSION" "Check that KubeVirt $KUBEVIRT_VERSION supports it: https://github.com/kubevirt/kubevirt/blob/main/docs/kubernetes-support.md"; fi
down=$(jq -r '[.items[]|select(all(.status.conditions[]?; .type!="Ready" or .status!="True")).metadata.name]|join(" ")' <<<"$nodes")
[ -z "$down" ] || must "Not ready: $down" "kubectl describe node ${down%% *}"
full=$(jq -r '[.items[]|select(any(.status.conditions[]?; .type=="DiskPressure" and .status=="True")).metadata.name]|join(" ")' <<<"$nodes")
[ -z "$full" ] || must "Short of disk space, so no seat can start: $full" "df -h     # then free space on that server"
if jq -e '[.items[]|select((.status.nodeInfo.architecture//"amd64")!="amd64")]|length>0' <<<"$nodes" >/dev/null; then info "Servers that are not Intel or AMD are left out: the Windows image cannot run on them."; fi
[ -n "$me" ] || must "This is not one of the cluster's servers" "# Run it on $main"
runtime=$(jq -r --arg n "$me" '[.items[]|select(.metadata.name==$n)][0].status.nodeInfo.containerRuntimeVersion // "unknown"' <<<"$nodes")
if [[ "$runtime" == containerd:* ]] && [ -S /run/containerd/containerd.sock ] && command -v ctr >/dev/null; then ok "Containers: $runtime"
else must "Containers run on $runtime, set up in a way these scripts cannot store the image in (K3s, RKE2 and CRI-O are not supported yet)" "# Use a cluster made with kubeadm and containerd"; fi
end=$(openssl x509 -enddate -noout -in /etc/kubernetes/pki/apiserver.crt 2>/dev/null | cut -d= -f2) || end=''
if [ -n "$end" ]; then
  days=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
  if [ "$days" -lt 30 ]; then advise "Kubernetes' certificates expire in $days days. After that, nothing can be managed." "kubeadm certs renew all     # then restart the control plane, or upgrade Kubernetes"
  else ok "Certificates are valid for $days more days. Upgrading Kubernetes renews them, or: kubeadm certs renew all"; fi
fi

step "Network"
CNI=$(cluster_cni); pods=$(cluster_pod_cidrs); services=$(cluster_service_cidrs); ips=$(cluster_node_ips)
read -r pmin pmax <<<"$(cluster_nodeports)"
if [ -z "$CNI" ]; then must "No network plugin is installed" "install/03-install-cilium.sh"
elif [ "$CNI" = cilium ]; then
  if l2_enabled; then ok "Cilium. Seats can use the server's address (nodeport) or their own LAN address (l2)"
  else ok "Cilium. Seats can use the server's address (nodeport)"; advice+=("Only if you want LAN addresses for seats (l2)" "install/03-install-cilium.sh"); fi
else
  ok "Network plugin: $CNI. Seats use the server's address, with one port each (nodeport)"
  info "LAN addresses for seats (l2) are not available: they need Cilium. Everything else works. Do not change the plugin of a running cluster for this."
fi
info "Servers:   $(echo $ips)"
info "Pods:      $(echo ${pods:-unknown})"
info "Services:  $(echo ${services:-unknown})"
info "Ports for seats: $pmin to $pmax"
set_for=$(_kubeadm podSubnet | _v4 | tr '\n' ' ')
if [ -n "$set_for" ] && [ -n "$pods" ]; then
  for c in $set_for; do hit=0; for p in $pods; do if cidrs_overlap "$c" "$p"; then hit=1; fi; done
    [ "$hit" = 1 ] || info "Kubernetes' own settings still say $c for pods, but they really use $(echo $pods). The real one counts."; done
fi
dns=$(kubectl -n kube-system get pods -l k8s-app=kube-dns -o json | jq '[.items[]|select(any(.status.conditions[]?; .type=="Ready" and .status=="True"))]|length')
if [ "$dns" -gt 0 ]; then ok "Cluster DNS answers"; else must "Cluster DNS is not ready. A firewall that blocks pods is the usual cause." "kubectl -n kube-system get pods -l k8s-app=kube-dns"; fi

step "Firewall"
fw=$(active_firewall)
if [ -z "$fw" ]; then
  ok "No firewall is on"
  if systemctl is-enabled --quiet firewalld 2>/dev/null; then advise "firewalld is off now, but starts at the next boot and would then block the cluster" "systemctl start firewalld && network/open-firewall.sh"; fi
elif [ -z "$pods" ]; then info "$fw is on. Check again once the network plugin works."
else
  todo=$(fw_commands "$ips" "$pods" "$services")
  if [ -z "$todo" ]; then ok "$fw is on, and lets the cluster and Remote Desktop through"
  else
    must "$fw blocks parts of the cluster, or students" "network/open-firewall.sh     # shows the rules and asks first"; sed 's/^/          /' <<<"$todo"
    # First, because it can cause the other problems
    n=${#must[@]}; must=("${must[@]:n-2}" "${must[@]:0:n-2}")
  fi
fi
[ "$(jq '.items|length' <<<"$nodes")" -lt 2 ] || info "Only this server's firewall was checked. cluster/add-worker.sh ADDRESS checks another one."

step "Storage"
echo "    Disks: $(storage_disks | awk '{printf "%s%s (%s GiB free)", (NR>1?", ":""), $2, $1}')"
have=$(local_image_id "$LAB_IMAGE" 2>/dev/null) || have=''
small=''
for d in containerd kubelet; do
  [ -d "/var/lib/$d" ] || continue
  free=$(free_gib "/var/lib/$d"); what=$([ $d = containerd ] && echo "Images" || echo "Seats' disks")
  if [ "$free" -ge "$STORAGE_MIN_GIB" ]; then ok "$what (/var/lib/$d): $free GiB free"
  else warn "$what (/var/lib/$d): only $free GiB free. $STORAGE_MIN_GIB GiB is recommended."; small=1; fi
done
if [ -n "$small" ]; then
  better=$(storage_disks | awk -v m="$STORAGE_MIN_GIB" '$1>=m{print $2; exit}')
  title="Too little room for the Windows image and the seats' disks"
  if [ -n "$better" ]; then
    title+=". $better has enough"
    how="# This stops the cluster and restarts the server, so do it when nobody works."$'\n'"$(storage_move_steps "$better")"$'\n'"# When everything works again: rm -rf /var/lib/containerd.old /var/lib/kubelet.old"
  else how="# Free up space, or add a disk"; fi
  # With the image already here, seats can run for now
  if [ -z "$have" ]; then must+=("$title" "$how"); else advice+=("$title" "$how"); fi
fi
info "The image download goes to $(download_dir)"
root=$(free_gib /); if [ "$root" -lt 10 ]; then advise "The system disk has only $root GiB free" "du -xh -d2 / 2>/dev/null | sort -h | tail -20     # find what fills it"; fi

step "Room for seats"
if [ -e /dev/kvm ]; then
  ok "Hardware virtualization"
  case $(cat /sys/module/kvm_intel/parameters/nested /sys/module/kvm_amd/parameters/nested 2>/dev/null | head -1 || true) in
    Y|1) ok "Nested virtualization (needed by eNSP)";;
    *) must "Nested virtualization is off, so eNSP devices cannot start" "echo 'options $([ -d /sys/module/kvm_amd ] && echo kvm_amd || echo kvm_intel) nested=1' > /etc/modprobe.d/kvm.conf && reboot";;
  esac
else must "This server has no hardware virtualization (/dev/kvm)" "# Turn on VT-x or AMD-V in the BIOS, or in the settings of the virtual machine it runs on"; fi
while read -r n key; do
  [ -n "$n" ] || continue
  case $key in
    node-role.kubernetes.io/control-plane|node-role.kubernetes.io/master)
      if [ "$n" = "$me" ] && [ "$(jq '.items|length' <<<"$nodes")" = 1 ]; then must "$n refuses ordinary work, and there is no other server, so nothing can start" "kubectl taint nodes $n $key-"
      else advise "$n manages the cluster and refuses other work, so no seat starts there" "kubectl taint nodes $n $key-     # only if seats should run on it"; fi;;
    *) info "$n refuses ordinary work ($key), so no seat starts there.";;
  esac
done <<<"$(jq -r '.items[]|.metadata.name as $n|.spec.taints[]?|select(.effect!="PreferNoSchedule" and (.key|startswith("node.kubernetes.io/")|not))|"\($n) \(.key)"' <<<"$nodes")"
ok "$(awk '/^MemAvailable/{print int($2/1048576)}' /proc/meminfo) GiB of memory is free on this server. A seat takes about 8.5 GiB at the usual size."

step "KubeVirt and the Windows image"
kv=$(kubectl -n kubevirt get kubevirt kubevirt -o json 2>/dev/null | jq -r '.status.observedKubeVirtVersion // empty') || kv=''
if [ -z "$kv" ]; then must "KubeVirt is not installed" "install/04-install-kubevirt.sh"
elif why=$(kubevirt_problem); then
  ok "KubeVirt $kv is ready"
  [ "$(version_cmp "$kv" "$KUBEVIRT_VERSION")" != -1 ] || advise "KubeVirt $kv is older than the tested $KUBEVIRT_VERSION" "install/04-install-kubevirt.sh --upgrade"
else must "KubeVirt $kv is installed but not ready: $why" "kubectl -n kubevirt get pods     # fix the firewall first, if it is listed here"; fi
if [ -z "$have" ]; then must "The Windows image is not on this server" "install/image.sh     # lists the versions and asks which one"
else
  read -r new size _ <<<"$(remote_image "$LAB_IMAGE")" || true
  if [ -z "${new:-}" ]; then ok "$LAB_IMAGE is here (the registry did not answer, so newer versions are unknown)"
  elif [ "$new" = "$have" ]; then ok "$LAB_IMAGE is here and current"
  else advise "$LAB_IMAGE here is an old copy. The registry has a newer one ($(gb "$size"))." "install/image.sh"; fi
  jq -e --arg n "$me" --arg l "$IMAGE_LABEL" 'any(.items[]; .metadata.name==$n and .metadata.labels[$l]=="true")' <<<"$nodes" >/dev/null \
    || must "This server is not open for seats yet" "install/04-install-kubevirt.sh"
fi
others=$(jq -r --arg n "$me" --arg l "$IMAGE_LABEL" '.items[]|select(.metadata.name!=$n and .metadata.labels[$l]!="true" and (.status.nodeInfo.architecture//"amd64")=="amd64")|[.status.addresses[]|select(.type=="InternalIP").address][0]' <<<"$nodes")
for a in $others; do advice+=("To let seats run on $a too" "cluster/add-worker.sh $a"); done
old=$(old_seats | wc -l); [ "$old" = 0 ] || advise "$old seat(s) run an older copy of the image" "install/image.sh --check"

step "Rules that could stop seats"
hooks=$(kubectl get validatingwebhookconfigurations -o json 2>/dev/null | jq -r '[.items[].metadata.name|select(test("kyverno|gatekeeper|opa|kubewarden"))]|join(", ")') || hooks=''
nets=$({ kubectl get globalnetworkpolicies.crd.projectcalico.org -o name; kubectl get ciliumclusterwidenetworkpolicies.cilium.io -o name; } 2>/dev/null | wc -l) || nets=0
[ -z "$hooks" ] || info "A policy engine is active ($hooks). If it refuses a seat, allow the namespaces called eden-*."
[ "$nets" = 0 ] || info "$nets cluster-wide network rule(s) exist. They must allow port 3389 to pods in namespaces called eden-*."
[ -n "$hooks" ] || [ "$nets" != 0 ] || ok "No cluster-wide policies found"
[ -f "$EDEN_STATE_DIR/original.env" ] || info "teardown.sh would erase this whole cluster. It refuses to, because these scripts did not make it. Do not use --force here."

say() { local i n=0; for ((i=1; i<=$#; i+=2)); do n=$((n+1)); local c=$((i+1)); echo; echo "  $n. ${!i}"; sed 's/^/       /' <<<"${!c}"; done; }
echo
if [ ${#must[@]} -gt 0 ]; then echo "${_B}Needed before seats can run, in this order:${_N}"; say "${must[@]}"; echo; fi
if [ ${#advice[@]} -gt 0 ]; then echo "${_B}Worth doing:${_N}"; say "${advice[@]}"; echo; fi
if [ ${#must[@]} = 0 ]; then echo "${_G}This cluster is ready for labs.${_N} Next: lab/create.sh"
else echo "Nothing was changed. Run ./check-cluster.sh again afterwards."; exit 1; fi
