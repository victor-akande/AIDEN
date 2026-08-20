#!/bin/bash
# Logic tests. They use a fake kubectl, so they never touch a real cluster.
# Needs bash, jq and python3. Run: tests/run.sh
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export LABS_DIR=$T/labs FAKE=$T/fake PATH=$T/bin:$PATH KUBECONFIG=/dev/null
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
  "get kubevirt") f=kubevirt.json;; "get cm") f=cm.json;; "get ciliumloadbalancerippools.cilium.io") f=pools.json;;
  "get ciliuml2announcementpolicies.cilium.io") f=none.json;;
  *) exit 0;;
esac
if [ -f "$FAKE/$f" ]; then cat "$FAKE/$f"; else echo '{"items":[]}'; fi
K
printf '#!/bin/bash\nexit 0\n' > "$T/bin/arping"; chmod +x "$T/bin/"*
echo '{"status":{"phase":"Deployed"}}' > "$FAKE/kubevirt.json"
echo '{"data":{"enable-l2-announcements":"true"}}' > "$FAKE/cm.json"
node() { echo '{"items":[{"metadata":{"name":"n1"},"spec":{},"status":{"addresses":[{"type":"InternalIP","address":"192.0.2.1"}],"allocatable":{"memory":"'"$1"'","pods":"110"}}}]}' > "$FAKE/nodes.json"; }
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
t "failed create writes nothing" test ! -e "$LABS_DIR/three/lab.env"
t "grow keeps addresses" "$C" two --seats 3 --yes
t "grown addresses" eq "$(eps two)" "192.0.2.15 192.0.2.16 192.0.2.17 "
t "ports" "$C" ports --seats 2 --access nodeport --nodeport-start 32766 --yes
t "ports given" eq "$(eps ports)" "32766 32767 "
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

t "scripts parse" bash -c 'cd "$1"; for f in setup.sh teardown.sh lib/*.sh install/*.sh network/*.sh lab/*.sh; do bash -n "$f" || exit 1; done' _ "$ROOT"
echo "$pass passed, $failed failed"; [ "$failed" = 0 ]
