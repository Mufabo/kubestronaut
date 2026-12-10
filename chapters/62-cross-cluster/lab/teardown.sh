#!/usr/bin/env bash
# Remove the lab's namespaces from both clusters and disconnect them again.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_clusters
for c in "$C1" "$C2"; do
  info "Removing namespaces ch62-shop and ch62-ops from ${c#kind-} (if present)"
  kc "$c" delete namespace ch62-shop ch62-ops --ignore-not-found --wait=true --timeout=180s >/dev/null
done
disconnect_mesh
