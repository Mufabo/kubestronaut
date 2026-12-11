#!/usr/bin/env bash
# Reference solution for the Chapter 69 lab (used by the test loop).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

# Task 1: drop and httpV2, labelled with both ends' namespace and workload.
values="$(mktemp)"
trap 'rm -f "$values"' EXIT
cat >"$values" <<'YAML'
hubble:
  metrics:
    enabled:
      - "drop:labelsContext=source_namespace,source_app,destination_namespace,destination_workload"
      - "httpV2:labelsContext=source_namespace,source_app,destination_namespace,destination_workload"
YAML
helm upgrade cilium "${CHART[@]}" --reuse-values -f "$values" --timeout 10m >/dev/null
kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null

# Task 2: the drops at api, by source workload.
dropped_seen() {
  [[ -n "$(workloads 'sum by (source_app) (rate(hubble_drop_total{destination_workload="api", reason="POLICY_DENIED"}[1m]))' source_app)" ]]
}
wait_for "Prometheus to see the drops at api" 300 dropped_seen
workloads 'sum by (source_app) (rate(hubble_drop_total{destination_workload="api", reason="POLICY_DENIED"}[1m]))' source_app \
  >"${LAB_ANSWERS}/dropped"

# Task 3: the 5xx share per destination workload.
cat >"${LAB_ANSWERS}/errors.promql" <<'PROMQL'
sum by (destination_workload) (rate(hubble_http_requests_total{destination_namespace="ch69-shop", status=~"5.."}[2m]))
/
sum by (destination_workload) (rate(hubble_http_requests_total{destination_namespace="ch69-shop"}[2m]))
PROMQL

# Task 5 before Task 4: ratings' own sidecar metrics, then every p99.
kubectl -n "$MESH" patch deployment ratings --type=json \
  -p '[{"op": "remove", "path": "/spec/template/metadata/annotations/prometheus.io~1scrape"}]' >/dev/null
kubectl -n "$MESH" rollout status deployment/ratings --timeout=300s >/dev/null

# Task 4: the p99 per workload, as each destination's sidecar reports it.
cat >"${LAB_ANSWERS}/p99.promql" <<'PROMQL'
histogram_quantile(0.99, sum by (le, destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter="destination", destination_workload_namespace="ch69-mesh"}[2m])))
PROMQL
slow_seen() {
  [[ -n "$(workloads "$(cat "${LAB_ANSWERS}/p99.promql") > 500" destination_workload)" ]]
}
wait_for "a p99 above 500 ms" 300 slow_seen
workloads "$(cat "${LAB_ANSWERS}/p99.promql") > 500" destination_workload >"${LAB_ANSWERS}/slow"

all() { t1 && t2 && t3 && t4 && t5; }
wait_for "every task to pass" 300 all
