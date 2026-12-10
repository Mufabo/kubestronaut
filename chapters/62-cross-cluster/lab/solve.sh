#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_clusters

# Task 1: connect the clusters (one direction is enough).
if ! { remote_ready "$C1" && remote_ready "$C2"; }; then
  cilium clustermesh connect --context "$C1" --destination-context "$C2" >/dev/null
  cilium clustermesh status --context "$C1" --wait >/dev/null
fi
wait_for "the Cilium agents of ${CLUSTER_NAME} to see ${CLUSTER2_NAME}" 300 remote_ready "$C1"
wait_for "the Cilium agents of ${CLUSTER2_NAME} to see ${CLUSTER_NAME}" 300 remote_ready "$C2"

for c in "$C1" "$C2"; do
  # Task 2: echo global in both clusters. Task 3: cart prefers local backends.
  kc "$c" -n ch62-shop annotate service echo service.cilium.io/global=true --overwrite >/dev/null
  kc "$c" -n ch62-shop annotate service cart service.cilium.io/affinity=local --overwrite >/dev/null
done
# Task 4: kbook2 keeps its ledger backends to itself.
k2 -n ch62-shop annotate service ledger service.cilium.io/shared=false --overwrite >/dev/null
# Task 5: export inventory to the cluster set.
k2 -n ch62-shop apply -f - >/dev/null <<'YAML'
apiVersion: multicluster.x-k8s.io/v1beta1
kind: ServiceExport
metadata:
  name: inventory
YAML
# Task 6: the namespace ch62-ops in kbook2 was kept out of the mesh.
k2 annotate namespace ch62-ops clustermesh.cilium.io/global- >/dev/null

n1="$CLUSTER_NAME" n2="$CLUSTER2_NAME"
both() { [[ "$(seen "$1" "$2" "http://$3/hostname" 20 | xargs)" == "$3-${n1} $3-${n2}" ]]; }
only() { [[ "$(seen "$1" "$2" "http://$3/hostname" 10 | xargs)" == "$3-$4" ]]; }
wait_for "echo to answer from both clusters in ${n1}" 120 both "$C1" ch62-shop echo
wait_for "echo to answer from both clusters in ${n2}" 120 both "$C2" ch62-shop echo
wait_for "cart to stay local in ${n1}" 120 only "$C1" ch62-shop cart "$n1"
wait_for "cart to stay local in ${n2}" 120 only "$C2" ch62-shop cart "$n2"
wait_for "ledger to stay local in ${n1}" 120 only "$C1" ch62-shop ledger "$n1"
wait_for "ledger to answer from both clusters in ${n2}" 120 both "$C2" ch62-shop ledger
exported() { [[ "$(k1 -n ch62-shop exec deploy/client -c main -- curl -s -m 3 http://inventory.ch62-shop.svc.clusterset.local/hostname 2>/dev/null)" == inventory-* ]]; }
wait_for "inventory to answer at inventory.ch62-shop.svc.clusterset.local" 180 exported
wait_for "reports to answer from both clusters in ${n1}" 180 both "$C1" ch62-ops reports
