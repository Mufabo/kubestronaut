#!/usr/bin/env bash
# End the exam: remove the namespaces, the containers outside the cluster, and
# the cluster objects, put Cilium's settings and CoreDNS's Corefile back, and
# remove the exam contexts and the answer files.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
case "$(kubectl config current-context 2>/dev/null || true)" in
  "$CTX_A" | "$CTX_B") kubectl config use-context "kind-${CLUSTER_NAME}" >/dev/null 2>&1 || true ;;
esac
require_lab_cluster
rm -f "${STATE}/start"
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
remove_cluster_objects
cilium_orig
restore_corefile
rm -f "$COREFILE_ORIG" "$COREFILE_EXAM"
lab_delete_contexts "$CTX_A" "$CTX_B"
lab_course_remove "$COURSE"
info "Exam removed; the cluster stays."
