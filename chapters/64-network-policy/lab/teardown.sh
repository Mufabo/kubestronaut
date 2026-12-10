#!/usr/bin/env bash
# Remove the lab namespaces and the servers outside the cluster. The cluster stays.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
docker rm -f "${OUTSIDE[@]}" >/dev/null 2>&1 || true
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
