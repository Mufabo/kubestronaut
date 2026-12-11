#!/usr/bin/env bash
# Chapter 66: remove the lab's namespaces and answers, turn Cilium's encryption
# off again, and remove Istio if the lab installed it.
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
encryption_on && encryption_off
remove_istio
lab_course_remove "$LAB_ANSWERS"
