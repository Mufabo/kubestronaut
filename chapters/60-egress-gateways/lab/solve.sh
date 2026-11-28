#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
ns=$LAB_NS

# Task 1: without a policy, a Pod leaves the cluster as its own node.
pod="$(kubectl -n "$ns" get pods -l app=billing --field-selector "spec.nodeName=${CLUSTER_NAME}-worker" -o jsonpath='{.items[0].metadata.name}')"
seen_by "$PARTNER_IP" "$ns" "$pod" > "${LAB_ANSWERS}/before"

# Tasks 2 to 4: one gateway node, two policies.
kubectl label node "$GW_NODE" egress-gateway=true --overwrite >/dev/null
kubectl apply -f - >/dev/null <<YAML
apiVersion: cilium.io/v2
kind: CiliumEgressGatewayPolicy
metadata:
  name: billing-egress
spec:
  selectors:
    - podSelector:
        matchLabels:
          app: billing
          io.kubernetes.pod.namespace: ${ns}
  destinationCIDRs: ["172.18.60.0/24"]
  excludedCIDRs: ["${MONITOR_IP}/32"]
  egressGateway:
    nodeSelector:
      matchLabels:
        egress-gateway: "true"
    egressIP: ${EGRESS_IP}
---
apiVersion: cilium.io/v2
kind: CiliumEgressGatewayPolicy
metadata:
  name: reports-egress
spec:
  selectors:
    - podSelector:
        matchLabels:
          app: reports
          io.kubernetes.pod.namespace: ${ns}
  destinationCIDRs: ["${PARTNER_IP}/32"]
  egressGateway:
    nodeSelector:
      matchLabels:
        egress-gateway: "true"
    interface: eth0
YAML
in_effect() {
  local p
  for p in $(kubectl -n "$ns" get pods -l app=billing -o jsonpath='{.items[*].metadata.name}'); do
    [[ "$(seen_by "$PARTNER_IP" "$ns" "$p")" == "$EGRESS_IP" ]] || return 1
  done
  p="$(kubectl -n "$ns" get pods -l app=reports -o jsonpath='{.items[0].metadata.name}')"
  [[ "$(seen_by "$PARTNER_IP" "$ns" "$p")" == "$(node_ip "$GW_NODE")" ]]
}
wait_for "the policies to take effect" 60 in_effect
