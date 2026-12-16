#!/usr/bin/env bash
# Score the Part X simulator. Read-only. One check per question (all or
# nothing), then the weighted score against the pass mark. The checks are in
# common.sh.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

check_weighted 1 14 "Hubble's metrics tcp and drop carry source_app and destination_app and are in Prometheus; ${COURSE}/1/refused and 1/dropped name the two clients of depot" \
  "helm upgrade with hubble.metrics.enabled (a values file, because of the commas) and a restart of the agents; RST comes from depot, so the client is the destination" q1
check_weighted 2 12 "${COURSE}/2/errors.promql: 5xx per second by source_workload and destination_service_name, as callers count them; 2/fast.promql: each workload's share of requests answered within 250 ms" \
  "reporter=\"source\" for the callers' view; the 250 ms bucket divided by the count, reporter=\"destination\"; look up how Prometheus writes its le label" q2
check_weighted 3 12 "p10-mon: otel-collector takes OTLP over gRPC (4317) and HTTP (4318), and the spans reach Jaeger" \
  "look for a protocol that is missing, and for an exporter that no pipeline uses; restart the Collector after the change" q3
check_weighted 4 12 "p10-mesh: Telemetry tracing still samples 25%, and one request gives web, catalog, orders, stock, and payment the same trace ID and x-request-id" \
  "each sidecar decides from x-request-id; the services that call others must pass it on (FORWARD)" q4
check_weighted 5 12 "${COURSE}/5/slow, 5/retried, and 5/retried-trace: the slow service, the one that is tried again, and a trace with two of its server spans under one client span" \
  "the longest server span without children; several server spans under one client span" q5
check_weighted 6 14 "denied.log on every node gets only the flows dropped on their way to p10-bank, without prober's, with the fields asked for; ${COURSE}/6/denied names the other client" \
  "cilium-flowlog-config or the Helm values: verdict and destination_pod in one include filter, an exclude filter with source_pod, and a field mask" q6
check_weighted 7 12 "p10-mesh: only loadgen's sidecar logs, and only answers of 500 or more; refunds answers 200; ${COURSE}/7/flag holds the response flag from before" \
  "a Telemetry with a selector and a filter; UH: compare the Service's selector with the Pods' labels, NC: the subset nobody defined" q7
check_weighted 8 12 "every CoreDNS replica logs names that do not exist and no lookups that succeed; ${COURSE}/8/client and 8/service name who asks for a misspelled Service" \
  "log with class denial in kube-system/coredns; the search list makes NXDOMAIN lines for correct names too, so look for the name that fails in svc.cluster.local" q8

echo
report_elapsed "${STATE}/start" "$EXAM_MINUTES"
KBOOK_PASS_PERCENT=$EXAM_PASS_PERCENT finish_checks
