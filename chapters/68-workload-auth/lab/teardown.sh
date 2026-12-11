#!/usr/bin/env bash
# Chapter 68: remove the lab's namespaces and answers, and undo what setup
# turned on: Istio, and Cilium's mutual authentication with its SPIRE.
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
mutual_auth_off
lab_course_remove "$LAB_ANSWERS"
