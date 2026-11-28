#!/usr/bin/env bash
# Remove the lab namespace and the outside client. The cluster stays.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster
docker rm -f ch55-outside >/dev/null 2>&1 || true
lab_teardown_ns "$LAB_NS"
