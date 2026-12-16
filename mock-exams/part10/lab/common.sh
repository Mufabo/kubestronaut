# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # variables come from the sourcing script and lab.env
# Shared helpers and checks for the Part X simulator. Sourced by the lab scripts.
#   p10-shop  depot (Service ports 80 and 81; nothing listens behind 81) and four
#             clients: one is refused on port 81, one is denied by a policy
#   p10-mesh  (sidecars) web calls catalog, then orders; orders calls stock, then
#             payment. One of the three leaves is slow, one fails every other
#             request once, one fails for the customer globex. refunds answers
#             503. loadgen calls web and refunds all the time.
#   p10-bank  vault and its clients: prober (a scanner) and one more are denied
#   p10-ops   three Pods that look up names; one asks for a misspelled Service
#   p10-mon   prometheus, jaeger, otel-collector, and tools (a shell)
# Istio's sidecars send their spans to jaeger directly (provider p10-jaeger).
# Hubble exports every dropped flow to denied.log on each node.

STATE="${here}/.state"
CTX=p10-a
SHOP=p10-shop MESH=p10-mesh MON=p10-mon BANK=p10-bank OPS=p10-ops
NAMESPACES=("$MON" "$SHOP" "$MESH" "$BANK" "$OPS")
PROVIDER=p10-jaeger
SERVICES=(web catalog orders stock payment)
FLOWS=/var/run/cilium/hubble
ISTIO_MARK="${STATE}/istio-installed"
COREFILE_ORIG="${STATE}/Corefile.orig"
CHART=(cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" --namespace kube-system)

cilium_cfg() { kubectl -n kube-system get configmap cilium-config -o jsonpath="{.data.$1}" 2>/dev/null; }

# hubble_settings <helm arguments>: upgrade Cilium, remove the exported files,
# and restart the agents, which open the files anew.
hubble_settings() {
  local n
  require_cmd helm
  helm upgrade cilium "${CHART[@]}" --reuse-values "$@" --timeout 10m >/dev/null 2>&1 ||
    die "helm upgrade cilium failed; run it by hand to see why"
  for n in $(kind_nodes); do
    node_exec "$n" find "$FLOWS" -name '*.log*' -delete >/dev/null 2>&1 || true
  done
  kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
  kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
}
hubble_exam() {
  info "switching Hubble's flow export on and its metrics off (Helm upgrade, then the agents restart)"
  hubble_settings --set hubble.redact.enabled=false --set-json 'hubble.metrics.enabled=[]' \
    --set hubble.export.dynamic.enabled=true \
    --set-json "hubble.export.dynamic.config.content=[{\"name\": \"denied\", \"filePath\": \"${FLOWS}/denied.log\", \"fileMaxSizeMb\": 5, \"fileMaxBackups\": 1, \"fieldMask\": [\"time\", \"node_name\", \"verdict\", \"source.labels\", \"destination.labels\"], \"includeFilters\": [{\"verdict\": [\"DROPPED\"]}]}]"
}
hubble_orig() {
  [[ -n "$(cilium_cfg hubble-metrics)" || "$(cilium_cfg hubble-redact-enabled)" == true ]] ||
    kubectl -n kube-system get configmap cilium-flowlog-config >/dev/null 2>&1 || return 0
  info "switching Hubble's flow export and metrics off (Helm upgrade, then the agents restart)"
  hubble_settings --set hubble.redact.enabled=false --set-json 'hubble.metrics.enabled=[]' \
    --set hubble.export.dynamic.enabled=false --set-json 'hubble.export.dynamic.config.content=[]'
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

# install_istio: istiod for sidecars, with jaeger as the tracing provider
# p10-jaeger, and JSON for access logs (which stay off).
install_istio() {
  local mesh conf
  require_cmd istioctl
  [[ "$(istioctl version --remote=false 2>/dev/null)" == *"${ISTIO_VERSION}"* ]] ||
    die "this exam needs istioctl ${ISTIO_VERSION} (versions.env); Chapter 36 shows how to install it"
  if kubectl -n istio-system get deployment istiod >/dev/null 2>&1; then
    mesh="$(kubectl -n istio-system get configmap istio -o jsonpath='{.data.mesh}' 2>/dev/null || true)"
    [[ "$mesh" == *"name: ${PROVIDER}"* && "$mesh" == *"accessLogEncoding: JSON"* ]] ||
      die "Istio is installed without this exam's settings; remove it (istioctl uninstall --purge -y) and run setup again"
  else
    info "installing Istio ${ISTIO_VERSION} (istiod only, for sidecars) with the tracing provider ${PROVIDER}"
    conf="$(mktemp)"
    cat >"$conf" <<YAML
apiVersion: install.istio.io/v1alpha1
kind: IstioOperator
spec:
  profile: minimal
  meshConfig:
    accessLogEncoding: JSON
    enableTracing: true
    extensionProviders:
      - name: ${PROVIDER}
        opentelemetry:
          service: jaeger.${MON}.svc.cluster.local
          port: 4317
  values:
    pilot:
      resources: {requests: {cpu: 50m, memory: 128Mi}}
    global:
      proxy:
        resources: {requests: {cpu: 10m, memory: 32Mi}}
YAML
    mkdir -p "$STATE"
    touch "$ISTIO_MARK"
    istioctl install -y -f "$conf" >/dev/null 2>&1 || { rm -f "$conf"; die "istioctl install failed; run it by hand to see why"; }
    rm -f "$conf"
  fi
  kubectl -n istio-system rollout status deployment/istiod --timeout=300s >/dev/null
}
remove_istio() {
  if [[ -f "$ISTIO_MARK" ]]; then
    info "removing the Istio this exam installed"
    istioctl uninstall --purge -y >/dev/null 2>&1 || true
    remove_istio_gatewayclasses
    lab_teardown_ns istio-system
    rm -f "$ISTIO_MARK"
  fi
}

install_prometheus() {
  info "installing Prometheus (chart ${PROMETHEUS_CHART_VERSION}, server only)"
  helm install p10 prometheus --repo https://prometheus-community.github.io/helm-charts \
    --version "$PROMETHEUS_CHART_VERSION" -n "$MON" \
    --set alertmanager.enabled=false --set kube-state-metrics.enabled=false \
    --set prometheus-pushgateway.enabled=false --set prometheus-node-exporter.enabled=false \
    --set server.persistentVolume.enabled=false --set server.fullnameOverride=prometheus \
    --set server.clusterRoleNameOverride=p10-prometheus \
    --set server.global.scrape_interval=10s --set server.global.evaluation_interval=10s \
    --timeout 5m >/dev/null
}
# remove_monitoring: the Helm release first, so its cluster-wide RBAC goes with it
remove_monitoring() {
  helm status p10 -n "$MON" >/dev/null 2>&1 && helm uninstall p10 -n "$MON" --wait >/dev/null 2>&1
  lab_teardown_ns "$MON"
}

new_id() { python3 -c 'import secrets; print(secrets.token_hex(16))'; }
word() { echo "$1-${RANDOM}${RANDOM}"; }
answer() { tr -d '[:space:]' <"${COURSE}/$1" 2>/dev/null; }
# is_state <answer file> <state file>: the answer is what setup chose
is_state() {
  local want
  want="$(cat "${STATE}/$2" 2>/dev/null)"
  [[ -n "$want" && "$(answer "$1")" == "$want" ]]
}
# eventually <seconds> <command...>: like wait_for, but false instead of an exit
eventually() { (wait_for "it" "$@") >/dev/null 2>&1; }

tools() { kubectl -n "$MON" exec deploy/tools -- "$@" 2>/dev/null; }
# mesh_curl <curl arguments>: a request from loadgen, through its sidecar
mesh_curl() { kubectl -n "$MESH" exec deploy/loadgen -c shell -- curl -s --max-time 10 "$@" 2>/dev/null; }
mesh_code() { mesh_curl -o /dev/null -w '%{http_code}' "$@"; }

# promql <query> [<unix time>]: the JSON of an instant query (an error in the
# query is an answer, too). On a small machine, Prometheus can miss its
# readiness probe for a moment while other Pods start; then it is asked again.
prom_ask() { tools curl -s --max-time 10 -G http://prometheus/api/v1/query --data-urlencode "query=$1" ${2:+--data-urlencode "time=$2"}; }
prom_up() { [[ "$(prom_ask 'vector(1)')" == *'"status":"success"'* ]]; }
promql() {
  local out
  out="$(prom_ask "$@")"
  if [[ "$out" != '{"status"'* ]]; then
    eventually 90 prom_up || return 1
    out="$(prom_ask "$@")"
  fi
  printf '%s\n' "$out"
}
# values_of <query> <label>: that label's non-empty values in the result, one line
values_of() {
  promql "$1" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(" ".join(sorted({r["metric"].get(sys.argv[1], "") for r in d["data"]["result"]} - {""})))' "$2" 2>/dev/null
}
# same_as <file> <reference query> <python check on ref>: the query in the file
# returns the reference's series (same labels) and values at the same moment;
# the reference must pass the check (ref: {frozenset(labels): value}). NaN
# series (0/0) are left out on both sides.
same_as() {
  local t got want
  [[ -s "$1" ]] || return 1
  t=$(($(date +%s) - 15))
  got="$(promql "$(cat "$1")" "$t")" || return 1
  want="$(promql "$2" "$t")" || return 1
  python3 - "$3" "$got" "$want" <<'PY' 2>/dev/null
import json, math, sys
check, got, want = sys.argv[1], json.loads(sys.argv[2]), json.loads(sys.argv[3])
def series(d):
    assert d["status"] == "success" and d["data"]["resultType"] == "vector"
    out = {frozenset(r["metric"].items()): float(r["value"][1]) for r in d["data"]["result"]}
    return {k: v for k, v in out.items() if not math.isnan(v)}
g, ref = series(got), series(want)
assert ref and eval(check)
assert set(g) == set(ref)
for k, v in ref.items():
    assert math.isclose(g[k], v, rel_tol=1e-6, abs_tol=1e-9)
PY
}

# trace <id>: one trace from Jaeger's v3 API (OTLP JSON)
trace() { tools curl -s --max-time 5 "http://jaeger:16686/api/v3/traces/$1"; }
# spans <python expression>: reads Jaeger's answer on stdin. The expression sees
# S, a list of spans (svc, kind, id, parent, trace, ms, code), and byid, the
# same by span ID. True exits 0; a string is printed.
spans() {
  python3 -c '
import json, sys
def val(v):
    return str(next(iter(v.values()), "")) if v else ""
S = []
for r in json.load(sys.stdin).get("result", {}).get("resourceSpans", []):
    svc = {a["key"]: val(a.get("value")) for a in r["resource"]["attributes"]}.get("service.name", "")
    for g in r["scopeSpans"]:
        for s in g["spans"]:
            tags = {a["key"]: val(a.get("value")) for a in s.get("attributes", [])}
            S.append(dict(svc=svc.split(".")[0], kind={2: "server", 3: "client"}.get(s.get("kind"), "other"),
                id=s["spanId"], parent=s.get("parentSpanId") or "", trace=s["traceId"],
                ms=(int(s["endTimeUnixNano"]) - int(s["startTimeUnixNano"])) / 1e6,
                code=tags.get("http.status_code", "")))
byid = {s["id"]: s for s in S}
out = eval(sys.argv[1])
if isinstance(out, str):
    print(out)
    sys.exit(0 if out else 1)
sys.exit(0 if out else 1)' "$1" 2>/dev/null
}

# Question 1: Hubble's tcp and drop metrics with the app at both ends, in
# Prometheus, and the two clients they show.
RST_BY_CLIENT="sum by (destination_app) (rate(hubble_tcp_flags_total{flag=\"RST\", source_app=\"depot\"}[2m])) > 0"
DROP_BY_CLIENT="sum by (source_app) (rate(hubble_drop_total{destination_app=\"depot\", reason=\"POLICY_DENIED\"}[2m])) > 0"
metrics_cfg_ok() {
  cilium_cfg hubble-metrics | python3 -c '
import sys
found = {}
for m in sys.stdin.read().split():
    name, _, opts = m.partition(":")
    for o in opts.split(";"):
        k, _, v = o.partition("=")
        if k == "labelsContext":
            found[name] = set(v.split(","))
sys.exit(0 if all({"source_app", "destination_app"} <= found.get(n, set()) for n in ("drop", "tcp")) else 1)' 2>/dev/null
}
# settings_kept: what the profile set is still there (an upgrade without
# --reuse-values loses it)
settings_kept() {
  local k
  for k in kube-proxy-replacement enable-gateway-api enable-l2-announcements enable-bgp-control-plane; do
    [[ "$(cilium_cfg "$k")" == true ]] || return 1
  done
}
q1() {
  metrics_cfg_ok && settings_kept || return 1
  is_state 1/refused refused && is_state 1/dropped dropped || return 1
  grep -q -w "$(cat "${STATE}/refused")" <<<"$(values_of "$RST_BY_CLIENT" destination_app)" || return 1
  grep -q -w "$(cat "${STATE}/dropped")" <<<"$(values_of "$DROP_BY_CLIENT" source_app)"
}

# Question 2: failures as the callers count them, and the share of fast answers.
# (Prometheus 3 stores the bucket le="250" as "250.0".)
ERRORS_REF='sum by (source_workload, destination_service_name) (rate(istio_requests_total{reporter="source", source_workload_namespace="p10-mesh", response_code=~"5.."}[2m]))'
FAST_REF='sum by (destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter="destination", destination_workload_namespace="p10-mesh", le="250.0"}[2m])) / sum by (destination_workload) (rate(istio_request_duration_milliseconds_count{reporter="destination", destination_workload_namespace="p10-mesh"}[2m]))'
q2() {
  same_as "${COURSE}/2/errors.promql" "$ERRORS_REF" 'len(ref) >= 2 and max(ref.values()) > 0' &&
    same_as "${COURSE}/2/fast.promql" "$FAST_REF" 'len(ref) >= 5 and min(ref.values()) < 0.5'
}

# Question 3: the Collector takes spans over HTTP and gRPC, and they reach
# Jaeger. An empty gRPC export (a frame of length 0) must be answered with
# status 0.
span_arrived() { trace "$1" | spans 'any(s["svc"] == "p10-check" for s in S)'; }
grpc_ok() {
  grep -q -i '^grpc-status: 0' <<<"$(tools sh -c 'head -c 5 /dev/zero | curl -s --max-time 5 --http2-prior-knowledge -o /dev/null -D - -H "content-type: application/grpc" -H "te: trailers" --data-binary @- http://otel-collector:4317/opentelemetry.proto.collector.trace.v1.TraceService/Export')"
}
q3() {
  local id now body
  grpc_ok || return 1
  id="$(new_id)"
  now="$(date +%s)"
  body="{\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":\"p10-check\"}}]},\"scopeSpans\":[{\"spans\":[{\"traceId\":\"${id}\",\"spanId\":\"00f067aa0ba902b7\",\"name\":\"check\",\"kind\":2,\"startTimeUnixNano\":\"${now}000000000\",\"endTimeUnixNano\":\"${now}100000000\"}]}]}]}"
  tools curl -sf --max-time 5 -o /dev/null http://otel-collector:4318/v1/traces -H 'Content-Type: application/json' -d "$body" || return 1
  eventually 20 span_arrived "$id"
}

# Question 4: sampling stays at 25%, and all five services see one trace ID and
# one request ID, so that every sidecar decides the same.
sampling_kept() {
  kubectl -n "$MESH" get telemetry tracing -o json 2>/dev/null | python3 -c '
import json, sys
t = json.load(sys.stdin)["spec"]["tracing"]
assert len(t) == 1 and t[0]["randomSamplingPercentage"] == 25
assert t[0]["providers"] == [{"name": sys.argv[1]}]' "$PROVIDER" 2>/dev/null
}
q4() {
  local id reply
  sampling_kept || return 1
  id="$(new_id)"
  reply="$(mesh_curl -H "traceparent: 00-${id}-00f067aa0ba902b7-01" http://web/)" || return 1
  python3 - "$id" "$reply" <<'PY' 2>/dev/null
import sys
rows = [dict(w.split("=", 1) for w in l.split()[1:]) | {"name": l.split()[0]} for l in sys.argv[2].splitlines()]
assert sorted(r["name"] for r in rows) == ["catalog", "orders", "payment", "stock", "web"]
assert all(r["traceparent"].split("-")[1] == sys.argv[1] for r in rows)
assert len({r["x-request-id"] for r in rows}) == 1 and rows[0]["x-request-id"] != "-"
PY
}

# Question 5: the slow service, the retried one, and a trace that shows a retry:
# two server spans of that service under one client span.
q5() {
  local id
  is_state 5/slow slow && is_state 5/retried retried || return 1
  id="$(answer 5/retried-trace)"
  [[ "$id" =~ ^[0-9a-f]{32}$ ]] || return 1
  trace "$id" | spans "any(len([s for s in S if s['kind'] == 'server' and s['svc'] == '$(cat "${STATE}/retried")' and s['parent'] == c['id']]) >= 2 for c in S if c['kind'] == 'client')"
}

# Question 6: what the nodes exported in the last 20 seconds.
exported() {
  local n
  for n in $(kind_nodes); do node_exec "$n" tail -n 2000 "${FLOWS}/denied.log" 2>/dev/null || true; done
}
export_ok() {
  exported | python3 -c '
import datetime, json, sys
now = datetime.datetime.now(datetime.timezone.utc)
recent = []
for line in sys.stdin:
    try:
        row = json.loads(line)
        t = row.get("time") or row["flow"]["time"]
    except (ValueError, KeyError):
        continue
    if (now - datetime.datetime.fromisoformat(t[:19] + "+00:00")).total_seconds() < 20:
        recent.append(row["flow"])
assert recent
for f in recent:
    src, dst = f["source"], f["destination"]
    assert f["verdict"] == "DROPPED" and f["time"] and f["drop_reason_desc"]
    assert dst["namespace"] == "p10-bank" and dst["pod_name"]
    assert src["namespace"] and src["pod_name"] and not src["pod_name"].startswith("prober-")
    assert f["l4"]["TCP"]["destination_port"]' 2>/dev/null
}
q6() { is_state 6/denied denied && eventually 30 export_ok; }

# Question 7: only loadgen's sidecar logs, and only failures, as JSON; refunds
# works again.
logs_of() { kubectl -n "$MESH" logs "$1" -c istio-proxy --since=60s 2>/dev/null; }
logged() { # <word>: loadgen's sidecar logged the request as JSON, with its status
  logs_of deploy/loadgen | W="$1" python3 -c '
import json, os, sys
rows = [json.loads(l) for l in sys.stdin if os.environ["W"] in l]
assert rows and all(int(r["response_code"]) >= 500 for r in rows)' 2>/dev/null
}
q7() {
  local good bad
  is_state 7/flag flag || return 1
  [[ "$(mesh_code http://refunds/)" == 200 ]] || return 1
  good="$(word ok)" bad="$(word bad)"
  [[ "$(mesh_code "http://catalog/${good}")" == 200 ]] || return 1
  [[ "$(mesh_code -H 'x-customer: globex' "http://web/${bad}")" == 500 ]] || return 1
  eventually 20 logged "$bad" || return 1
  ! grep -q "$good" <<<"$(logs_of deploy/loadgen)" || return 1
  ! grep -q -e "$good" -e "$bad" <<<"$(logs_of deploy/web; logs_of deploy/catalog)"
}

# Question 8: every CoreDNS replica logs a name that does not exist, and not a
# lookup that works.
dig_at() { tools dig +short +tries=1 +time=2 "$@" </dev/null; }
denials_only() {
  local name ip me wrong out
  me="$(kubectl -n "$MON" get pods -l app=tools -o jsonpath='{.items[0].status.podIP}')"
  while read -r name ip; do
    wrong="$(word nothere)"
    [[ -n "$(dig_at "@${ip}" "vault.${BANK}.svc.cluster.local" A)" ]] || return 1
    dig_at "@${ip}" "${wrong}.${BANK}.svc.cluster.local" A >/dev/null || return 1
    out="$(kubectl -n kube-system logs "$name" --since=5s 2>/dev/null)"
    grep -q "${wrong}.*NXDOMAIN" <<<"$out" || return 1
    ! grep -q -F -e "${me}:" <<<"$(grep -F "\"A IN vault.${BANK}.svc" <<<"$out")" || return 1
  done < <(coredns_pods)
}
q8() {
  grep -q -E '^[[:space:]]*log([[:space:]]|$)' <<<"$(corefile)" || return 1
  is_state 8/client lost && is_state 8/service wrong-name || return 1
  eventually 120 denials_only
}
