#!/usr/bin/env bash
# Put the cluster's Corefile back, and remove the lab namespace.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
restore_corefile
rm -f "$ORIG"
lab_teardown_ns "$LAB_NS"
