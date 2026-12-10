#!/usr/bin/env bash
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_clusters

n1="$CLUSTER_NAME" n2="$CLUSTER2_NAME"
# ann <context> <namespace> <kind/name> <annotation>   the annotation's value
ann() { kc "$1" -n "$2" get "$3" -o jsonpath="{.metadata.annotations.${4//./\\.}}" 2>/dev/null; }
global() { [[ "$(ann "$1" "$2" "service/$3" service.cilium.io/global)" == true ]]; }
# answered <context> <namespace> <service> <requests> <expected Deployments, space-separated>
answered() {
  local got
  got="$(seen "$1" "$2" "http://$3/hostname" "$4" | xargs)"
  [[ "$got" == "$5" ]]
}

t1() { remote_ready "$C1" && remote_ready "$C2"; }
t2() {
  global "$C1" ch62-shop echo && global "$C2" ch62-shop echo || return 1
  answered "$C1" ch62-shop echo 20 "echo-${n1} echo-${n2}" &&
    answered "$C2" ch62-shop echo 20 "echo-${n1} echo-${n2}"
}
t3() {
  local c
  for c in "$C1" "$C2"; do
    global "$c" ch62-shop cart && [[ "$(ann "$c" ch62-shop service/cart service.cilium.io/affinity)" == local ]] || return 1
  done
  remote_ready "$C1" && remote_ready "$C2" || return 1
  answered "$C1" ch62-shop cart 10 "cart-${n1}" && answered "$C2" ch62-shop cart 10 "cart-${n2}"
}
t4() {
  global "$C1" ch62-shop ledger && global "$C2" ch62-shop ledger || return 1
  [[ "$(ann "$C2" ch62-shop service/ledger service.cilium.io/shared)" == false ]] || return 1
  answered "$C1" ch62-shop ledger 10 "ledger-${n1}" &&
    answered "$C2" ch62-shop ledger 20 "ledger-${n1} ledger-${n2}"
}
t5() {
  local out
  k2 -n ch62-shop get serviceexport inventory >/dev/null 2>&1 || return 1
  out="$(k1 -n ch62-shop exec deploy/client -c main -- curl -s -m 3 http://inventory.ch62-shop.svc.clusterset.local/hostname 2>/dev/null)"
  [[ "$out" == inventory-* ]]
}
t6() {
  local c
  [[ "$(k2 get namespace ch62-ops -o jsonpath='{.metadata.annotations.clustermesh\.cilium\.io/global}' 2>/dev/null)" != false ]] || return 1
  for c in "$C1" "$C2"; do
    global "$c" ch62-ops reports || return 1
    [[ "$(kc "$c" -n ch62-ops get service reports -o jsonpath='{.spec.selector.app}' 2>/dev/null)" == reports ]] || return 1
  done
  answered "$C1" ch62-ops reports 20 "reports-${n1} reports-${n2}"
}

check 1 "${n1} and ${n2} are connected with ClusterMesh: every Cilium agent in both clusters reports 1/1 remote clusters ready" \
  "cilium clustermesh connect --context ${C1} --destination-context ${C2}; then cilium clustermesh status --context ${C1} --wait" t1
check 2 "Service echo in ch62-shop is global in both clusters, and clients in each cluster get answers from both clusters' echo Pods" \
  "annotate the Service echo in BOTH clusters: service.cilium.io/global=true" t2
check 3 "Service cart in ch62-shop is global and prefers local backends in both clusters: each cluster's clients reach only their own cart" \
  "service.cilium.io/affinity=local on the Service cart in both clusters (the clusters must be connected)" t3
check 4 "Service ledger is global in both clusters, but ${n2} does not share its backends: ${n1} reaches only ledger-${n1}, ${n2} reaches both" \
  "service.cilium.io/shared=false on ${n2}'s Service ledger" t4
check 5 "Service inventory (${n2}, ch62-shop) is exported with the MCS API: ${n1}'s client reaches it at inventory.ch62-shop.svc.clusterset.local" \
  "a ServiceExport named inventory in ch62-shop on ${C2}" t5
check 6 "${n1}'s clients reach reports in both clusters, with the Services and Deployments unchanged" \
  "compare the two clusters' ch62-ops namespaces: kubectl --context ${C2} get namespace ch62-ops -o yaml" t6
finish_checks
