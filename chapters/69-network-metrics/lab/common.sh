# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # names used by the sourcing scripts; here comes from them
# Chapter 69 lab: names and helpers shared by setup, verify, solve, and teardown.
# Sourced after tools/lib.sh and lab.env; expects $here to be the lab directory.
#   ch69-shop  api and pay (agnhost, Services on port 80), and the clients web,
#              cart, search, and ads, which call both all the time. The
#              CiliumNetworkPolicies api and pay put their traffic through
#              Cilium's HTTP proxy; api turns one client away.
#   ch69-mesh  catalog, reviews, and ratings (sidecars), and loadgen, which calls
#              them all the time; one of catalog and reviews is slow.
#   ch69-mon   Prometheus (Helm release prometheus), scraping every 10 seconds.

SHOP=ch69-shop MESH=ch69-mesh MON=ch69-mon
NAMESPACES=("$SHOP" "$MESH" "$MON")
STATE="${here}/.state"
ISTIO_MARK="${STATE}/istio-installed"
CHART=(cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" --namespace kube-system)

cilium_cfg() { kubectl -n kube-system get configmap cilium-config -o jsonpath="{.data.$1}" 2>/dev/null; }

# hubble_metrics_off: no Hubble metrics, as the profile installs Cilium. An
# empty list, not null: with --reuse-values, null leaves the old list in place.
hubble_metrics_off() {
  [[ -n "$(cilium_cfg hubble-metrics)" ]] || return 0
  require_cmd helm
  info "switching Hubble's metrics off (Helm upgrade, then the agents restart)"
  helm upgrade cilium "${CHART[@]}" --reuse-values --set-json 'hubble.metrics.enabled=[]' --timeout 10m >/dev/null
  kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
  kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
}

install_istio() {
  require_cmd istioctl
  [[ "$(istioctl version --remote=false 2>/dev/null)" == *"${ISTIO_VERSION}"* ]] ||
    die "this lab needs istioctl ${ISTIO_VERSION} (versions.env); Chapter 36 shows how to install it"
  if ! kubectl -n istio-system get deployment istiod >/dev/null 2>&1; then
    info "installing Istio ${ISTIO_VERSION} (minimal profile: istiod only, for sidecars)"
    istioctl install -y --set profile=minimal \
      --set values.pilot.resources.requests.cpu=50m --set values.pilot.resources.requests.memory=128Mi \
      --set values.global.proxy.resources.requests.cpu=10m --set values.global.proxy.resources.requests.memory=32Mi \
      >/dev/null 2>&1 || die "istioctl install failed; run it by hand to see why"
    mkdir -p "$STATE"
    touch "$ISTIO_MARK"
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

# remove_monitoring: the Helm releases in ch69-mon (the walkthrough's Grafana
# too), so their cluster-wide RBAC goes with them, then the namespace.
remove_monitoring() {
  local r
  for r in prometheus grafana; do
    helm status "$r" -n "$MON" >/dev/null 2>&1 && helm uninstall "$r" -n "$MON" --wait >/dev/null 2>&1
  done
  lab_teardown_ns "$MON"
}

install_prometheus() {
  info "installing Prometheus (chart ${PROMETHEUS_CHART_VERSION}, server only)"
  helm install prometheus prometheus --repo https://prometheus-community.github.io/helm-charts \
    --version "$PROMETHEUS_CHART_VERSION" -n "$MON" \
    --set alertmanager.enabled=false --set kube-state-metrics.enabled=false \
    --set prometheus-pushgateway.enabled=false --set prometheus-node-exporter.enabled=false \
    --set server.persistentVolume.enabled=false \
    --set server.global.scrape_interval=10s --set server.global.evaluation_interval=10s \
    --wait --timeout 5m >/dev/null
}

# promql <query> [<unix time>]: the JSON of an instant query, from inside the Prometheus Pod
promql() {
  local q
  q="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$1")"
  kubectl -n "$MON" exec deploy/prometheus-server -c prometheus-server -- \
    wget -qO- "http://localhost:9090/api/v1/query?query=${q}${2:+&time=$2}" 2>/dev/null
}

# workloads <query> <label>: the non-empty values of that label in the query's result, sorted, one line
workloads() {
  promql "$1" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(" ".join(sorted({r["metric"].get(sys.argv[1], "") for r in d["data"]["result"]} - {""})))' "$2" 2>/dev/null
}

# same_as <file> <reference query> <python check on ref>: the query in the file
# returns exactly the reference's series (same label sets) with the same values,
# both evaluated at the same moment; the reference must pass the check
# (ref: {frozenset(labels): value}). Series that are NaN are left out on both
# sides: right after the agents restart, Hubble can export a series without a
# workload whose counter never grows, and its ratio stays 0/0.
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
    w = g[k]
    assert math.isclose(v, w, rel_tol=1e-6, abs_tol=1e-9)
PY
}

