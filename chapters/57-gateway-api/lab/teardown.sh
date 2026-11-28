#!/usr/bin/env bash
# Remove the lab namespaces, the address pool and its announcement policy, and
# the outside client. The cluster stays.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster
docker rm -f ch57-outside >/dev/null 2>&1 || true
lab_teardown_ns ch57-gateway
lab_teardown_ns ch57-backend
kubectl delete ciliumloadbalancerippools.cilium.io ch57-pool --ignore-not-found >/dev/null
kubectl delete ciliuml2announcementpolicies.cilium.io ch57-l2 --ignore-not-found >/dev/null
