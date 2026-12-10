#!/usr/bin/env bash
# Remove both namespaces, Istio, and the Gateway API CRDs if this lab installed them.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
lab_teardown_ns ch61-shop
lab_teardown_ns ch61-amb
remove_mesh
