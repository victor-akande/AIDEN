#!/bin/bash
# Logic tests. They use a fake kubectl, so they never touch a real cluster.
# Needs bash, jq and python3. Run: tests/run.sh
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export EDEN_SETTINGS=$T/settings.env LABS_DIR=$T/labs FAKE=$T/fake PATH=$T/bin:$PATH KUBECONFIG=/dev/null
mkdir -p "$LABS_DIR" "$FAKE" "$T/bin"
pass=0 failed=0
t()  { local n=$1; shift; if "$@" >"$T/out" 2>&1; then pass=$((pass+1)); else failed=$((failed+1)); echo "FAIL: $n"; sed 's/^/      /' "$T/out" | tail -8; fi; }
no() { ! "$@"; }
says() { local want=$1; shift; "$@" >"$T/said" 2>&1; cat "$T/said"; grep -qF -- "$want" "$T/said"; }
# Fails as it should, and gives the expected reason
refuses() { local want=$1; shift; if "$@" >"$T/said" 2>&1; then cat "$T/said"; return 1; fi; cat "$T/said"; grep -qF -- "$want" "$T/said"; }

cat > "$T/bin/kubectl" <<'K'
#!/bin/bash
echo "$*" >> "$FAKE/calls"
args=(); ns=''; while [ $# -gt 0 ]; do case $1 in -n) ns=$2; shift 2;; -A|--ignore-not-found) shift;; -o) shift 2;; --*) shift;; *) args+=("$1"); shift;; esac; done
f=''
case "${args[0]} ${args[1]:-}" in
  "get ns") f=ns-${args[2]:-all}.json; [ -f "$FAKE/$f" ] || exit 0;;
  "get svc") f=svc.json;; "get vm") f=vm.json;; "get nodes") f=nodes.json;; "get pods") f=pods.json;;
  "get vmi") f=vmi.json;; "get kubevirt") f=kubevirt.json;; "get cm") f=cm.json;; "get ciliumloadbalancerippools.cilium.io") f=pools.json;;
  "get ciliuml2announcementpolicies.cilium.io") f=none.json;;
  *) exit 0;;
esac
if [ -f "$FAKE/$f" ]; then cat "$FAKE/$f"; else echo '{"items":[]}'; fi
K
# A firewall that is off unless a test turns it on, so the real one is never touched
cat > "$T/bin/systemctl" <<'K'
#!/bin/bash
case "$*" in is-active*firewalld) [ -f "$FAKE/fw" ];; *) exit 1;; esac
K
cat > "$T/bin/firewall-cmd" <<'K'
#!/bin/bash
# Keeps zones and policies as files in $FAKE/fw.d
echo "$*" >> "$FAKE/fwcalls"; d=$FAKE/fw.d; mkdir -p "$d"
z=public p=''; for a in "$@"; do case $a in --zone=*) z=${a#*=};; --policy=*) p=${a#*=};; esac; done; f=$d/zone-$z; [ -z "$p" ] || f=$d/pol-$p
for a in "$@"; do v=${a#*=}; case $a in
  --get-zones) ls "$d" | sed -n 's/^zone-//p' | tr '\n' ' ';; --get-policies) ls "$d" | sed -n 's/^pol-//p' | tr '\n' ' ';;
  --new-zone=*) touch "$d/zone-$v";; --new-policy=*) touch "$d/pol-$v";;
  --set-target=*) echo "target $v" >> "$f";; --get-target) grep -q 'target ACCEPT' "$f" && echo ACCEPT || echo default;;
  --add-source=*) grep -qxF "src $v" "$d"/zone-* 2>/dev/null && exit 26; echo "src $v" >> "$f";; --remove-source=*) sed -i "\#^src $v\$#d" "$f";;
  --get-zone-of-source=*) grep -lxF "src $v" "$d"/zone-* | sed 's/.*zone-//';;
  --add-*) echo "${a#--add-}" >> "$f";; --query-*) grep -qxF -- "${a#--query-}" "$f"; exit;;
  --list-all-zones) for x in "$d"/zone-*; do echo "${x##*zone-}"; echo "  sources: $(sed -n 's/^src //p' "$x" | tr '\n' ' ')"; done;;
esac; done; exit 0
K
printf '#!/bin/bash\nexit 1\n' > "$T/bin/ufw"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/arping"; chmod +x "$T/bin/"*
echo '{"status":{"phase":"Deployed"}}' > "$FAKE/kubevirt.json"
echo '{"data":{"enable-l2-announcements":"true"}}' > "$FAKE/cm.json"
node() { echo '{"items":[{"metadata":{"name":"n1","labels":{"eden/image-ready":"true"}},"spec":{},"status":{"addresses":[{"type":"InternalIP","address":"192.0.2.1"}],"allocatable":{"memory":"'"$1"'","pods":"110"}}}]}' > "$FAKE/nodes.json"; }
pool() { echo '{"items":[{"metadata":{"name":"lan-pool"},"spec":{"blocks":['"$1"'],"serviceSelector":{"matchLabels":{"l2-announce":"true"}}}}]}' > "$FAKE/pools.json"; }
node 130000000Ki; pool '{"start":"192.0.2.12","stop":"192.0.2.17"}'

source "$ROOT/lib/common.sh"; source "$ROOT/lib/l2.sh"; source "$ROOT/lib/lab.sh"
eq() { [ "$1" = "$2" ] || { echo "got '$1', wanted '$2'"; return 1; }; }

