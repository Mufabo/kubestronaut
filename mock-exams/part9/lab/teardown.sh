#!/usr/bin/env bash
# End the exam: remove the namespaces, the containers outside the cluster, the
# cluster objects, Cilium's encryption if it is on, Istio and cert-manager if
# the exam installed them, the exam context, and the answer files.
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
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
remove_cluster_objects
if encryption_on; then encryption_off; fi
remove_istio
remove_cert_manager
lab_delete_contexts "$CTX"
lab_course_remove "$COURSE"
info "Exam removed; the cluster stays."
