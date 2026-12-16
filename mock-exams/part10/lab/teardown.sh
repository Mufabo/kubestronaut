#!/usr/bin/env bash
# End the exam: remove the namespaces and Prometheus, put Hubble's settings and
# CoreDNS's Corefile back, remove Istio if the exam installed it, the exam
# context, and the answer files.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
if [[ "$(kubectl config current-context 2>/dev/null || true)" == "$CTX" ]]; then
  kubectl config use-context "kind-${CLUSTER_NAME}" >/dev/null 2>&1 || true
fi
require_lab_cluster
rm -f "${STATE}/start"
for ns in "$SHOP" "$MESH" "$BANK" "$OPS"; do lab_teardown_ns "$ns"; done
remove_monitoring
hubble_orig
restore_corefile
rm -f "$COREFILE_ORIG"
remove_istio
lab_delete_contexts "$CTX"
lab_course_remove "$COURSE"
info "Exam removed; the cluster stays."