# ---- addresses and values
t "valid ip" valid_ip 10.1.1.12
for bad in 10.1.1 10.1.1.256 010.1.1.1 a.b.c.d "" 1.2.3.4.5; do t "bad ip '$bad'" no valid_ip "$bad"; done
t "ip round trip" eq "$(int2ip "$(ip2int 255.255.255.254)")" 255.255.255.254
t "cidr bounds" eq "$(cidr_bounds 10.1.1.40/27)" "$(ip2int 10.1.1.32) $(ip2int 10.1.1.63)"
t "cidr /0" eq "$(cidr_bounds 1.2.3.4/0)" "0 4294967295"
t "bad cidr" no valid_cidr 10.0.0.0/33
t "overlap" cidrs_overlap 172.16.0.0/16 172.16.5.0/24
t "no overlap" no cidrs_overlap 172.16.0.0/16 172.17.0.0/16
t "version older" eq "$(version_cmp v1.9.0 v1.10.0)" -1
t "version newer" eq "$(version_cmp 1.20.10 v1.20.2)" 1
t "version same" eq "$(version_cmp 1.20.2 v1.20.2)" 0
range() { l2_parse "$1" >/dev/null 2>&1 && echo "$(int2ip $L2_FIRST) $(int2ip $L2_LAST)"; }
t "range" eq "$(range 10.1.1.12-10.1.1.17)" "10.1.1.12 10.1.1.17"
t "block skips first and last" eq "$(range 192.0.2.32/27)" "192.0.2.33 192.0.2.62"
t "single address" eq "$(range 10.1.1.9)" "10.1.1.9 10.1.1.9"
t "backwards range" no l2_parse 10.1.1.17-10.1.1.12
t "nonsense range" no l2_parse banana
t "memory ok" valid_memory 8Gi
for bad in 8 8G 0Gi 1Gi -4Gi; do t "bad memory $bad" no valid_memory "$bad"; done
t "bad lab name" no valid_lab_name "Monday Class"
t "bad lab name dash" no valid_lab_name "-lab"

# ---- lab.env is read, never executed
printf 'SEATS=$(touch %s/pwned)\n' "$T" > "$T/evil.env"; SEATS=; load_env "$T/evil.env" SEATS
t "lab.env is not executed" test ! -e "$T/pwned"
printf 'PATH=/tmp\n' > "$T/evil2.env"
t "unknown setting refused" refuses "unknown setting" bash -c "source '$ROOT/lib/common.sh'; load_env '$T/evil2.env' SEATS"

# ---- create
C="$ROOT/lab/create.sh" A="$ROOT/lab/apply.sh"
eps() { cut -d' ' -f3 "$LABS_DIR/$1/endpoints" | tr '\n' ' '; }
t "create l2" "$C" one --seats 3 --access l2 --yes
t "l2 addresses" eq "$(eps one)" "192.0.2.12 192.0.2.13 192.0.2.14 "
t "second lab avoids first" "$C" two --seats 2 --access l2 --yes
t "second lab addresses" eq "$(eps two)" "192.0.2.15 192.0.2.16 "
t "pool too small" refuses "only 1 free addresses" "$C" three --seats 2 --access l2 --yes
t "failed create writes nothing" test ! -e "$LABS_DIR/three"
t "grow keeps addresses" "$C" two --seats 3 --yes
t "grown addresses" eq "$(eps two)" "192.0.2.15 192.0.2.16 192.0.2.17 "
t "ports" "$C" ports --seats 2 --access nodeport --nodeport-start 32766 --yes
t "ports given" eq "$(eps ports)" "32766 32767 "
eport() { "$C" ports --nodeport-start "$1" --yes; }
t "new first port moves a lab that is not running" eport 30100
t "moved ports" eq "$(eps ports)" "30100 30101 "
t "and back to a lower one" eport 30090
t "moved back" eq "$(eps ports)" "30090 30091 "
sed -i 's/^NODEPORT_START=.*/NODEPORT_START=30200/' "$LABS_DIR/ports/lab.env"
"$C" ports --regenerate >/dev/null
t "first port edited in lab.env" eq "$(eps ports)" "30200 30201 "
echo '{"kind":"Namespace","metadata":{"name":"eden-ports","labels":{"eden/lab":"ports"}}}' > "$FAKE/ns-eden-ports.json"
t "a running lab keeps its ports, and says so" says "seats keep their addresses" eport 30300
t "kept ports" eq "$(eps ports)" "30200 30201 "
rm "$FAKE/ns-eden-ports.json"; eport 32766 >/dev/null
t "new first address moves the seats" "$C" two --ip-start 192.0.2.16 --seats 2 --yes
t "moved addresses" eq "$(eps two)" "192.0.2.16 192.0.2.17 "
"$C" two --ip-start 192.0.2.15 --seats 3 --yes >/dev/null
t "ports run out" refuses "free ports" "$C" ports2 --seats 1 --access nodeport --nodeport-start 32766 --yes
echo '{"items":[{"metadata":{"namespace":"x","name":"y"},"spec":{"type":"NodePort","ports":[{"nodePort":30001}]}}]}' > "$FAKE/svc.json"
t "skips used port" "$C" skip --seats 2 --access nodeport --yes
t "skipped port" eq "$(eps skip)" "30002 30003 "
t "service conflict caught at apply" bash -c "sed -i 's/30002/30001/' '$LABS_DIR/skip/endpoints' '$LABS_DIR/skip/manifests/seat-01-service.yaml'"
t "service conflict message" refuses "already used by x/y" "$A" skip --dry-run
rm "$FAKE/svc.json"
sed -i 's/^MEMORY=.*/MEMORY=6Gi/' "$LABS_DIR/one/lab.env"
t "edited lab.env needs regenerate" refuses "do not match lab.env" "$A" one --dry-run
t "regenerate" "$C" one --regenerate
t "regenerate applied" grep -q "memory: 6Gi" "$LABS_DIR/one/manifests/seat-01-vm.yaml"
t "regenerate kept addresses" eq "$(eps one)" "192.0.2.12 192.0.2.13 192.0.2.14 "
t "bad option value" refuses "Invalid value" "$C" bad --seats 0 --yes
t "100 seats named correctly" eq "$(seat_name 7) $(seat_name 100)" "seat-07 seat-100"

