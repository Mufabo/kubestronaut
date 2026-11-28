#!/usr/bin/env bash
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

ns=$LAB_NS
# pods <app>   "name node" of the app's running Pods
pods() {
  kubectl -n "$ns" get pods -l "app=$1" --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.metadata.name} {.spec.nodeName}{"\n"}{end}' 2>/dev/null
}
policy() { kubectl get ciliumegressgatewaypolicies.cilium.io "$1" -o jsonpath="$2" 2>/dev/null; }
# gateway_label_only_on_gw   only kbook-worker2 carries egress-gateway=true
gateway_label_only_on_gw() {
  [[ "$(kubectl get nodes -l egress-gateway=true -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)" == "$GW_NODE" ]]
}
# selects <policy> <app>   the policy's one selector picks the app's Pods in the lab
# namespace (by the Pod label io.kubernetes.pod.namespace, or a namespaceSelector)
selects() {
  kubectl get ciliumegressgatewaypolicies.cilium.io "$1" -o json 2>/dev/null | APP="$2" NS="$ns" python3 -c '
import json, os, sys
sels = json.load(sys.stdin)["spec"].get("selectors", [])
ok = len(sels) == 1
for s in sels:
    pod = (s.get("podSelector") or {}).get("matchLabels", {})
    nsl = (s.get("namespaceSelector") or {}).get("matchLabels", {})
    ns = pod.get("io.kubernetes.pod.namespace") or nsl.get("kubernetes.io/metadata.name")
    ok = ok and pod.get("app") == os.environ["APP"] and ns == os.environ["NS"]
sys.exit(0 if ok else 1)'
}

t1() { answer_is "${LAB_ANSWERS}/before" "$(node_ip "${CLUSTER_NAME}-worker")"; }
t2() {
  local name node n=0
  selects billing-egress billing || return 1
  [[ "$(policy billing-egress '{.spec.destinationCIDRs[*]}')" == 172.18.60.0/24 ]] || return 1
  [[ "$(policy billing-egress '{.spec.egressGateway.nodeSelector.matchLabels.egress-gateway} {.spec.egressGateway.egressIP}')" == "true ${EGRESS_IP}" ]] || return 1
  gateway_label_only_on_gw || return 1
  while read -r name node; do
    [[ -n "$name" && "$(seen_by "$PARTNER_IP" "$ns" "$name")" == "$EGRESS_IP" ]] || return 1
    n=$((n + 1))
  done < <(pods billing)
  ((n == 2))
}
t3() {
  local name node n=0
  [[ " $(policy billing-egress '{.spec.excludedCIDRs[*]}') " == *" ${MONITOR_IP}/32 "* ]] || return 1
  while read -r name node; do
    [[ -n "$name" && "$(seen_by "$MONITOR_IP" "$ns" "$name")" == "$(node_ip "$node")" ]] || return 1
    n=$((n + 1))
  done < <(pods billing)
  ((n == 2))
}
t4() {
  local name node
  selects reports-egress reports || return 1
  [[ "$(policy reports-egress '{.spec.destinationCIDRs[*]}')" == "${PARTNER_IP}/32" ]] || return 1
  [[ "$(policy reports-egress '{.spec.egressGateway.nodeSelector.matchLabels.egress-gateway} {.spec.egressGateway.interface}')" == "true eth0" ]] || return 1
  [[ -z "$(policy reports-egress '{.spec.egressGateway.egressIP}')" ]] || return 1
  read -r name node < <(pods reports)
  [[ -n "$name" && "$(seen_by "$PARTNER_IP" "$ns" "$name")" == "$(node_ip "$GW_NODE")" ]]
}

check 1 "${LAB_ANSWERS}/before holds the address the partner sees today for requests from the billing Pod on kbook-worker" \
  "kubectl -n ${ns} exec <billing Pod on kbook-worker> -- curl -s http://${PARTNER_IP}:8080/clientip (the address before the colon)" t1
check 2 "policy billing-egress sends the billing Pods' traffic to 172.18.60.0/24 through the node labelled egress-gateway=true (only kbook-worker2) as ${EGRESS_IP}" \
  "A CiliumEgressGatewayPolicy with a podSelector (app: billing, io.kubernetes.pod.namespace: ${ns}), destinationCIDRs, and egressGateway {nodeSelector, egressIP}" t2
check 3 "billing-egress excludes the monitor (${MONITOR_IP}): it sees each billing Pod's own node address" \
  "spec.excludedCIDRs: [\"${MONITOR_IP}/32\"]" t3
check 4 "policy reports-egress sends the reports Pod's traffic to the partner (${PARTNER_IP}/32) through the gateway node, with the address of its interface eth0" \
  "egressGateway: {nodeSelector: ..., interface: eth0} (no egressIP)" t4
finish_checks
