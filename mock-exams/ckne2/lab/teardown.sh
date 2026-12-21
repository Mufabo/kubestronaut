#!/usr/bin/env bash
# End the exam: remove its contexts and answer files, and delete the two
# clusters. Their nodes carry Multus and its plugins, and kbook has Istio and
# other Cilium settings than the profile, so the next lab gets fresh ones.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
case "$(kubectl config current-context 2>/dev/null || true)" in
  "$CTX_A" | "$CTX_B") kubectl config use-context "$C1" >/dev/null 2>&1 || true ;;
esac
lab_delete_contexts "$CTX_A" "$CTX_B"
lab_course_remove "$COURSE"
rm -f "${STATE}/start" "$COREFILE_ORIG" "${STATE}"/q1[567]-*
bash "${BOOK_ROOT}/tools/cluster.sh" down
info "Exam removed, and both clusters with it; make cluster builds the default cluster again."
