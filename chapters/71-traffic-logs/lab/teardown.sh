#!/usr/bin/env bash
# Remove the lab: its namespaces, Istio if the lab installed it, the flow export
# and redaction, CoreDNS's log, and the answer files.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
remove_istio
hubble_orig
restore_corefile
rm -f "${STATE}/denied" "${STATE}/legacy" "${STATE}/tunnel" "${STATE}/flags"
lab_course_remove "$LAB_ANSWERS"
info "Chapter 71 lab removed"
