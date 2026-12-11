#!/usr/bin/env bash
# Remove the lab namespaces, the lab CA and its issuers, the address pool, the
# outside container, and cert-manager if this lab installed it.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
docker rm -f "$OUTSIDE" >/dev/null 2>&1 || true
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
remove_lab_cas
kubectl delete ciliumloadbalancerippools.cilium.io ch67-pool --ignore-not-found >/dev/null
kubectl delete ciliuml2announcementpolicies.cilium.io ch67-l2 --ignore-not-found >/dev/null
remove_cert_manager
