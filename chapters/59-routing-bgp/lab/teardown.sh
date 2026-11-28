#!/usr/bin/env bash
# Remove the router and client containers, the BGP, LB-IPAM, and L2 objects,
# the namespace, and the answer folder. The cluster stays.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
remove_lab_objects
lab_teardown_ns "$LAB_NS"
lab_course_remove "$LAB_ANSWERS"
