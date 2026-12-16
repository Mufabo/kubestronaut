#!/usr/bin/env bash
# Reference solution for the Part X simulator (used by the test loop).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

# Question 2: the two queries.
cat >"${COURSE}/2/errors.promql" <<'PROMQL'
sum by (source_workload, destination_service_name) (
  rate(istio_requests_total{reporter="source", source_workload_namespace="p10-mesh", response_code=~"5.."}[2m])
)
PROMQL
cat >"${COURSE}/2/fast.promql" <<'PROMQL'
sum by (destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter="destination", destination_workload_namespace="p10-mesh", le="250.0"}[2m]))
/
sum by (destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter="destination", destination_workload_namespace="p10-mesh", le="+Inf"}[2m]))
PROMQL

# Question 3: the gRPC receiver, and the exporter in the pipeline.
kubectl -n "$MON" apply -f - >/dev/null <<'YAML'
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
kubectl -n "$MON" rollout restart deployment/otel-collector >/dev/null
kubectl -n "$MON" rollout status deployment/otel-collector --timeout=200s >/dev/null

# Question 4: web and orders, the two services that call others, pass on the request ID.
kubectl -n "$MESH" set env deployment/web deployment/orders FORWARD=x-request-id,traceparent,tracestate,x-customer >/dev/null
kubectl -n "$MESH" rollout status deployment --timeout=200s >/dev/null

# Question 5: look through web's recent traces.
recent() {
  tools curl -s --max-time 10 -G http://jaeger:16686/api/v3/traces \
    --data-urlencode "query.service_name=web.${MESH}" --data-urlencode "query.num_traces=20" \
    --data-urlencode "query.start_time_min=$(date -u -d '-5 minutes' +%Y-%m-%dT%H:%M:%SZ)" \
    --data-urlencode "query.start_time_max=$(date -u -d '+1 minute' +%Y-%m-%dT%H:%M:%SZ)"
}
leaves='[s for s in S if s["kind"] == "server" and s["svc"] in ("catalog", "stock", "payment")]'
again="next((s for s in ${leaves} if s['parent'] in byid and len([t for t in ${leaves} if t['parent'] == s['parent']]) > 1), {})"
retry_seen() { recent | spans "(${again}).get('trace', '')"; }
wait_for "a trace with a retry" 180 retry_seen
recent >"${STATE}/recent.json"
spans "max(${leaves}, key=lambda s: s['ms'])['svc']" <"${STATE}/recent.json" >"${COURSE}/5/slow"
spans "(${again})['svc']" <"${STATE}/recent.json" >"${COURSE}/5/retried"
spans "(${again})['trace']" <"${STATE}/recent.json" >"${COURSE}/5/retried-trace"
rm -f "${STATE}/recent.json"

# Question 7: loadgen's access log first, then what it says about refunds.
telemetry() {
  kubectl -n "$MESH" apply -f - <<'YAML'
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata: {name: access-logs}
spec:
  selector: {matchLabels: {app: loadgen}}
  accessLogging:
    - providers: [{name: envoy}]
      filter: {expression: "response.code >= 500"}
YAML
}
wait_for "istiod to accept the Telemetry" 60 telemetry
flag() {
  logs_of deploy/loadgen | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin if l.startswith("{")]
print([r for r in rows if r["authority"] == "refunds"][-1]["response_flags"])' >"${COURSE}/7/flag" 2>/dev/null
}
wait_for "a failed request to refunds in the access log" 90 flag
case "$(answer 7/flag)" in
  UH) kubectl -n "$MESH" patch service refunds --type=merge -p '{"spec": {"selector": {"app": "refunds"}}}' >/dev/null ;;
  NC) kubectl -n "$MESH" delete virtualservice refunds >/dev/null ;;
  *) die "unexpected response flag for refunds: $(answer 7/flag)" ;;
esac

# Question 8: CoreDNS logs what does not exist; the name that fails in
# svc.cluster.local is the misspelled one, and the address leads to the Pod.
new="$(mktemp)"
corefile | python3 -c '
import sys
s = sys.stdin.read()
print(s.replace("    errors\n", "    errors\n    log . {\n        class denial\n    }\n", 1), end="")' >"$new"
set_corefile "$new"
rm -f "$new"
lost() {
  local ip name
  read -r ip name < <(kubectl -n kube-system logs -l k8s-app=kube-dns --tail=400 |
    sed -n "s/^\[INFO\] \([0-9.]*\):.*\"A IN \([^. ]*\)\.${BANK}\.svc\.cluster\.local\. .* NXDOMAIN .*/\1 \2/p" | grep -v nothere | tail -1)
  [[ -n "$ip" && -n "$name" ]] || return 1
  echo "$name" >"${COURSE}/8/service"
  kubectl -n "$OPS" get pods -o json | IP="$ip" python3 -c '
import json, os, sys
for p in json.load(sys.stdin)["items"]:
    if p["status"].get("podIP") == os.environ["IP"]:
        print(p["metadata"]["labels"]["app"])' | grep . >"${COURSE}/8/client"
}
wait_for "a lookup of the misspelled Service in CoreDNS's log" 90 lost

# Questions 1 and 6: both are Cilium's Helm values, so one upgrade and one
# restart of the agents.
values="$(mktemp)"
cat >"$values" <<'YAML'
hubble:
  metrics:
    enabled:
      - "tcp:labelsContext=source_namespace,source_app,destination_namespace,destination_app"
      - "drop:labelsContext=source_namespace,source_app,destination_namespace,destination_app"
  export:
    dynamic:
      enabled: true
      config:
        content:
          - name: denied
            filePath: /var/run/cilium/hubble/denied.log
            fileMaxSizeMb: 5
            fileMaxBackups: 1
            fieldMask:
              - time
              - node_name
              - verdict
              - drop_reason_desc
              - source.namespace
              - source.pod_name
              - destination.namespace
              - destination.pod_name
              - l4.TCP.destination_port
            includeFilters:
              - verdict: [DROPPED]
                destination_pod: ["p10-bank/"]
            excludeFilters:
              - source_pod: ["p10-bank/prober"]
YAML
helm upgrade cilium "${CHART[@]}" --reuse-values -f "$values" --timeout 10m >/dev/null
rm -f "$values"
kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null

denied() {
  exported | python3 -c '
import json, sys
found = ""
for line in sys.stdin:
    src = json.loads(line)["flow"]["source"]
    if src.get("namespace") == "p10-bank" and not src["pod_name"].startswith("prober-"):
        found = src["pod_name"].split("-")[0]
print(found)' | grep . >"${COURSE}/6/denied"
}
wait_for "a denied client in denied.log" 120 denied
refused() { values_of "$RST_BY_CLIENT" destination_app | grep . >"${COURSE}/1/refused"; }
dropped() { values_of "$DROP_BY_CLIENT" source_app | grep . >"${COURSE}/1/dropped"; }
wait_for "Prometheus to see the RSTs from depot" 240 refused
wait_for "Prometheus to see the drops at depot" 120 dropped

for q in 1 2 3 4 5 6 7 8; do wait_for "Question ${q} to pass" 240 "q${q}"; done
