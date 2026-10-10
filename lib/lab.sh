# shellcheck shell=bash
# Helpers for labs. A lab is a folder in labs/ and a namespace eden-NAME.

LAB_KEYS="LAB_NAME SEATS CORES MEMORY ACCESS NODEPORT_START IP_START CPU_MODEL IMAGE IMAGE_PATH"
LABS_DIR=${LABS_DIR:-$EDEN_ROOT/labs}
SEAT_OVERHEAD_MIB=512      # KubeVirt's own memory per VM, rounded up
HOST_RESERVE_MIB=4096      # Kept free for the server itself

valid_lab_name() {
  if [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$ ]]; then return 0; fi
  local better
  better=$(tr '[:upper:]' '[:lower:]' <<<"$1" | sed -E 's/[^a-z0-9]+/-/g; s/^-+//' | cut -c1-40 | sed -E 's/-+$//')
  warn "Use 1 to 40 lowercase letters, digits or hyphens, for example ${better:-ccna-monday}."; return 1
}
valid_seats() { if [[ "$1" =~ ^[1-9][0-9]{0,2}$ ]]; then return 0; fi; warn "Seats must be a number from 1 to 999."; return 1; }
valid_cores() { if [[ "$1" =~ ^[1-9][0-9]?$ ]]; then return 0; fi; warn "Cores must be a number from 1 to 99."; return 1; }
valid_memory() {
  if [[ "$1" =~ ^[1-9][0-9]*(Gi|Mi)$ ]]; then
    if [ "$(mem_mib "$1")" -ge 2048 ]; then
      return 0
    fi
  fi
  warn "Memory must look like 8Gi or 6144Mi, and be at least 2Gi."; return 1
}
valid_access() { case $1 in nodeport|l2) return 0;; esac; warn "Type nodeport or l2."; return 1; }
# Most clusters use 30000 to 32767. nodeport_range reads what this one uses.
NODEPORT_MIN=30000 NODEPORT_MAX=32767
nodeport_range() { read -r NODEPORT_MIN NODEPORT_MAX <<<"$(cluster_nodeports)"; }
valid_nodeport() { if [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -ge "$NODEPORT_MIN" ] && [ "$1" -le "$NODEPORT_MAX" ]; then return 0; fi; warn "The port must be from $NODEPORT_MIN to $NODEPORT_MAX."; return 1; }
valid_ip_or_empty() { if [ -z "$1" ] || valid_ip "$1"; then return 0; fi; warn "'$1' is not an IP address."; return 1; }
mem_mib() { case $1 in *Gi) echo $(( ${1%Gi} * 1024 ));; *Mi) echo "${1%Mi}";; esac; }
seat_name() { printf 'seat-%02d' "$1"; }

