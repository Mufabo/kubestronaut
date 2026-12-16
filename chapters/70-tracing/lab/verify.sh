#!/usr/bin/env bash
# Checks for the Chapter 70 lab. They send requests and read traces; they change nothing.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

check 1 "a span sent to otel-collector (OTLP over HTTP, port 4318) arrives in Jaeger" \
  "kubectl -n ch70-obs logs deploy/otel-collector shows why the export fails; the Collector reads its ConfigMap only when it starts" t1
check 2 "every request to web is traced, and spans carry the attribute customer with the value of the header x-customer" \
  "a Telemetry in ch70-shop with the provider lab-otel, randomSamplingPercentage 100, and a customTags entry of type header" t2
check 3 "a request to web makes one trace with the server spans of all five services, and all five see the same x-request-id" \
  "compare the headers each service prints: curl -s http://web/ from the client Pod; FORWARD lists the headers a service copies" t3
check 4 "${LAB_ANSWERS}/slow-app names the service that works longest itself, ${LAB_ANSWERS}/slow-network the one behind the slow network" \
  "compare each call's client span with the server span under it: long in both, or long only in the client's" t4
check 5 "${LAB_ANSWERS}/failing names the service where globex's errors start, and ${LAB_ANSWERS}/failing-trace holds the ID of a trace that shows it" \
  "search Jaeger for traces with customer=globex and error=true; the deepest span with a 500 is where it starts" t5
finish_checks
