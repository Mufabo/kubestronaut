# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # names used by the sourcing scripts; here comes from them
# Chapter 71 lab: names and helpers shared by setup, verify, solve, and teardown.
# Sourced after tools/lib.sh and lab.env; expects $here to be the lab directory.
#   ch71-bank  db (ports 8080 and 9090, policies db-clients and legacy-access) and
#              api (HTTP goes through Cilium's proxy); web, batch, report, backup,
#              and monitor call them all the time: one is denied, one still uses
#              legacy-access, and one sends data out in DNS names. tools is a shell.
#   ch71-shop  (sidecars) cart works; pay, mail, and search answer 503, each for
#              another reason. loadgen calls all four; client is a shell. prober
#              and ledger (no sidecars) make denied connections of their own.
# Hubble exports every flow to FLOWS/all.log on each node.

BANK=ch71-bank SHOP=ch71-shop
NAMESPACES=("$BANK" "$SHOP")
STATE="${here}/.state"
ISTIO_MARK="${STATE}/istio-installed"
COREFILE_ORIG="${STATE}/Corefile.orig"
FLOWS=/var/run/cilium/hubble
CHART=(cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" --namespace kube-system)
CLIENTS=(batch report backup monitor)

cilium_cfg() { kubectl -n kube-system get configmap cilium-config -o jsonpath="{.data.$1}" 2>/dev/null; }

# hubble_settings <helm arguments>: upgrade Cilium, remove the exported files,
# and restart the agents, which open the files anew.
hubble_settings() {
  local n
  require_cmd helm
  helm upgrade cilium "${CHART[@]}" --reuse-values "$@" --timeout 10m >/dev/null 2>&1 || die "helm upgrade cilium failed; run it by hand to see why"
  for n in $(kind_nodes); do
    node_exec "$n" find "$FLOWS" -name '*.log*' -delete >/dev/null 2>&1 || true
  done
  kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
  kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
}
hubble_lab() {
  info "switching Hubble's flow export on (Helm upgrade, then the agents restart)"
  hubble_settings --set hubble.redact.enabled=false --set hubble.export.dynamic.enabled=true \
    --set-json "hubble.export.dynamic.config.content=[{\"name\": \"all\", \"filePath\": \"${FLOWS}/all.log\", \"fileMaxSizeMb\": 2, \"fileMaxBackups\": 1}]"
}
hubble_orig() {
  [[ "$(cilium_cfg hubble-redact-enabled)" == true ]] || kubectl -n kube-system get configmap cilium-flowlog-config >/dev/null 2>&1 || return 0
  info "switching Hubble's flow export and redaction off (Helm upgrade, then the agents restart)"
  hubble_settings --set hubble.redact.enabled=false --set hubble.export.dynamic.enabled=false \
    --set-json 'hubble.export.dynamic.config.content=[]'
}

corefile() { kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null; }
set_corefile() { # <file>
  kubectl -n kube-system create configmap coredns --from-file=Corefile="$1" --dry-run=client -o yaml | kubectl replace -f - >/dev/null
  kubectl -n kube-system rollout restart deployment coredns >/dev/null
  kubectl -n kube-system rollout status deployment coredns --timeout=180s >/dev/null
  wait_for "the old CoreDNS Pods to be gone" 120 coredns_settled
}
save_corefile() {
  mkdir -p "$STATE"
  [[ -s "$COREFILE_ORIG" ]] || corefile >"$COREFILE_ORIG"
  [[ -s "$COREFILE_ORIG" ]] || die "could not read the Corefile from kube-system/coredns"
}
restore_corefile() {
  [[ -s "$COREFILE_ORIG" ]] || return 0
  if [[ "$(corefile)" != "$(cat "$COREFILE_ORIG")" ]]; then
    info "restoring the cluster's original Corefile"
    set_corefile "$COREFILE_ORIG"
  fi
}
# coredns_pods: "name ip" of every CoreDNS Pod that runs and is not shutting down
coredns_pods() {
  kubectl -n kube-system get pods -l k8s-app=kube-dns -o json 2>/dev/null | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    if not p["metadata"].get("deletionTimestamp") and p["status"].get("phase") == "Running":
        print(p["metadata"]["name"], p["status"].get("podIP", ""))'
}
coredns_settled() { [[ "$(coredns_pods | wc -l)" -eq "$(kubectl -n kube-system get pods -l k8s-app=kube-dns -o name | wc -l)" ]]; }

install_istio() {
  local mesh
  require_cmd istioctl
  [[ "$(istioctl version --remote=false 2>/dev/null)" == *"${ISTIO_VERSION}"* ]] ||
    die "this lab needs istioctl ${ISTIO_VERSION} (versions.env); Chapter 36 shows how to install it"
  if kubectl -n istio-system get deployment istiod >/dev/null 2>&1; then
    mesh="$(kubectl -n istio-system get configmap istio -o jsonpath='{.data.mesh}' 2>/dev/null || true)"
    [[ "$mesh" == *"accessLogEncoding: JSON"* && "$mesh" != *"accessLogFile: /"* ]] ||
      die "Istio is installed with other access log settings than this lab needs; remove it (istioctl uninstall --purge -y) and run setup again"
  else
    info "installing Istio ${ISTIO_VERSION} (istiod only, for sidecars; access logs off, JSON when switched on)"
    mkdir -p "$STATE"
    touch "$ISTIO_MARK"
    istioctl install -y --set profile=minimal --set meshConfig.accessLogEncoding=JSON \
      --set values.pilot.resources.requests.cpu=50m --set values.pilot.resources.requests.memory=128Mi \
      --set values.global.proxy.resources.requests.cpu=10m --set values.global.proxy.resources.requests.memory=32Mi \
      >/dev/null 2>&1 || die "istioctl install failed; run it by hand to see why"
  fi
  kubectl -n istio-system rollout status deployment/istiod --timeout=300s >/dev/null
}
remove_istio() {
  if [[ -f "$ISTIO_MARK" ]]; then
    info "removing the Istio this lab installed"
    istioctl uninstall --purge -y >/dev/null 2>&1 || true
    remove_istio_gatewayclasses
    lab_teardown_ns istio-system
    rm -f "$ISTIO_MARK"
  fi
}

# flows <hubble observe arguments>: JSON flows from every node, through the Relay
flows() {
  local relay
  relay="$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')"
  kubectl -n kube-system exec daemonset/cilium -c cilium-agent -- hubble observe --server "${relay}:80" -o jsonpb "$@" 2>/dev/null
}

# eventually <seconds> <command...>: like wait_for, but false instead of an exit.
eventually() { (wait_for "a log line" "$@") >/dev/null 2>&1; }
word() { echo "$1-${RANDOM}${RANDOM}"; }

# Task 1: what the nodes exported in the last 20 seconds: denied.log has the
# connections denied to Pods in ch71-bank, with the fields asked for and
# nothing else, and all.log has nothing.
exported() { # <file>
  local n
  for n in $(kind_nodes); do node_exec "$n" tail -n 3000 "${FLOWS}/$1" 2>/dev/null || true; done
}
export_ok() {
  { exported denied.log; echo ---; exported all.log; } | python3 -c '
import datetime, json, sys
now = datetime.datetime.now(datetime.timezone.utc)
def age(t):
    return (now - datetime.datetime.fromisoformat(t[:19] + "+00:00")).total_seconds()
denied, every = sys.stdin.read().split("---\n")
recent = []
for part in (denied, every):
    rows = []
    for line in part.splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if age(row.get("time") or row["flow"]["time"]) < 20:
            rows.append(row["flow"])
    recent.append(rows)
assert recent[0] and not recent[1]
for f in recent[0]:
    src, dst = f["source"], f["destination"]
    assert f["verdict"] == "DROPPED" and dst["namespace"] == "ch71-bank"
    assert f["time"] and src["namespace"] and src["pod_name"] and dst["pod_name"]
    assert f["l4"]["TCP"]["destination_port"]
    assert "labels" not in src and "labels" not in dst' 2>/dev/null
}
t1() {
  [[ -n "$(exported denied.log)" ]] || return 1
  eventually 30 export_ok
}

answer() { tr -d '[:space:]' <"${LAB_ANSWERS}/$1" 2>/dev/null; }
# is_state <name>: the answer file says what setup chose
is_state() {
  local want
  want="$(cat "${STATE}/$1" 2>/dev/null)"
  [[ -n "$want" && "$(answer "$1")" == "$want" ]]
}
t2() { is_state denied && is_state legacy; }

# Task 3: Hubble has the request, without its query string.
redacted() { # <path> <secret>
  local out
  out="$(flows --protocol http --to-label app=api --namespace "$BANK" --last 60)"
  grep -q "$1" <<<"$out" && ! grep -q "$2" <<<"$out"
}
t3() {
  local path secret
  path="$(word check)" secret="$(word secret)"
  kubectl -n "$BANK" exec deploy/tools -- curl -s -o /dev/null --max-time 5 "http://api/${path}?token=${secret}" || return 1
  eventually 15 redacted "$path" "$secret"
}

# Task 4: the sidecars on both sides log a 500 as JSON, and neither a 200 nor a 404.
mesh_get() { kubectl -n "$SHOP" exec deploy/client -c shell -- curl -s -o /dev/null --max-time 5 "http://cart/$1"; }
access_logs() {
  kubectl -n "$SHOP" logs "$1" -c istio-proxy --since=60s 2>/dev/null
}
logged() { # <path word> <status>: both sidecars logged it as JSON
  local d
  for d in deploy/client deploy/backend; do
    access_logs "$d" | W="$1" python3 -c '
import json, os, sys
rows = []
for line in sys.stdin:
    if os.environ["W"] in line:
        rows.append(json.loads(line))
assert rows and all(str(r["response_code"]) == "500" for r in rows)' 2>/dev/null || return 1
  done
}
flags_ok() {
  python3 - "${LAB_ANSWERS}/flags" "${STATE}/flags" <<'PY' 2>/dev/null
import sys
got, want = (sorted(tuple(l.split()) for l in open(f) if l.strip()) for f in sys.argv[1:])
assert got == want
PY
}
t4() {
  local good missing bad
  kubectl -n "$SHOP" get telemetry -o name 2>/dev/null | grep -c . >/dev/null || return 1
  good="$(word ok)" missing="$(word missing)" bad="$(word bad)"
  mesh_get "$good" || return 1
  mesh_get "echo?code=404&msg=${missing}" || return 1
  mesh_get "echo?code=500&msg=${bad}" || return 1
  eventually 20 logged "$bad" || return 1
  ! grep -q -e "$good" -e "$missing" <<<"$(access_logs deploy/client; access_logs deploy/backend)" || return 1
  flags_ok
}

# Task 5: every CoreDNS replica logs a lookup that fails, and not one that works.
tools_dig() { kubectl -n "$BANK" exec deploy/tools -- dig +short +tries=1 +time=2 "$@" </dev/null 2>/dev/null; }
failures_only() {
  local name ip me word out
  me="$(kubectl -n "$BANK" get pods -l app=tools -o jsonpath='{.items[0].status.podIP}')"
  while read -r name ip; do
    word="$(word nothere)"
    [[ -n "$(tools_dig "@${ip}" "db.${BANK}.svc.cluster.local" A)" ]] || return 1
    tools_dig "@${ip}" "${word}.${BANK}.svc.cluster.local" A >/dev/null || return 1
    out="$(kubectl -n kube-system logs "$name" --since=5s 2>/dev/null)"
    grep -q "${word}.*NXDOMAIN" <<<"$out" || return 1
    ! grep -q -F -e "${me}:" <<<"$(grep -F '"A IN db.' <<<"$out")" || return 1
  done < <(coredns_pods)
}
t5() {
  grep -q -E '^[[:space:]]*log([[:space:]]|$)' <<<"$(corefile)" || return 1
  is_state tunnel || return 1
  eventually 120 failures_only
}
