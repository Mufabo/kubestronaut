#!/usr/bin/env bash
# Score the Part VII simulator. Read-only. One check per question (all or
# nothing), then the weighted score against the pass mark.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

C=$COURSE
k() { kubectl --context "kind-${CLUSTER_NAME}" "$@"; }
in_cidr() { python3 -c 'import ipaddress,sys; sys.exit(ipaddress.ip_address(sys.argv[1]) not in ipaddress.ip_network(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
from() { k -n "$1" exec "$2" -- curl -s -m 3 "$3" 2>/dev/null; }
outside() { docker exec p7-outside curl -s -m 3 "$@" 2>/dev/null; }
node_ips() { k get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null; }
pod_ips() {  # pod_ips <ns> <app> [port suffix]
  k -n "$1" get pods -l "app=$2" -o jsonpath="{range .items[?(@.status.podIP)]}{.status.podIP}${3:-}{\"\\n\"}{end}" 2>/dev/null | sort | xargs
}
ready_ips() {
  k -n "$1" get endpointslices -l "kubernetes.io/service-name=$2" \
    -o jsonpath='{range .items[*].endpoints[?(@.conditions.ready==true)]}{.addresses[0]}{"\n"}{end}' 2>/dev/null | sort | xargs
}
ask() { k -n p7-store exec client -- dig +short +time=2 +tries=1 "@$1" "$2" 2>/dev/null | grep -E '^[0-9.]+$' | sort | xargs; }
every_replica() {  # every_replica <name> <answer>
  local n=0 _ ip
  while read -r _ ip; do
    [[ -n "$ip" && "$(ask "$ip" "$1")" == "$2" ]] || return 1
    n=$((n + 1))
  done < <(coredns_pods)
  ((n > 0))
}
route_ok() {
  local c
  c="$(k -n p7-gw get httproute "$1" -o jsonpath='{range .status.parents[?(@.parentRef.name=="edge")].conditions[*]}{.type}={.status} {end}' 2>/dev/null)"
  [[ "$c" == *"Accepted=True"* && "$c" == *"ResolvedRefs=True"* ]]
}

q1() {
  local ip
  [[ "$(k -n p7-store get service store-np -o jsonpath='{.spec.type} {.spec.ports[0].port} {.spec.ports[0].nodePort}' 2>/dev/null)" == "NodePort 80 30070" ]] || return 1
  for ip in $(node_ips); do [[ "$(outside "http://${ip}:30070/hostname")" == store-* ]] || return 1; done
}
q2() {
  local ip
  [[ "$(k get ciliumloadbalancerippools.cilium.io p7-pool -o jsonpath='{.spec.blocks[*].cidr}' 2>/dev/null)" == 172.18.70.0/29 ]] || return 1
  [[ "$(k -n p7-store get service store-lb -o jsonpath='{.spec.type} {.spec.ports[0].port}' 2>/dev/null)" == "LoadBalancer 80" ]] || return 1
  ip="$(k -n p7-store get service store-lb -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)"
  [[ -n "$ip" ]] && in_cidr "$ip" 172.18.70.0/29 && answer_is "${C}/2/ip" "$ip" &&
    [[ "$(from p7-store client "http://${ip}/hostname")" == store-* ]]
}
q3() {
  local got want
  answer_is "${C}/3/kube-proxy" "$(k -n kube-system get pods -l k8s-app=kube-proxy -o name 2>/dev/null | wc -l)" || return 1
  got="$(sort "${C}/3/backends" 2>/dev/null | xargs)"
  want="$(pod_ips p7-store inventory :8080)"
  [[ -n "$want" && "$got" == "$want" ]]
}
q4() {
  local port ips
  port="$(k -n p7-api get deployment api -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet.port}' 2>/dev/null)"
  [[ "$port" == 8080 || "$port" == http ]] || return 1
  ips="$(pod_ips p7-api api)"
  [[ "$(wc -w <<<"$ips")" -eq 3 && "$(ready_ips p7-api api)" == "$ips" ]] &&
    [[ "$(from p7-store client http://api.p7-api/hostname)" == api-* ]]
}
q5() {
  local want _
  [[ "$(k -n p7-node get service node-agent -o jsonpath='{.spec.internalTrafficPolicy}' 2>/dev/null)" == Local ]] || return 1
  want="$(k -n p7-node get pods -l app=node-agent --field-selector "spec.nodeName=${CLUSTER_NAME}-worker2" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
  [[ -n "$want" ]] || return 1
  for _ in 1 2 3 4 5 6; do [[ "$(from p7-node client http://node-agent/hostname)" == "$want" ]] || return 1; done
}
q6() {
  every_replica api.partner.example 192.0.2.70 && every_replica www.partner.example 192.0.2.71 &&
    every_replica legacy.p7.internal 10.70.0.10 &&
    every_replica kubernetes.default.svc.cluster.local "$(k get service kubernetes -o jsonpath='{.spec.clusterIP}')"
}
q7() {
  local addr
  [[ "$(k -n p7-gw get gateway edge -o jsonpath='{.spec.gatewayClassName} {.spec.listeners[0].protocol} {.spec.listeners[0].port} {.spec.listeners[0].allowedRoutes.namespaces.from}' 2>/dev/null)" == "cilium HTTP 80 All" ]] || return 1
  [[ "$(k -n p7-gw get gateway edge -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)" == True ]] || return 1
  route_ok shop || return 1
  addr="$(k -n p7-gw get gateway edge -o jsonpath='{.status.addresses[0].value}' 2>/dev/null)"
  [[ -n "$addr" ]] || return 1
  [[ "$(outside -H 'Host: shop.p7.example' "http://${addr}/hostname")" == store-* ]] &&
    [[ "$(outside -H 'Host: shop.p7.example' "http://${addr}/search/hostname")" == search-* ]] &&
    [[ "$(outside -H 'Host: shop.p7.example' "http://${addr}/search/echo?msg=rewritten")" == rewritten ]]
}
q8() {
  [[ "$(k -n p7-shop get deployment checkout -o jsonpath='{.spec.replicas} {.spec.template.metadata.labels.app} {.spec.template.spec.containers[0].ports[0].containerPort}' 2>/dev/null)" == "2 checkout 8080" ]] || return 1
  [[ "$(k -n p7-shop get networkpolicy checkout-ingress -o jsonpath='{.spec.podSelector.matchLabels.app}' 2>/dev/null)" == checkout ]] || return 1
  [[ "$(from p7-shop client http://checkout/hostname)" == checkout-* ]] &&
    [[ "$(from p7-shop stranger http://checkout/hostname)" != checkout-* ]]
}

check_weighted 1 10 "(p7-store) store-np: NodePort 30070, port 80; every node answers from outside with a store Pod" \
  "kubectl expose deployment store --name=store-np --type=NodePort --port=80 --target-port=8080, then set nodePort" q1
check_weighted 2 10 "pool p7-pool (172.18.70.0/29); store-lb (LoadBalancer, port 80) has an address from it, in ${C}/2/ip, and answers client" \
  "A CiliumLoadBalancerIPPool with spec.blocks; the pool for Gateways only serves p7-gw" q2
check_weighted 3 8 "${C}/3/kube-proxy holds the number of kube-proxy Pods, and ${C}/3/backends inventory's backends (address:port) in Cilium's table on kbook-worker" \
  "kubectl -n kube-system exec <cilium Pod on kbook-worker> -c cilium-agent -- cilium-dbg service list" q3
check_weighted 4 12 "(p7-api) all three api Pods are ready endpoints, with an HTTP readiness probe on port 8080" \
  "kubectl -n p7-api get events --field-selector reason=Unhealthy" q4
check_weighted 5 8 "(p7-node) node-agent has internalTrafficPolicy Local, and client on kbook-worker2 only reaches the agent on its node" \
  "spec.internalTrafficPolicy: Local" q5
check_weighted 6 14 "every CoreDNS replica answers the zone partner.example through partner-dns, legacy.p7.internal with 10.70.0.10, and cluster names" \
  "a server block partner.example:53 { forward . <ClusterIP of partner-dns> }, and a hosts block with fallthrough; restart CoreDNS" q6
check_weighted 7 18 "(p7-gw) Gateway edge (cilium, HTTP 80, all namespaces); HTTPRoute shop: shop.p7.example to store, /search to search with the prefix removed" \
  "backends in other namespaces need ReferenceGrants there; URLRewrite with ReplacePrefixMatch" q7
check_weighted 8 20 "(p7-shop) client gets an answer from checkout; stranger does not; checkout-ingress and the Deployment stay" \
  "three faults: compare selector and labels, targetPort and containerPort, and look for drops with hubble observe" q8

echo
report_elapsed "${STATE}/start" "$EXAM_MINUTES"
KBOOK_PASS_PERCENT=$EXAM_PASS_PERCENT finish_checks