# ---- apply plans
t "all new" says "Create (3): seat-01 seat-02 seat-03" "$A" one --dry-run
node 20000000Ki
t "not enough memory" refuses "only 2 fit" "$A" one --dry-run
node 130000000Ki
echo '{"kind":"Namespace","metadata":{"name":"eden-one","labels":{"eden/lab":"one"}}}' > "$FAKE/ns-eden-one.json"
h=$(sed -n 's/^    eden\/spec-hash: "\(.*\)"$/\1/p' "$LABS_DIR/one/manifests/seat-01-vm.yaml")
vm() { printf '{"metadata":{"name":"%s","labels":{"eden/seat":"%s"},"annotations":{"eden/spec-hash":"%s"}},"spec":{"runStrategy":"%s"}}' "$1" "$1" "$2" "$3"; }
h2=$(sed -n 's/^    eden\/spec-hash: "\(.*\)"$/\1/p' "$LABS_DIR/one/manifests/seat-02-vm.yaml")
echo "{\"items\":[$(vm seat-01 "$h" Always),$(vm seat-02 old Always),$(vm seat-09 zz Always)]}" > "$FAKE/vm.json"
t "running seat left alone" says "Already running, left alone (1): seat-01" "$A" one --dry-run
t "missing seat created" says "Create (1): seat-03" "$A" one --dry-run
t "changed seat not applied" says "NOT applied (use --recreate) (1): seat-02" "$A" one --dry-run
t "changed seat rebuilt on request" says "REBUILD, erasing work (1): seat-02" "$A" one --dry-run --recreate
t "extra seat not deleted" says "NOT deleted (use --prune) (1): seat-09" "$A" one --dry-run
t "extra seat deleted on request" says "DELETE, erasing work (1): seat-09" "$A" one --dry-run --prune
echo "{\"items\":[$(vm seat-01 "$h" Halted),$(vm seat-02 "$h2" Always)]}" > "$FAKE/vm.json"
t "stopped seat left alone" says "Stopped by someone, left alone (1): seat-01" "$A" one --dry-run
: > "$FAKE/calls"; "$A" one --dry-run >/dev/null 2>&1
t "dry run never writes" no grep -E '^(create|delete|-n [^ ]+ delete|apply( -f|$))' "$FAKE/calls"
echo '{"metadata":{"name":"eden-two","labels":{}}}' > "$FAKE/ns-eden-two.json"
t "foreign namespace refused" refuses "not made by these scripts" "$A" two --dry-run
echo '{"status":{"phase":"Deploying"}}' > "$FAKE/kubevirt.json"
t "KubeVirt not ready" refuses "KubeVirt is not ready" "$A" one --dry-run

# ---- Kubernetes pausing for a moment
mkdir -p "$T/flaky"; printf '#!/bin/bash\necho x >> "$FAKE/tries"; [ "$(wc -l < "$FAKE/tries")" -ge "$UP_AT" ]\n' > "$T/flaky/kubectl"; chmod +x "$T/flaky/kubectl"
api() { rm -f "$FAKE/tries"; UP_AT=$1 EDEN_API_WAIT=2 EDEN_POLL=0.1 PATH=$T/flaky:$PATH bash -c 'set -Eeuo pipefail; source "$1/lib/common.sh"; use_cluster' _ "$ROOT"; }
t "API: a short pause is waited out" api 4
t "API: gives up in the end" refuses "Cannot reach the Kubernetes API" api 9999

# ---- Linux families
source "$ROOT/lib/os.sh"
mkdir -p "$T/deb"
cat > "$T/deb/dpkg-query" <<'K'
#!/bin/bash
case "${*: -1}" in containerd.io) echo -n 'hi 2.2.4-1~ubuntu.24.04~noble';; docker.io) echo -n 'rc 28.2';; epoch) echo -n 'ii 5:29.1.0-1~x';; *) exit 1;; esac
K
cat > "$T/deb/apt-cache" <<'K'
#!/bin/bash
echo ' kubelet | 1.37.40-1.1 | https://x Packages'; echo ' kubelet | 1.37.4-1.1 | https://x Packages'; echo ' kubelet | 1.37.3-1.1 | https://x Packages'
K
chmod +x "$T/deb/"*
OS_FAMILY=debian; OLDPATH=$PATH; PATH=$T/deb:$PATH
t "apt: held package version" eq "$(pkg_version containerd.io)" 2.2.4
t "apt: version with epoch" eq "$(pkg_version epoch)" 29.1.0
t "apt: removed package is absent" eq "$(pkg_version docker.io)" ""
t "apt: unknown package is absent" eq "$(pkg_version nothing)" ""
t "apt: exact version chosen" eq "$(_apt_version kubelet 1.37.4)" 1.37.4-1.1
t "apt: missing version is empty" eq "$(_apt_version kubelet 1.36.0)" ""
t "apt: no containerd clash" no containerd_conflict
PATH=$OLDPATH
t "OS details do not leak shell code" bash -c "source '$ROOT/lib/os.sh'; os_detect; [ -n \"\$OS_NAME\" ]"

