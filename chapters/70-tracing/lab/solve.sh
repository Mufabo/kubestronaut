#!/usr/bin/env bash
# Reference solution for the Chapter 70 lab (used by the test loop).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

# Task 1: Jaeger takes OTLP over gRPC on 4317, without TLS.
kubectl -n "$OBS" apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: otel-collector}
data:
  config.yaml: |
    receivers:
      otlp:
        protocols:
          grpc: {endpoint: 0.0.0.0:4317}
          http: {endpoint: 0.0.0.0:4318}
    exporters:
      otlp_grpc/jaeger:
        endpoint: jaeger:4317
        tls: {insecure: true}
        sending_queue:
          batch: {flush_timeout: 1s}
    service:
      pipelines:
        traces:
          receivers: [otlp]
          exporters: [otlp_grpc/jaeger]
YAML
kubectl -n "$OBS" rollout restart deployment/otel-collector >/dev/null
kubectl -n "$OBS" rollout status deployment/otel-collector --timeout=200s >/dev/null

# Task 2: trace everything, with the customer on the spans.
telemetry() {
  kubectl -n "$SHOP" apply -f - <<'YAML'
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata: {name: tracing}
spec:
  tracing:
    - providers: [{name: lab-otel}]
      randomSamplingPercentage: 100
      customTags:
        customer:
          header: {name: x-customer, defaultValue: none}
YAML
}
wait_for "istiod to accept the Telemetry" 60 telemetry

# Task 3: web and orders, the two services that call others, pass the headers on.
kubectl -n "$SHOP" set env deployment/web deployment/orders FORWARD=x-request-id,traceparent,tracestate,x-customer >/dev/null
kubectl -n "$SHOP" rollout status deployment --timeout=200s >/dev/null

wait_for "tracing, tags, and whole traces" 240 t3
wait_for "the customer on every trace" 240 t2

# Task 4: one request without a customer, and what each call to a leaf shows:
# the longest server span, and the largest gap between client and server span.
id="$(new_id)"
ask -o /dev/null -H "$(parent_of "$id")"
wait_for "that request's trace" 60 whole "$id"
leaf='[s for s in S if s["kind"] == "server" and s["svc"] in ("catalog", "stock", "payment")]'
trace "$id" | spans "max(${leaf}, key=lambda s: s['ms'])['svc']" >"${LAB_ANSWERS}/slow-app"
trace "$id" | spans "max(${leaf}, key=lambda s: byid[s['parent']]['ms'] - s['ms'])['svc']" >"${LAB_ANSWERS}/slow-network"

# Task 5: one of globex's failed requests; the failing span with no failing child.
search() {
  jaeger /traces --data-urlencode "query.service_name=web.${SHOP}" --data-urlencode "query.num_traces=5" \
    --data-urlencode "query.start_time_min=$(date -u -d '-10 minutes' +%Y-%m-%dT%H:%M:%SZ)" \
    --data-urlencode "query.start_time_max=$(date -u -d '+1 minute' +%Y-%m-%dT%H:%M:%SZ)" \
    --data-urlencode 'query.attributes={"customer":"globex","error":"true"}'
}
first='next((s for s in S if s["kind"] == "server" and s["code"] == "500" and s["tags"].get("customer") == "globex" and not any(c["parent"] == s["id"] and c["code"] == "500" for c in S) and s["svc"] in ("catalog", "stock", "payment")), None)'
found() { search | spans "(${first} or {}).get('svc', '')"; }
wait_for "one of globex's failed requests" 120 found
search >"${STATE}/globex.json"
spans "(${first})['svc']" <"${STATE}/globex.json" >"${LAB_ANSWERS}/failing"
spans "(${first})['trace']" <"${STATE}/globex.json" >"${LAB_ANSWERS}/failing-trace"
rm -f "${STATE}/globex.json"

all() { t1 && t2 && t3 && t4 && t5; }
wait_for "every task to pass" 180 all
