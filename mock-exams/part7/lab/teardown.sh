#!/usr/bin/env bash
# End the exam: restore the Corefile, and remove the namespaces, the address
# pools, the outside container, the exam context, and the answer files.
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
restore_corefile
rm -f "$ORIG" "${STATE}/start"
docker rm -f p7-outside >/dev/null 2>&1 || true
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
remove_cluster_objects
lab_delete_contexts "$CTX"
lab_course_remove "$COURSE"
info "Exam removed; the cluster stays."
