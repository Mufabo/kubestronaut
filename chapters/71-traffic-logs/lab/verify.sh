#!/usr/bin/env bash
# Checks for the Chapter 71 lab. They send requests and read logs; they change nothing.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

check 1 "every node exports the flows denied to Pods in ch71-bank, and only those, to ${FLOWS}/denied.log, with the fields asked for and no labels; all.log gets nothing" \
  "kube-system/cilium-flowlog-config: one exporter with includeFilters (verdict and destination_pod in one entry) and a fieldMask; the agents read a change within two minutes, and log a parse error if it is wrong" t1
check 2 "${LAB_ANSWERS}/denied names the client that is denied access to db, ${LAB_ANSWERS}/legacy the one that still uses the policy legacy-access" \
  "hubble observe --to-pod ch71-bank/db --type policy-verdict --print-policy-names, through the Relay" t2
check 3 "Hubble's HTTP flows no longer contain the query string of a URL" \
  "the Helm values hubble.redact.enabled and hubble.redact.http.urlQuery (--reuse-values), then restart the agents" t3
check 4 "the sidecars in ch71-shop log requests that get a 5xx, and no others, and ${LAB_ANSWERS}/flags names the response flag of pay, mail, and search" \
  "a Telemetry with accessLogging, the provider envoy, and the filter response.code >= 500; then read response_flags in the client side's log" t4
check 5 "every CoreDNS replica logs lookups that fail and not those that succeed, and ${LAB_ANSWERS}/tunnel names the client that sends data out in DNS names" \
  "the log plugin with class denial error in kube-system/coredns; find the Pod with the client address in the log" t5
finish_checks
