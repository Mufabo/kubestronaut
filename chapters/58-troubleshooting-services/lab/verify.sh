#!/usr/bin/env bash
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster

ns=ch58-shop
from() { kubectl -n "$ns" exec "$1" -- curl -s -m 3 "$2" 2>/dev/null; }
svc() { kubectl -n "$ns" get service "$1" -o jsonpath="$2" 2>/dev/null; }
pod_ips() {
  kubectl -n "$1" get pods -l "app=$2" -o jsonpath='{range .items[?(@.status.podIP)]}{.status.podIP}{"\n"}{end}' 2>/dev/null | sort | xargs
}
ready_ips() {
  kubectl -n "$ns" get endpointslices -l "kubernetes.io/service-name=$1" \
    -o jsonpath='{range .items[*].endpoints[?(@.conditions.ready==true)]}{.addresses[0]}{"\n"}{end}' 2>/dev/null | sort | xargs
}
# deployment_intact <ns> <name> <replicas>   labels, port, and args as the lab created them
deployment_intact() {
  [[ "$(kubectl -n "$1" get deployment "$2" -o jsonpath='{.spec.replicas} {.spec.template.metadata.labels.app} {.spec.template.spec.containers[0].ports[0].containerPort} {.spec.template.spec.containers[0].args}' 2>/dev/null)" == "$3 $2 8080 [\"netexec\",\"--http-port=8080\"]" ]]
}

t1() {
  local ips; ips="$(pod_ips "$ns" catalog)"
  deployment_intact "$ns" catalog 2 && [[ "$(wc -w <<<"$ips")" -eq 2 && "$(ready_ips catalog)" == "$ips" ]] &&
    [[ "$(from client http://catalog/hostname)" == catalog-* ]]
}
t2() {
  deployment_intact "$ns" cart 1 && [[ "$(svc cart '{.spec.ports[0].port}')" == 80 ]] &&
    [[ "$(from client http://cart/hostname)" == cart-* ]]
}
t3() {
  deployment_intact "$ns" orders 1 && [[ "$(svc orders '{.spec.ports[0].port} {.spec.ports[0].protocol}')" == "80 TCP" ]] &&
    [[ "$(from client http://orders/hostname)" == orders-* ]]
}
t4() {
  [[ "$(kubectl -n "$ns" get networkpolicy payments-ingress -o jsonpath='{.spec.podSelector.matchLabels.app}' 2>/dev/null)" == payments ]] &&
    [[ "$(from client http://payments/hostname)" == payments-* ]] &&
    [[ "$(from stranger http://payments/hostname)" != payments-* ]]
}
t5() {
  [[ -n "$(svc reviews '{.metadata.name}')" ]] &&
    [[ -z "$(kubectl -n "$ns" get pods -l app=reviews -o name 2>/dev/null)" ]] &&
    deployment_intact ch58-reviews reviews 1 &&
    [[ "$(from client http://reviews/hostname)" == reviews-* ]]
}
t6() {
  answer_is "${LAB_ANSWERS}/dropped" "$(kubectl -n "$ns" get pods -l app=job,job=b -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
}

check 1 "client gets an answer from a catalog Pod at http://catalog/hostname, both catalog Pods are endpoints, and the catalog Deployment is unchanged" \
  "Compare the Service's selector with the Pods' labels: kubectl -n ${ns} get pods --show-labels" t1
check 2 "client gets an answer from cart at http://cart/hostname (Service port 80); the cart Deployment is unchanged" \
  "The Service's endpoints use a port the container does not listen on (kubectl -n ${ns} get endpointslices)" t2
check 3 "client gets an answer from orders at http://orders/hostname (Service port 80, TCP); the orders Deployment is unchanged" \
  "kubectl -n ${ns} get service orders: look at the PORT(S) column" t3
check 4 "client gets an answer from payments; stranger still does not; the NetworkPolicy payments-ingress still selects the payments Pods" \
  "hubble observe --namespace ${ns} --verdict DROPPED shows who is dropped; add an ingress rule for client to payments-ingress" t4
check 5 "client gets an answer from reviews at http://reviews/hostname, while the reviews Deployment stays in ch58-reviews" \
  "A Service named reviews in ${ns}, of type ExternalName, pointing at reviews.ch58-reviews.svc.cluster.local" t5
check 6 "${LAB_ANSWERS}/dropped holds the name of the job Pod whose calls to ledger are dropped" \
  "kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server <hubble-relay ClusterIP>:80 --to-pod ${ns}/ledger --verdict DROPPED" t6
finish_checks
