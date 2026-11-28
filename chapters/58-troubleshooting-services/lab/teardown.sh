#!/usr/bin/env bash
# Remove the lab namespaces and the answer folder. The cluster stays.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster
lab_teardown_ns ch58-shop
lab_teardown_ns ch58-reviews
lab_course_remove "$LAB_ANSWERS"