# ---- Downloads in pieces, against a small local web server (/r/ supports pieces, /p/ does not)
cat > "$T/web.py" <<'K'
import http.server, os, re, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_HEAD(self): self.reply(False)
    def do_GET(self): self.reply(True)
    def reply(self, body):
        f = os.path.join(sys.argv[1], self.path[3:])
        if not os.path.exists(f): self.send_error(404); return
        data = open(f, 'rb').read(); code = 200
        m = re.match(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
        if m and self.path.startswith('/r/'):
            data = data[int(m[1]):int(m[2])+1]; code = 206; open(sys.argv[1] + '/pieces', 'a').write('x')
        self.send_response(code); self.send_header('Content-Length', str(len(data))); self.end_headers()
        if body: self.wfile.write(data)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
open(sys.argv[1] + '/port', 'w').write(str(s.server_port)); s.serve_forever()
K
mkdir -p "$T/web"; head -c 9000001 /dev/urandom > "$T/web/big"; echo small > "$T/web/small"
python3 "$T/web.py" "$T/web" & webpid=$!; trap 'kill $webpid 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 50); do [ -s "$T/web/port" ] && break; sleep 0.1; done; web=http://127.0.0.1:$(cat "$T/web/port")
got() { bash -c 'set -Eeuo pipefail; source "$1/lib/common.sh"; fetch_big "$2" "$3"' _ "$ROOT" "$1" "$T/got" && cmp "$T/got" "$2"; }
t "large file joins up exactly" got "$web/r/big" "$T/web/big"
t "large file came in 8 pieces" eq "$(wc -c < "$T/web/pieces")" 8
t "server without pieces still works" got "$web/p/big" "$T/web/big"
t "small file" got "$web/r/small" "$T/web/small"
t "no pieces left behind" no ls "$T"/got.part*
fetch_missing() { bash -c 'set -Eeuo pipefail; source "$1/lib/common.sh"; fetch() { curl -fsS "$@"; }; fetch_big "$2" "$3"' _ "$ROOT" "$web/r/none" "$T/none"; }
t "missing file fails" no fetch_missing

# ---- Registering the Windows image, with a fake containerd that marks it on the 3rd look (or never)
cat > "$T/bin/ctr" <<'K'
#!/bin/bash
echo "$*" >> "$FAKE/ctr"
if [ "$4" = ls ]; then n=$(grep -c 'images ls' "$FAKE/ctr"); echo "img $([ "$n" -ge "$MARK_AT" ] && echo io.cri-containerd.image=managed)"; fi
K
chmod +x "$T/bin/ctr"
register() { : > "$FAKE/ctr"; MARK_AT=$1 EDEN_POLL=0.1 bash -c 'set -Eeuo pipefail; source "$1/lib/common.sh"; register_image img "$2"' _ "$ROOT" "$2"; }
t "image: waits for containerd" register 3 10
t "image: never sets the mark itself" no grep 'image=managed' "$FAKE/ctr"
t "image: protected afterwards" eq "$(tail -1 "$FAKE/ctr")" "-n k8s.io images label img io.cri-containerd.pinned=pinned"
t "image: gives up if never marked" no register 999 1
t "image: not protected if never marked" no grep pinned "$FAKE/ctr"

# ---- Several servers, with a fake ssh, kubeadm and ctr
W=$T/w; mkdir -p "$W"; printf '#!/bin/bash\necho 0\n' > "$W/id"
cat > "$W/ip" <<'K'
#!/bin/bash
echo '2: eno1    inet 192.0.2.1/24 brd 192.0.2.255 scope global eno1'
K
cat > "$W/ssh" <<'K'
#!/bin/bash
c=${*: -1}; t=${*: -2:1}; echo "$t $c" >> "$FAKE/ssh"
[ ! -f "$FAKE/nokey" ] || { echo 'Permission denied (publickey).' >&2; exit 255; }
case $c in
  *"bash -s"*) cat >/dev/null; cat "$FAKE/facts";;
  *"images ls"*) echo 'REF TYPE DIGEST'; echo "docker.io/victhedev/aiden:latest x $(cat "$FAKE/worker-image" 2>/dev/null)";;
  *"images import"*) cat >/dev/null; cat "$FAKE/lands-as" > "$FAKE/worker-image";;
  *--join*) cat > "$FAKE/joined";;
  *ca.crt*) cat "$FAKE/worker-ca" 2>/dev/null;;
  *"uname -n"*) echo w1;;
  *tar*|*teardown*) cat > "$FAKE/last-input";;
esac
K
cat > "$W/ctr" <<'K'
#!/bin/bash
case "$*" in *"images ls"*) echo 'REF TYPE DIGEST'; echo 'docker.io/victhedev/aiden:latest x sha256:good';; *export*) echo "$*" >> "$FAKE/exports"; echo data;; esac
K
cat > "$W/kubeadm" <<'K'
#!/bin/bash
case "$*" in *create*) echo 'kubeadm join 192.0.2.1:6443 --token abcdef.0123456789abcdef --discovery-token-ca-cert-hash sha256:feed';; *) echo "$*" >> "$FAKE/kubeadm";; esac
K
chmod +x "$W/"*
cat > "$W/kubectl" <<'K'
#!/bin/bash
case "$*" in
  *"get cm kubeadm-config"*) jq -n --arg p "$(cat "$FAKE/podnet")" '{data:{ClusterConfiguration:("networking:\n  podSubnet: "+$p+"\n")}}';;
  "version -o json") echo '{"serverVersion":{"gitVersion":"v1.37.9"}}';;
  "get node "*"-o name") echo x >> "$FAKE/looks"; [ "$(wc -l < "$FAKE/looks")" -lt 3 ] || echo node/w1;;
  "annotate node "*) echo "$*" >> "$FAKE/calls"; [ "$(cat "$FAKE/looks" 2>/dev/null | wc -l)" -ge 3 ];;
  "get node "*) echo "$*" >> "$FAKE/calls"; echo '{"status":{"conditions":[{"type":"Ready","status":"True"},{"type":"DiskPressure","status":"False"}]}}';;
  *) exec "$FAKE/../bin/kubectl" "$@";;
esac
K
chmod +x "$W/kubectl"
main='{"metadata":{"name":"m1","labels":{"eden/image-ready":"true","node-role.kubernetes.io/control-plane":""}},"spec":{},"status":{"nodeInfo":{"machineID":"mid-main"},"addresses":[{"type":"InternalIP","address":"192.0.2.1"}],"allocatable":{"memory":"20000000Ki","pods":"110"}}}'
wk() { echo '{"metadata":{"name":"'"$1"'","annotations":{"eden/ssh":"root@192.0.2.2","eden/interface":"ens3.10"},"labels":{'"${2:-}"'}},"spec":{},"status":{"nodeInfo":{"machineID":"mid-w"},"addresses":[{"type":"InternalIP","address":"192.0.2.2"}],"allocatable":{"memory":"20000000Ki","pods":"110"}}}'; }
ready='"eden/image-ready":"true"'
nodes() { local IFS=,; echo '{"items":['"$*"']}' > "$FAKE/nodes.json"; }
facts() { echo "${1:-w1} ${2:-mid-w} $(( $(date +%s) + ${3:-0} )) ens3 ${4:-192.0.2.2} ${5:-new}" > "$FAKE/facts"; }
fresh() { rm -f "$FAKE"/{looks,ssh,joined,exports,kubeadm,worker-image,nokey,vmi.json}; : > "$FAKE/calls"; echo sha256:good > "$FAKE/lands-as"; echo 172.16.0.0/16 > "$FAKE/podnet"; nodes "$main"; facts; }
add() { PATH=$W:$PATH EDEN_POLL=0.1 bash "$ROOT/cluster/add-worker.sh" 192.0.2.2 --yes "$@"; }
rem() { PATH=$W:$PATH bash "$ROOT/cluster/remove-worker.sh" "$@"; }

