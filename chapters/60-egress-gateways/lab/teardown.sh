#!/usr/bin/env bash
# Remove the policies, the gateway label and the extra address on kbook-worker2,
# the outside servers, the namespace, and the answer folder. The cluster stays.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
undo_cluster_changes
lab_teardown_ns "$LAB_NS"
lab_course_remove "$LAB_ANSWERS"
