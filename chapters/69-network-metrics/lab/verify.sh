#!/usr/bin/env bash
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

check 1 "Hubble exports drop and httpV2 labelled with the source namespace and app and the destination namespace and workload, and Prometheus has web's requests to api and pay and the drops at api by source app" \
  "a Helm values file with hubble.metrics.enabled (drop:labelsContext=..., httpV2:labelsContext=...), --reuse-values, then restart the Cilium agents" t1
check 2 "${LAB_ANSWERS}/dropped names the client whose requests to api are dropped" \
  "sum by (source_app, reason) (rate(hubble_drop_total[1m])), or hubble observe --verdict DROPPED" t2
check 3 "${LAB_ANSWERS}/errors.promql returns, per destination workload in ch69-shop, the share of 5xx responses over 2 minutes (Hubble), labelled destination_workload only" \
  "sum by (destination_workload) of the 5xx rate, divided by the same sum over all statuses" t3
check 4 "${LAB_ANSWERS}/p99.promql returns the destination-reported p99 duration (ms) per workload in ch69-mesh over 2 minutes, and ${LAB_ANSWERS}/slow names the workload above 500 ms" \
  "histogram_quantile(0.99, sum by (le, destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter=\"destination\"}[2m])))" t4
check 5 "Prometheus scrapes ratings' sidecar: istio_requests_total reported by ratings itself is rising, and its Pods carry prometheus.io/scrape: \"true\"" \
  "compare ratings' Pod annotations with catalog's" t5
finish_checks
