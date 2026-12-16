# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # names used by the sourcing scripts; here comes from them
# Chapter 70 lab: names and helpers shared by setup, verify, solve, and teardown.
# Sourced after tools/lib.sh and lab.env; expects $here to be the lab directory.
#   ch70-shop  (sidecars) web calls catalog, then orders; orders calls stock, then
#              payment. All run manifests/app.py. loadgen sends web a request a
#              second, for three customers in turn; client is a shell.
#   ch70-obs   jaeger, otel-collector, and tools (a shell).
# Istio has a tracing provider, lab-otel: the Collector in ch70-obs.

SHOP=ch70-shop OBS=ch70-obs
NAMESPACES=("$SHOP" "$OBS")
STATE="${here}/.state"
ISTIO_MARK="${STATE}/istio-installed"
PROVIDER=lab-otel
SERVICES=(web catalog orders stock payment)

install_istio() {
  local mesh conf
  require_cmd istioctl
  [[ "$(istioctl version --remote=false 2>/dev/null)" == *"${ISTIO_VERSION}"* ]] ||
    die "this lab needs istioctl ${ISTIO_VERSION} (versions.env); Chapter 36 shows how to install it"
  if kubectl -n istio-system get deployment istiod >/dev/null 2>&1; then
    mesh="$(kubectl -n istio-system get configmap istio -o jsonpath='{.data.mesh}' 2>/dev/null || true)"
    [[ "$mesh" == *"name: ${PROVIDER}"* ]] ||
      die "Istio is installed without this lab's tracing provider; remove it (istioctl uninstall --purge -y) and run setup again"
  else
    info "installing Istio ${ISTIO_VERSION} (istiod only, for sidecars) with the tracing provider ${PROVIDER}"
    conf="$(mktemp)"
    cat >"$conf" <<YAML
apiVersion: install.istio.io/v1alpha1
kind: IstioOperator
spec:
  profile: minimal
  meshConfig:
    enableTracing: true
    extensionProviders:
      - name: ${PROVIDER}
        opentelemetry:
          service: otel-collector.${OBS}.svc.cluster.local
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
    info "removing the Istio this lab installed"
    istioctl uninstall --purge -y >/dev/null 2>&1 || true
    remove_istio_gatewayclasses
    lab_teardown_ns istio-system
    rm -f "$ISTIO_MARK"
  fi
}

new_id() { python3 -c 'import secrets; print(secrets.token_hex(16))'; }

# jaeger <path> [<curl arguments>]: Jaeger's v3 API, asked from the tools Pod
jaeger() {
  kubectl -n "$OBS" exec deploy/tools -- curl -s --max-time 5 -G "http://jaeger:16686/api/v3$1" "${@:2}" 2>/dev/null
}
trace() { jaeger "/traces/$1"; }

# spans <python expression>: reads Jaeger's answer (OTLP JSON) on stdin. The
# expression sees S, a list of spans: svc, kind (server or client), id, parent,
# trace, ms, code (HTTP status), tags; and byid, the same by span ID. True
# exits 0; a string is printed.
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
                code=tags.get("http.status_code", ""), tags=tags))
byid = {s["id"]: s for s in S}
out = eval(sys.argv[1])
if isinstance(out, str):
    print(out)
    sys.exit(0 if out else 1)
sys.exit(0 if out else 1)' "$1" 2>/dev/null
}

# ask <curl arguments>: one request to web from the client Pod
ask() { kubectl -n "$SHOP" exec deploy/client -c shell -- curl -s --max-time 10 "$@" http://web/ 2>/dev/null; }
parent_of() { echo "traceparent: 00-$1-00f067aa0ba902b7-01"; }

# eventually <seconds> <command...>: true once the command succeeds (sidecars
# send their spans only every few seconds). Like wait_for, but never exits.
eventually() { (wait_for "a trace" "$@") >/dev/null 2>&1; }

# Task 1: a span sent to the Collector reaches Jaeger.
span_arrived() { trace "$1" | spans 'any(s["svc"] == "lab-check" for s in S)'; }
t1() {
  local id now body
  id="$(new_id)"
  now="$(date +%s)"
  body="{\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":\"lab-check\"}}]},\"scopeSpans\":[{\"spans\":[{\"traceId\":\"${id}\",\"spanId\":\"00f067aa0ba902b7\",\"name\":\"check\",\"kind\":2,\"startTimeUnixNano\":\"${now}000000000\",\"endTimeUnixNano\":\"${now}100000000\"}]}]}]}"
  kubectl -n "$OBS" exec deploy/tools -- curl -s --max-time 5 -o /dev/null http://otel-collector:4318/v1/traces \
    -H 'Content-Type: application/json' -d "$body" 2>/dev/null || return 1
  eventually 20 span_arrived "$id"
}

# Task 2: every request is traced, and the customer is on the spans. The
# requests carry the checker's trace IDs, so each one can be looked up. (The
# sidecars do not follow the caller's sampled flag below 100%.)
tagged() { # <customer> <trace id>...
  local who=$1 id; shift
  for id in "$@"; do
    trace "$id" | spans "any(s['svc'] == 'web' and s['kind'] == 'server' for s in S) and any(s['tags'].get('customer') == '${who}' for s in S)" || return 1
  done
}
t2() {
  local who ids=() id
  who="probe-${RANDOM}"
  for id in 1 2 3 4 5 6 7 8; do
    ids+=("$(new_id)")
    ask -o /dev/null -H "$(parent_of "${ids[-1]}")" -H "x-customer: ${who}" || return 1
  done
  eventually 30 tagged "$who" "${ids[@]}"
}

# Task 3: one request is one trace through all five services, and they all see
# the same request ID.
whole() {
  trace "$1" | spans '({s["svc"] for s in S if s["kind"] == "server"} >= {"web", "catalog", "orders", "stock", "payment"}
    and sum(s["parent"] not in byid for s in S) == 1)'
}
same_headers() { # <trace id> <web's answer>
  python3 - "$1" "$2" <<'PY' 2>/dev/null
import sys
rows = [dict(w.split("=", 1) for w in l.split()[1:]) | {"name": l.split()[0]} for l in sys.argv[2].splitlines()]
assert sorted(r["name"] for r in rows) == ["catalog", "orders", "payment", "stock", "web"]
assert all(r["traceparent"].split("-")[1] == sys.argv[1] for r in rows)
assert len({r["x-request-id"] for r in rows}) == 1 and rows[0]["x-request-id"] != "-"
PY
}
t3() {
  local id answer
  id="$(new_id)"
  answer="$(ask -H "$(parent_of "$id")")" || return 1
  same_headers "$id" "$answer" || return 1
  eventually 30 whole "$id"
}

answer() { tr -d '[:space:]' <"${LAB_ANSWERS}/$1" 2>/dev/null; }
# is_state <answer file> <state file>
is_state() {
  local want
  want="$(cat "${STATE}/$2" 2>/dev/null)"
  [[ -n "$want" && "$(answer "$1")" == "$want" ]]
}
t4() { is_state slow-app slow-app && is_state slow-network slow-network; }
t5() {
  local id
  is_state failing failing || return 1
  id="$(answer failing-trace)"
  [[ "$id" =~ ^[0-9a-f]{32}$ ]] || return 1
  trace "$id" | spans "any(s['svc'] == '$(cat "${STATE}/failing")' and s['kind'] == 'server' and s['code'] == '500' and s['tags'].get('customer') == 'globex' for s in S)"
}