fresh; nodes "$(wk w1 "$ready")" "$main"
t "main server found when listed second" eq "$(node_ip)" 192.0.2.1
t "seats add up over servers" eq "$(PATH=$W:$PATH seat_capacity 8704 | head -1 | awk '{print ($1>=2)}')" 1
nodes "$(wk w1)"
t "server without the image takes no seats" eq "$(seat_capacity 8704 | head -1)" 0
t "seats only go where the image is" grep -q 'eden/image-ready: "true"' "$LABS_DIR/one/manifests/seat-01-vm.yaml"
nodes "$main" "$(wk w1 "$ready")"
t "announces on every server's interface" eq "$(l2_interfaces eno1 | tr '\n' ' ')" "eno1 ens3.10 "
t "interface pattern escapes dots" eq "$(l2_iface_regex ens3.10)" '^ens3\.10$'

fresh; t "add worker" says "w1 is ready for seats" add
t "join details arrive on standard input" eq "$(sort "$FAKE/joined" | tr '\n' ' ')" "JOIN_ENDPOINT=192.0.2.1:6443 JOIN_HASH=sha256:feed JOIN_TOKEN=abcdef.0123456789abcdef "
t "token never on a command line" no grep -F 0123456789abcdef "$FAKE/ssh"
t "join token deleted afterwards" grep -qx 'token delete abcdef' "$FAKE/kubeadm"
t "image copied once" eq "$(wc -l < "$FAKE/exports")" 1
t "worker opened for seats" grep -q 'label node w1 eden/image-ready=true' "$FAKE/calls"
t "worker never downloads the image" no grep 'images pull' "$FAKE/ssh"
nodes "$main" "$(wk w1)"; facts w1 mid-w 0 192.0.2.2 joined; rm "$FAKE/joined"
t "adding again carries on" says "already in the cluster" add
t "adding again does not rejoin" test ! -e "$FAKE/joined"
t "adding again does not copy again" eq "$(wc -l < "$FAKE/exports")" 1
fresh; echo sha256:bad > "$FAKE/lands-as"
t "damaged copy refused" refuses "does not match" add
t "damaged copy never opened for seats" no grep 'image-ready=true' "$FAKE/calls"
fresh; touch "$FAKE/nokey"; t "missing key explained" refuses "ssh-copy-id root@192.0.2.2" add
fresh; facts m1; t "duplicate name" refuses "already has a server called" add
fresh; facts w1 mid-main; t "cloned machine ID" refuses "same machine ID" add
fresh; facts w1 mid-w 500; t "clock wrong" refuses "clocks differ" add
fresh; facts w1 mid-w 0 192.0.2.13; t "worker address inside the seat pool" refuses "inside the address pool" add
fresh; facts w1 mid-w 0 192.0.2.2 joined; t "worker of another cluster" refuses "already belongs to a Kubernetes cluster" add
echo ours > "$FAKE/our-ca"; echo theirs > "$FAKE/worker-ca"; export EDEN_CA=$FAKE/our-ca
t "worker with another cluster's certificate" refuses "already belongs to a Kubernetes cluster" add
echo ours > "$FAKE/worker-ca"; ( sleep 1; nodes "$main" "$(wk w1)" ) &
t "repaired worker is waited for" says "already in the cluster" add
fresh; facts w1 mid-w 0 192.0.2.2 joined; t "repaired worker that stays away" refuses "did not report back" add
unset EDEN_CA; rm -f "$FAKE/worker-ca"
fresh; echo 172.16.0.0/24 > "$FAKE/podnet"; t "pod network too small" refuses "only has room for 1 server" add
fresh; facts m1 mid-main 0 192.0.2.1; t "adding itself" refuses "is this server" add
t "refused servers never join" test ! -e "$FAKE/joined"
t "strange address refused" refuses "not a server address" bash -c "source '$ROOT/lib/common.sh'; source '$ROOT/lib/workers.sh'; worker_target '-oProxyCommand=x'"

fresh; nodes "$main" "$(wk w1 "$ready")"
echo '{"items":[{"metadata":{"namespace":"eden-one","name":"seat-02"},"status":{"nodeName":"w1"}},{"metadata":{"namespace":"eden-one","name":"seat-01"},"status":{"nodeName":"m1"}}]}' > "$FAKE/vmi.json"
t "remove: wrong name changes nothing" refuses "does not match" rem w1 <<<"w2"
t "remove: nothing deleted" no grep -E '^(delete|drain)' "$FAKE/calls"
t "remove: warns about seats" grep -q 'eden-one/seat-02' "$T/said"
t "remove: only its own seats" no grep 'seat-01' "$T/said"
t "remove: works" says "out of the cluster" rem w1 <<<"w1"
t "remove: drained, then deleted" eq "$(grep -oE '^(drain|delete node)' "$FAKE/calls" | tr '\n' ' ')" "drain delete node "
t "remove: worker cleaned" grep -q teardown "$FAKE/ssh"
t "remove: main server refused" refuses "not a worker" rem m1
fresh; nodes "$main" "$(wk w1 "$ready")"; touch "$FAKE/nokey"
t "remove: broken server" says "out of the cluster" rem w1 --gone <<<"w1"
node 130000000Ki

# ---- Preparing workers beside the main server
P=$T/p; mkdir -p "$P"; cp "$W/id" "$P/id"
cat > "$P/ip" <<'K'
#!/bin/bash
echo "${*: -1} dev eno1 src 192.0.2.1 uid 0"
K
printf '#!/bin/bash\necho "$2 STREAM x"\n' > "$P/getent"
cat > "$P/ssh" <<'K'
#!/bin/bash
c=${*: -1}; t=${*: -2:1}; n=${t##*.}; echo "$t $c" >> "$FAKE/ssh"
case $c in
  *"bash -s"*) cat >/dev/null; m=mid$n; [ ! -f "$FAKE/clone" ] || m=same; echo "w$n $m $(date +%s) ens3 192.0.2.$n new $(cat "$FAKE/done$n" 2>/dev/null)";;
  *"stat -fc"*) if [ -f "$FAKE/v2-$n" ]; then echo cgroup2fs; else echo tmpfs; fi;;
  *boot_id*) cat "$FAKE/boot$n" 2>/dev/null || echo first;;
  *"systemctl reboot"*) echo second > "$FAKE/boot$n";;
  *01-prepare*) touch "$FAKE/began$n"; [ ! -f "$FAKE/cg1-$n" ] || [ -f "$FAKE/boot$n" ] || exit 3
     for _ in $(seq 50); do [ -f "$FAKE/began2" ] && [ -f "$FAKE/began3" ] && exit 0; sleep 0.1; done; exit 1;;
  *tar*) cat >/dev/null;;