lab_load() { # NAME
  valid_lab_name "$1" || die "Invalid lab name."
  LAB_DIR=$LABS_DIR/$1
  [ -f "$LAB_DIR/lab.env" ] || die "No lab called '$1' in $LABS_DIR. Create it with lab/create.sh"
  LAB_NAME='' SEATS='' CORES='' MEMORY='' ACCESS='' NODEPORT_START='' IP_START='' CPU_MODEL='' IMAGE='' IMAGE_PATH=''
  # shellcheck disable=SC2086
  load_env "$LAB_DIR/lab.env" $LAB_KEYS
  NODEPORT_START=${NODEPORT_START:-30001}
  CPU_MODEL=${CPU_MODEL:-host-passthrough}
  IMAGE=${IMAGE:-$LAB_IMAGE}
  IMAGE_PATH=${IMAGE_PATH:-$LAB_IMAGE_PATH}
}
lab_validate() {
  valid_lab_name "$LAB_NAME" && valid_seats "$SEATS" && valid_cores "$CORES" && valid_memory "$MEMORY" \
    && valid_access "$ACCESS" && valid_nodeport "$NODEPORT_START" && valid_ip_or_empty "$IP_START" \
    || die "Fix the setting above."
  [[ "$CPU_MODEL" =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid CPU_MODEL: $CPU_MODEL"
  [[ "$IMAGE" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]+$ ]] || die "Invalid IMAGE: $IMAGE"
  [[ "$IMAGE_PATH" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "Invalid IMAGE_PATH: $IMAGE_PATH"
  NS=eden-$LAB_NAME
}

# One run at a time per lab
lab_lock() {
  need_cmds flock; exec 9>"$LAB_DIR/.lock"
  flock -n 9 || die "Another script is working on lab '$LAB_NAME'."
}

# The namespace must be absent (returns 1) or created by these scripts
ns_exists() {
  local j
  j=$(kubectl get ns "$NS" --ignore-not-found -o json)
  [ -n "$j" ] || return 1
  [ "$(jq -r '.metadata.labels["eden/lab"] // ""' <<<"$j")" = "$LAB_NAME" ] \
    || die "Namespace $NS exists but was not made by these scripts. Choose another lab name."
  [ "$(jq -r '.metadata.deletionTimestamp // ""' <<<"$j")" = "" ] || die "Lab '$LAB_NAME' is still being deleted. Try again shortly."
}

render_namespace() { cat <<Y
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    eden/lab: $LAB_NAME
    # Some clusters refuse virtual machines unless the namespace says this
    pod-security.kubernetes.io/enforce: privileged
Y
}
_vm_body() { # seat hash
  cat <<Y
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: $1
  namespace: $NS
  labels:
    eden/lab: $LAB_NAME
    eden/seat: $1
  annotations:
    eden/spec-hash: "$2"
spec:
  runStrategy: Always
  template:
    metadata:
      labels:
        eden/lab: $LAB_NAME
        eden/seat: $1
    spec:
      evictionStrategy: None
      nodeSelector:
        eden/image-ready: "true"
      topologySpreadConstraints:
      - maxSkew: 1
        topologyKey: kubernetes.io/hostname
        whenUnsatisfiable: ScheduleAnyway
        labelSelector:
          matchLabels:
            eden/lab: $LAB_NAME
      domain:
        cpu:
          cores: $CORES
          model: $CPU_MODEL
        resources:
          requests:
            memory: $MEMORY
          limits:
            memory: $MEMORY
        devices:
          disks:
          - name: bootdisk
            disk:
              bus: virtio
          interfaces:
          - name: default
            masquerade: {}
            ports:
            - port: 3389
      networks:
      - name: default
        pod: {}
      volumes:
      - name: bootdisk
        containerDisk:
          image: $IMAGE
          path: $IMAGE_PATH
          imagePullPolicy: IfNotPresent
Y
}
# The hash records what the VM was built from, so apply.sh can tell if it changed
render_vm() { _vm_body "$1" "$(_vm_body "$1" "" | sha256sum | cut -c1-16)"; }
render_service() { # seat endpoint
  cat <<Y
apiVersion: v1
kind: Service
metadata:
  name: $1-rdp
  namespace: $NS
  labels:
    eden/lab: $LAB_NAME
    eden/seat: $1
Y
  if [ "$ACCESS" = l2 ]; then cat <<Y
    $L2_LABEL_KEY: "$L2_LABEL_VALUE"
  annotations:
    lbipam.cilium.io/ips: "$2"
spec:
  type: LoadBalancer
  allocateLoadBalancerNodePorts: false
Y
  else printf 'spec:\n  type: NodePort\n'; fi
  cat <<Y
  selector:
    eden/lab: $LAB_NAME
    eden/seat: $1
  ports:
  - name: rdp
    protocol: TCP
    port: 3389
    targetPort: 3389
Y
  if [ "$ACCESS" = nodeport ]; then echo "    nodePort: $2"; fi
}

# Live seat services in a namespace, as: SEAT MODE ENDPOINT
live_endpoints() {
  kubectl get svc -A -o json | jq -r --arg ns "$NS" '
    .items[] | select(.metadata.namespace==$ns and .metadata.labels["eden/seat"]) |
    [.metadata.labels["eden/seat"]] +
    (if .spec.type=="LoadBalancer" then ["l2", (.metadata.annotations["lbipam.cilium.io/ips"] // "-")]
     else ["nodeport", (.spec.ports[0].nodePort|tostring)] end) | join(" ")'
}
used_nodeports() { # NODEPORT NAMESPACE/NAME
  kubectl get svc -A -o json | jq -r '.items[] | "\(.metadata.namespace)/\(.metadata.name)" as $n
    | (.spec.ports[]?.nodePort, .spec.healthCheckNodePort) | select(. != null and . != 0) | "\(.) \($n)"'
}

# How many more seats fit: prints a number, then the reason on the next line
seat_capacity() { # MiB per seat
  local rows ip n total=0 host mine why="memory and pods Kubernetes can still hand out"
  # One line per server that is open for seats: ADDRESS SEATS
  rows=$( { kubectl get nodes -o json; kubectl get pods -A -o json; } | jq -s -r --argjson need "$1" '
    def mib: tostring | if test("Ki$") then (.[:-2]|tonumber)/1024 elif test("Mi$") then .[:-2]|tonumber
      elif test("Gi$") then (.[:-2]|tonumber)*1024 elif test("Ti$") then (.[:-2]|tonumber)*1048576
      elif test("k$") then (.[:-1]|tonumber)/1048.576 elif test("M$") then (.[:-1]|tonumber)/1.048576
      elif test("G$") then (.[:-1]|tonumber)*953.674 elif test("m$") then (.[:-1]|tonumber)/1048576000
      else tonumber/1048576 end;
    .[1].items as $pods | [ .[0].items[]
      | select(.spec.unschedulable != true)
      | select(.metadata.labels["eden/image-ready"] == "true")
      | select([.spec.taints[]?|select(.effect=="NoSchedule" or .effect=="NoExecute")]|length==0)
      | . as $n | ([.status.addresses[]|select(.type=="InternalIP").address][0]) as $ip | [$pods[]|select(.spec.nodeName==$n.metadata.name and .status.phase!="Succeeded" and .status.phase!="Failed")] as $p
      | ([$p[].spec.containers[].resources.requests.memory // "0"|mib]|add // 0) as $used
      | [ (((.status.allocatable.memory|mib) - $used) / $need | floor), ((.status.allocatable.pods|tonumber) - ($p|length)) ] | min
      | "\($ip) \(if . < 0 then 0 else . end)" ] | .[]')
  if [ -z "$rows" ]; then printf '0\nno server has the seat image ready: run install/04-install-kubevirt.sh\n'; return; fi
  mine=$(ip -o -4 addr show 2>/dev/null | awk '{sub("/.*","",$4); print $4}') || mine=''
  while read -r ip n; do
    # Kubernetes cannot see memory used outside it (such as libvirt VMs), so check this server's own memory too
    if [ -r /proc/meminfo ] && grep -xF "$ip" <<<"$mine" >/dev/null; then
      host=$(( ($(awk '/^MemAvailable/{print int($2/1024)}' /proc/meminfo) - HOST_RESERVE_MIB) / $1 ))
      if [ "$host" -lt 0 ]; then host=0; fi
      if [ "$host" -lt "$n" ]; then n=$host why="counting memory free on this server"; fi
    fi
    total=$((total + n))
  done <<<"$rows"
  printf '%s\n%s\n' "$total" "$why"
}
