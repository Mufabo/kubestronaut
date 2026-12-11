#!/usr/bin/env bash
# Remove the lab: its namespaces, Prometheus (and the walkthrough's Grafana),
# Hubble's metrics, Istio if the lab installed it, and the answer files.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
lab_teardown_ns "$SHOP"
lab_teardown_ns "$MESH"
remove_monitoring
hubble_metrics_off
remove_istio
rm -f "${STATE}/dropped" "${STATE}/slow"
lab_course_remove "$LAB_ANSWERS"
info "Chapter 69 lab removed"