esac
K
chmod +x "$P/"*
pre() { PATH=$P:$PATH EDEN_POLL=0.1 bash "$ROOT/cluster/prepare-workers.sh" 192.0.2.2 192.0.2.3 --logs "$T/plogs" "$@"; }
clean() { rm -rf "$FAKE"/{ssh,clone,boot?,began?,cg1-?,v2-?,done?} "$T/plogs"; mkdir -p "$T/plogs"; }
clean; t "prepare: two workers at the same time" says "w3 is prepared" pre
t "prepare: packages come before joining" eq "$(grep -c -- '--prepare' "$FAKE/ssh")" 2
t "prepare: never joins" no grep -- '--join' "$FAKE/ssh"
clean; touch "$FAKE/cg1-2"; t "prepare: no restart without permission" refuses "needs a reboot" pre
t "prepare: really not restarted" no grep 'systemctl reboot' "$FAKE/ssh"
clean; touch "$FAKE/cg1-2"; t "prepare: restarts for cgroup v2 when allowed" says "w2 is prepared" pre --reboot
t "prepare: only that one restarted" eq "$(grep 'systemctl reboot' "$FAKE/ssh" | cut -d' ' -f1)" root@192.0.2.2
clean; touch "$FAKE/cg1-2" "$FAKE/v2-3"; t "prepare: only the cgroup switch" says "w2 uses cgroup v2" pre --reboot --cgroup-only
t "prepare: nothing else installed yet" no grep -- '--prepare' "$FAKE/ssh"
t "prepare: worker on cgroup v2 left alone" no grep 'root@192.0.2.3.*01-prepare' "$FAKE/ssh"
clean; touch "$FAKE/clone"; ( sleep 1; touch "$FAKE/began3" ) & t "prepare: clone left alone" refuses "same machine ID" pre
t "prepare: clone not changed" no grep 'root@192.0.2.3.*01-prepare' "$FAKE/ssh"
clean; ( . "$ROOT/versions.env"; echo "$K8S_VERSION,$DEFAULT_POD_CIDR,ens3" | tee "$FAKE/done2" > "$FAKE/done3" )
t "prepare: finished workers are skipped" says "w2 is already prepared" pre
t "prepare: nothing done twice" no grep 01-prepare "$FAKE/ssh"
fresh; echo "$(cat "$FAKE/facts") 1.37.9,172.16.0.0/16,ens3" > "$FAKE/facts"
t "prepared worker joins straight away" says "already prepared" add
t "prepared worker is not prepared again" no grep 01-prepare "$FAKE/ssh"
node 130000000Ki

# ---- openEuler mirrors
m=$T/mirror; mkdir -p "$m/repos" "$m/state"
printf '[OS]\nbaseurl=https://repo.openeuler.org/v/OS/$basearch/\nmetalink=x\n[OS-source]\nbaseurl=https://repo.openeuler.org/v/source/\n[own]\nbaseurl=https://example.org/v/\n' > "$m/repos/a.repo"
printf 'https://fast/\nhttps://slow/\n' > "$m/state/mirrors"
opts() { REPO_DIR=$m/repos EDEN_STATE_DIR=$m/state bash -c 'set -Eeuo pipefail; source "$1/lib/common.sh"; source "$1/lib/os.sh"; mirror_options' _ "$ROOT"; }
a=$(uname -m)
t "mirrors: only the official lists, fastest first" eq "$(opts | tr '\n' ' ')" "--setopt=OS.metalink= --setopt=OS.baseurl=https://fast/v/OS/$a/,https://slow/v/OS/$a/ "
rm "$m/repos/a.repo"; t "mirrors: nothing to change on other systems" eq "$(opts)" ""

# ---- downloading the image in pieces, from a registry that drops connections
cat > "$T/registry.py" <<'P'
import hashlib, http.server, json, os, sys, threading
fake = os.environ["FAKE"]
blob = os.urandom(1000003); digest = "sha256:" + hashlib.sha256(blob).hexdigest()
open(fake + "/blob", "wb").write(blob)
seen, lock = {}, threading.Lock()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body=b"", **h):
        self.send_response(code)
        for k, v in h.items(): self.send_header(k.replace("_", "-"), v)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        me = "http://127.0.0.1:%d" % self.server.server_port
        if self.path.startswith("/token"): return self.send(200, b'{"token":"good"}')
        if self.path.startswith("/files"):
            if self.headers.get("Authorization"): return self.send(400)
            a, b = map(int, self.headers["Range"][6:].split("-")); part = blob[a:b + 1]
            open(fake + "/asked", "a").write("%d\n" % a)
            with lock: seen[a] = n = seen.get(a, 0) + 1
            if os.path.exists(fake + "/dead") and a >= 500000 or n == 1 and a % 3 == 0:
                self.send_response(206); self.send_header("Content-Length", str(len(part))); self.end_headers()
                self.wfile.write(part[:100]); self.close_connection = True; return
            return self.send(206, part)
        if self.headers.get("Authorization") != "Bearer good":
            return self.send(401, WWW_Authenticate='Bearer realm="%s/token",service="s"' % me)
        if "/blobs/" in self.path: return self.send(307, Location=me + "/files")
        if self.path.endswith("/manifests/latest"):
            return self.send(200, json.dumps({"manifests": [{"digest": "sha256:arm", "platform": {"os": "linux", "architecture": "arm64"}},
                {"digest": "sha256:amd", "platform": {"os": "linux", "architecture": "amd64"}}]}).encode())
        if self.path.endswith("/manifests/sha256:amd"):
            return self.send(200, json.dumps({"layers": [{"digest": digest, "size": len(blob)}]}).encode())
        self.send(404)
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(fake + "/port.tmp", "w").write(str(s.server_port)); os.rename(fake + "/port.tmp", fake + "/port"); s.serve_forever()
P
rm -f "$FAKE/port"; python3 "$T/registry.py" 2>/dev/null & reg=$!
for _ in $(seq 50); do [ -f "$FAKE/port" ] && break; sleep 0.1; done
img=127.0.0.1:$(cat "$FAKE/port")/lab/win
get() { EDEN_FETCH_PIECE=50000 EDEN_FETCH_TRIES=${TRIES:-3} python3 "$ROOT/lib/fetch_layers.py" "$img${REF:-}" "$T/dl"; }
got() { get > "$T/list" && cmp "$(cut -d' ' -f3 "$T/list")" "$FAKE/blob"; }
touch "$FAKE/dead"; TRIES=2; t "download: stops when the line is dead" refuses "Download stopped" get
rm "$FAKE/dead" "$FAKE/asked"; TRIES=3; t "download: whole and correct after drops" got
t "download: continued, not started again" test "$(sort -u "$FAKE/asked" | wc -l)" -lt 21
REF=:nope; get >/dev/null 2>&1; t "download: unknown image is left to containerd" eq $? 2; REF=''
kill $reg