ERRORS_REF='sum by (destination_workload) (rate(hubble_http_requests_total{destination_namespace="ch69-shop", status=~"5.."}[2m])) / sum by (destination_workload) (rate(hubble_http_requests_total{destination_namespace="ch69-shop"}[2m]))'
P99_REF='histogram_quantile(0.99, sum by (le, destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter="destination", destination_workload_namespace="ch69-mesh"}[2m])))'

hubble_cfg_ok() {
  cilium_cfg hubble-metrics | python3 -c '
import sys
want = {"source_namespace", "source_app", "destination_namespace", "destination_workload"}
found = {}
for m in sys.stdin.read().split():
    name, _, opts = m.partition(":")
    for o in opts.split(";"):
        k, _, v = o.partition("=")
        if k == "labelsContext":
            found[name] = set(v.split(","))
sys.exit(0 if all(want <= found.get(n, set()) for n in ("drop", "httpV2")) else 1)' 2>/dev/null
}
t1() {
  hubble_cfg_ok || return 1
  [[ "$(workloads 'sum by (destination_workload) (rate(hubble_http_requests_total{destination_namespace="ch69-shop", source_app="web"}[1m]))' destination_workload)" == "api pay" ]] || return 1
  [[ -n "$(workloads 'sum by (source_app) (rate(hubble_drop_total{destination_namespace="ch69-shop", destination_workload="api", source_app!=""}[1m]))' source_app)" ]]
}
t2() { [[ "$(tr -d '[:space:]' <"${LAB_ANSWERS}/dropped" 2>/dev/null)" == "$(cat "${STATE}/dropped" 2>/dev/null)" ]]; }
t3() { same_as "${LAB_ANSWERS}/errors.promql" "$ERRORS_REF" 'len(ref) == 2'; }
t4() {
  local slow
  slow="$(cat "${STATE}/slow" 2>/dev/null)"
  [[ -n "$slow" && "$(tr -d '[:space:]' <"${LAB_ANSWERS}/slow" 2>/dev/null)" == "$slow" ]] || return 1
  same_as "${LAB_ANSWERS}/p99.promql" "$P99_REF" "ref.get(frozenset({('destination_workload', '${slow}')}), 0) > 500"
}
t5() {
  [[ "$(workloads 'sum by (destination_workload) (rate(istio_requests_total{reporter="destination", destination_workload="ratings"}[1m]) > 0)' destination_workload)" == ratings ]] || return 1
  kubectl -n "$MESH" get pods -l app=ratings -o json 2>/dev/null | python3 -c '
import json, sys
pods = [p for p in json.load(sys.stdin)["items"] if not p["metadata"].get("deletionTimestamp")]
assert pods
for p in pods:
    assert "istio-proxy" in [c["name"] for c in p["spec"]["containers"] + p["spec"].get("initContainers", [])]
    assert p["metadata"].get("annotations", {}).get("prometheus.io/scrape") == "true"' 2>/dev/null
}