# ---- Existing clusters: networks, plugins, firewall, image versions
source "$ROOT/lib/cluster.sh"; source "$ROOT/lib/firewall.sh"; source "$ROOT/lib/image.sh"; source "$ROOT/lib/storage.sh"
C2=$T/c2; mkdir -p "$C2"
cat > "$C2/kubectl" <<'K'
#!/bin/bash
case "$*" in
  *"get ds"*) f=ds;; *"cm kubeadm-config"*) f=kubeadm;; *"cm cilium-config"*) f=cilium;; *"get cm -A"*) f=cms;; *ippools*) f=ippools;; *servicecidrs*) f=svccidr;;
  *"-n kube-system get pods"*) f=syspods;; *"-n kubevirt get pods"*) f=kvpods;; *"get kubevirt "*) f=kv;; *"get pods"*) f=pods;; *"get nodes"*) f=nodes;; *) exit 0;;
esac
cat "$FAKE/c2/$f" 2>/dev/null || { [[ "$*" == *ippools* || "$*" == *servicecidrs* ]] && exit 1; echo '{"items":[]}'; }
K
chmod +x "$C2/kubectl"; OLDPATH=$PATH; PATH=$C2:$PATH; c2() { rm -rf "$FAKE/c2"; mkdir -p "$FAKE/c2"; }; put() { cat > "$FAKE/c2/$1"; }
ds() { echo '{"items":[{"metadata":{"name":"'"$1"'"}}]}' | put ds; }
ka() { jq -n --arg p "$1" --arg s "$2" '{data:{ClusterConfiguration:("networking:\n  podSubnet: "+$p+"\n  serviceSubnet: "+$s+"\n")}}' | put kubeadm; }
list() { "$@" | tr '\n' ' '; }
c2; ds cilium; ka 192.168.0.0/16 10.96.0.0/12; echo '{"data":{"ipam":"cluster-pool","cluster-pool-ipv4-cidr":"172.16.0.0/16"}}' | put cilium
t "plugin: Cilium" eq "$(cluster_cni)" cilium
t "pods: Cilium's own pool counts, not kubeadm's" eq "$(list cluster_pod_cidrs)" "172.16.0.0/16 "
t "services: from kubeadm" eq "$(list cluster_service_cidrs)" "10.96.0.0/12 "
c2; ds calico-node; ka 10.0.0.0/16 10.96.0.0/12; echo '{"items":[{"spec":{"cidr":"10.200.0.0/16"}},{"spec":{"cidr":"fd00::/48"}},{"spec":{"cidr":"10.9.0.0/16","disabled":true}}]}' | put ippools
t "pods: Calico's active IPv4 pools" eq "$(cluster_cni) $(list cluster_pod_cidrs)" "calico 10.200.0.0/16 "
c2; ds kube-flannel-ds; echo '{"items":[{"metadata":{"name":"kube-flannel-cfg"},"data":{"net-conf.json":"{\"Network\":\"10.244.0.0/16\"}"}}]}' | put cms
echo '{"items":[{"spec":{},"status":{"podIP":"10.99.3.7"}},{"spec":{"hostNetwork":true},"status":{"podIP":"192.0.2.1"}},{"spec":{},"status":{"podIP":"10.244.1.2"}}]}' | put pods
t "pods: a pod outside the setting is noticed" eq "$(cluster_cni) $(list cluster_pod_cidrs)" "flannel 10.244.0.0/16 10.99.3.0/24 "
c2; echo '{"items":[{"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}' | put nodes; ds something
t "plugin: unknown but working" eq "$(cluster_cni)" unknown
own=$T/own; mkdir -p "$own"; touch "$own/original.env"
t "plugin: a file left from an earlier cluster does not count" eq "$(EDEN_STATE_DIR=$own; cluster_cni)" ""
echo '{"items":[{"spec":{},"status":{"podIP":"10.1.0.2"}}]}' | put pods
t "plugin: on our own cluster, a pod with an address counts" eq "$(EDEN_STATE_DIR=$own; cluster_cni)" unknown
echo '{"items":[{"status":{"conditions":[{"type":"Ready","status":"False"}]}}]}' | put nodes
t "plugin: none yet" eq "$(cluster_cni)" ""
t "ports: the usual range" eq "$(cluster_nodeports)" "30000 32767"
echo '{"items":[{"metadata":{"name":"kube-apiserver-m1"},"spec":{"containers":[{"command":["kube-apiserver","--service-node-port-range=20000-22000","--service-cluster-ip-range=10.7.0.0/16"]}]}}]}' | put syspods
t "ports: another range" eq "$(cluster_nodeports)" "20000 22000"
t "services: from the API server" eq "$(list cluster_service_cidrs)" "10.7.0.0/16 "
echo '{"status":{"phase":"Deployed","conditions":[{"type":"Available","status":"False"}]}}' | put kv
echo '{"items":[{"metadata":{"name":"virt-api-1"},"status":{"phase":"Running","containerStatuses":[{"ready":false}]}}]}' | put kvpods
t "KubeVirt installed but crashing is not ready" refuses "virt-api-1" kubevirt_problem
echo '{"status":{"phase":"Deployed","conditions":[{"type":"Available","status":"True"}]}}' | put kv
t "KubeVirt ready" kubevirt_problem
c2; echo '{"items":[{"metadata":{"name":"m1","annotations":{"eden/images":"r/a:v1=sha256:one r/a:latest=sha256:new"}}}]}' | put nodes
seat() { echo '{"metadata":{"namespace":"eden-x","labels":{"eden/seat":"'"$1"'"}},"spec":{"nodeName":"m1","containers":[{"name":"volumebootdisk","image":"'"$2"'"}]},"status":{"phase":"Running","containerStatuses":[{"name":"volumebootdisk","imageID":"'"$3"'"}]}}'; }
echo "{\"items\":[$(seat seat-01 r/a:latest sha256:old),$(seat seat-02 r/a:latest sha256:new),$(seat seat-03 r/a:v1 sha256:one),$(seat seat-04 r/b:x sha256:q),$(seat seat-05 r/a:latest r/a@sha256:zz)]}" | put pods
t "only seats on an older copy are listed" eq "$(old_seats)" "eden-x seat-01"
PATH=$OLDPATH
t "image names" eq "$(image_repo docker.io/a/b:v1) $(image_repo localhost:5000/a/b) $(image_tag docker.io/a/b:v1) $(image_ref v2)" "docker.io/a/b localhost:5000/a/b v1 docker.io/victhedev/aiden:v2"
registry() { printf '%s\n' '2026-04 sha256:a 21' 'latest sha256:c 9' 'v1 sha256:b 11' 'v2 sha256:c 9'; }
t "versions: the newest first, with all its names" eq "$(remote_versions x | tr '\n' ';')" "sha256:c 9 latest,v2;sha256:b 11 v1;sha256:a 21 2026-04;"
t "lab name suggestion" refuses "for example hcia-datacom." "$C" HCIA-Datacom --yes
t "lab name suggestion with odd characters" refuses "for example monday-class-1." valid_lab_name "Monday Class_1!"
"$C" dry --seats 2 --access nodeport --dry-run --yes > "$T/said" 2>&1
t "create: dry run shows the seats" grep -q seat-02 "$T/said"
t "create: dry run writes nothing" test ! -e "$LABS_DIR/dry"
t "create: image version" "$C" img --seats 1 --access nodeport --image v2 --yes
t "create: image version used" grep -q 'image: docker.io/victhedev/aiden:v2' "$LABS_DIR/img/manifests/seat-01-vm.yaml"
echo 'LAB_IMAGE=docker.io/victhedev/aiden:v1' > "$EDEN_SETTINGS"
t "chosen image wins over versions.env" eq "$(bash -c 'source "$1/lib/common.sh"; echo $LAB_IMAGE' _ "$ROOT")" docker.io/victhedev/aiden:v1; rm "$EDEN_SETTINGS"

fwc() { fw_commands "192.0.2.1 192.0.2.2" 172.16.0.0/16 10.96.0.0/12; }
t "firewall off: nothing to do" eq "$(fwc)" ""
touch "$FAKE/fw"; mkdir -p "$FAKE/fw.d"; touch "$FAKE/fw.d/zone-public"
t "firewall: opens for servers, pods and services" fw_apply "$(fwc)"
t "firewall: all ranges" eq "$(sed -n 's/^src //p' "$FAKE/fw.d/zone-eden" | tr '\n' ' ')" "192.0.2.1 192.0.2.2 172.16.0.0/16 10.96.0.0/12 "
t "firewall: only Remote Desktop from outside" eq "$(tr '\n' ' ' < "$FAKE/fw.d/pol-eden-seats")" "ingress-zone=ANY port=3389/tcp egress-zone=eden "
t "firewall: nothing left to do afterwards" eq "$(fwc)" ""
rm -rf "$FAKE/fw.d"; mkdir "$FAKE/fw.d"; touch "$FAKE/fw.d/zone-public"; printf 'target ACCEPT\nsrc 172.16.0.0/16\n' > "$FAKE/fw.d/zone-trusted"; fw_apply "$(fwc)"
t "firewall: keeps a range someone already allowed" eq "$(sed -n 's/^src //p' "$FAKE/fw.d/zone-eden" | tr '\n' ' ')" "192.0.2.1 192.0.2.2 10.96.0.0/12 "
fw_forget 192.0.2.2
t "firewall: forgets a server that left" eq "$(sed -n 's/^src //p' "$FAKE/fw.d/zone-eden" | tr '\n' ' ')" "192.0.2.1 10.96.0.0/12 "
t "firewall: seats are opened in that zone" grep -qx 'egress-zone=trusted' "$FAKE/fw.d/pol-eden-seats"
rm -rf "$FAKE/fw" "$FAKE/fw.d"

# The daily refresh of the package lists must not hold up setup or teardown
f=$T/free; mkdir -p "$f"; for c in systemctl dnf; do printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' $c "$f" > "$f/$c"; chmod +x "$f/$c"; done
freed() { : > "$f/calls"; PATH=$f:$PATH bash -c 'source "$1/lib/common.sh"; source "$1/lib/os.sh"; OS_FAMILY=rhel; mirror_options() { :; }; rm() { :; }; '"$1" _ "$ROOT"; head -1 "$f/calls" | grep -q '^systemctl stop dnf-makecache.service' && grep -q '^dnf ' "$f/calls"; }
t "package refresh stopped before installing" freed '_dnf install -y x'
t "package refresh stopped before removing Kubernetes" freed remove_kubernetes_packages
t "package refresh stopped before removing containerd" freed 'remove_containerd_package present'

t "scripts parse" bash -c 'cd "$1"; for f in setup.sh check-cluster.sh teardown.sh lib/*.sh install/*.sh network/*.sh lab/*.sh cluster/*.sh; do bash -n "$f" || exit 1; done' _ "$ROOT"
echo "$pass passed, $failed failed"; [ "$failed" = 0 ]
