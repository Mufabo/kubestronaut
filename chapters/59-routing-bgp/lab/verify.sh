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
NODES=("${CLUSTER_NAME}-control-plane" "${CLUSTER_NAME}-worker" "${CLUSTER_NAME}-worker2")
in_cidr() { python3 -c 'import ipaddress,sys; sys.exit(ipaddress.ip_address(sys.argv[1]) not in ipaddress.ip_network(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
from_client() { docker exec "$CLIENT" curl -s -m 3 "$1" 2>/dev/null; }
node_ip() { kubectl get node "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null; }
lb_ip() { kubectl -n "$ns" get service "$1" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null; }
# established   the number of BGP sessions the router has in state Established
established() {
  router 'show bgp summary json' | python3 -c '
import json, sys
peers = json.load(sys.stdin).get("ipv4Unicast", {}).get("peers", {})
print(sum(1 for p in peers.values() if p.get("state") == "Established"))' 2>/dev/null
}

t1() {
  local n
  [[ "$(kubectl get ciliumbgpclusterconfigs.cilium.io ch59 -o jsonpath='{.spec.bgpInstances[0].localASN} {.spec.bgpInstances[0].peers[0].peerAddress} {.spec.bgpInstances[0].peers[0].peerASN} {.spec.bgpInstances[0].peers[0].peerConfigRef.name}' 2>/dev/null)" == "65010 ${ROUTER_IP} 65000 ch59" ]] || return 1
  [[ "$(kubectl get ciliumbgppeerconfigs.cilium.io ch59 -o jsonpath='{.spec.families[0].afi}/{.spec.families[0].safi} {.spec.families[0].advertisements.matchLabels.advertise}' 2>/dev/null)" == "ipv4/unicast ch59" ]] || return 1
  for n in "${NODES[@]}"; do
    [[ "$(kubectl get ciliumbgpnodeconfigs.cilium.io "$n" -o jsonpath='{.status.bgpInstances[*].peers[?(@.peerAddress=="'"${ROUTER_IP}"'")].peeringState}' 2>/dev/null)" == established ]] || return 1
  done
  [[ "$(established)" == 3 ]]
}
t2() {
  local n cidr pod
  for n in "${NODES[@]}"; do
    cidr="$(kubectl get node "$n" -o jsonpath='{.spec.podCIDR}' 2>/dev/null)"
    [[ -n "$cidr" && "$(docker exec "$ROUTER" ip route show "$cidr" 2>/dev/null)" == *"via $(node_ip "$n") "* ]] || return 1
  done
  pod="$(kubectl -n "$ns" get pods -l app=web -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)"
  [[ -n "$pod" && "$(from_client "http://${pod}:8080/hostname")" == web-* ]]
}
t3() {
  local ip
  [[ "$(kubectl get ciliumloadbalancerippools.cilium.io ch59-bgp-pool -o jsonpath='{.spec.blocks[0].cidr} {.spec.serviceSelector.matchLabels.bgp}' 2>/dev/null)" == "10.59.0.0/24 announce" ]] || return 1
  [[ "$(kubectl -n "$ns" get service web-bgp -o jsonpath='{.spec.type} {.spec.ports[0].port} {.metadata.labels.bgp}' 2>/dev/null)" == "LoadBalancer 80 announce" ]] || return 1
  ip="$(lb_ip web-bgp)"
  [[ -n "$ip" ]] && in_cidr "$ip" 10.59.0.0/24 &&
    [[ -n "$(docker exec "$ROUTER" ip route show "$ip" 2>/dev/null)" ]] &&
    [[ "$(from_client "http://${ip}/hostname")" == web-* ]]
}
t4() {
  local ip
  [[ "$(kubectl get ciliumloadbalancerippools.cilium.io ch59-l2-pool -o jsonpath='{.spec.blocks[0].cidr} {.spec.serviceSelector.matchLabels.l2}' 2>/dev/null)" == "172.18.59.0/28 announce" ]] || return 1
  [[ "$(kubectl get ciliuml2announcementpolicies.cilium.io ch59-l2 -o jsonpath='{.spec.loadBalancerIPs} {.spec.serviceSelector.matchLabels.l2}' 2>/dev/null)" == "true announce" ]] || return 1
  [[ "$(kubectl -n "$ns" get service web-l2 -o jsonpath='{.spec.type} {.spec.ports[0].port} {.metadata.labels.l2}' 2>/dev/null)" == "LoadBalancer 80 announce" ]] || return 1
  ip="$(lb_ip web-l2)"
  [[ -n "$ip" ]] && in_cidr "$ip" 172.18.59.0/28 && [[ "$(from_client "http://${ip}/hostname")" == web-* ]]
}
t5() {
  answer_is "${LAB_ANSWERS}/l2-node" \
    "$(kubectl -n kube-system get lease "cilium-l2announce-${ns}.web-l2" -o jsonpath='{.spec.holderIdentity}' 2>/dev/null)"
}

check 1 "every node peers with the router (172.18.59.254, AS 65000) from AS 65010, through CiliumBGPClusterConfig ch59 and CiliumBGPPeerConfig ch59" \
  "kubectl get ciliumbgpnodeconfigs -o yaml shows each node's sessions; docker exec ${ROUTER} vtysh -c 'show bgp summary'" t1
check 2 "the router has a route for each node's Pod CIDR via that node, and ${CLIENT} reaches a web Pod at its own address" \
  "A CiliumBGPAdvertisement labelled advertise=ch59 with advertisementType: PodCIDR" t2
check 3 "web-bgp (LoadBalancer, port 80) has an address from ch59-bgp-pool (10.59.0.0/24), the router has a route for it, and ${CLIENT} reaches web through it" \
  "Add advertisementType: Service with addresses [LoadBalancerIP] and a selector for bgp=announce" t3
check 4 "web-l2 (LoadBalancer, port 80) has an address from ch59-l2-pool (172.18.59.0/28), announced with ARP by policy ch59-l2, and ${CLIENT} reaches web through it" \
  "A CiliumL2AnnouncementPolicy (cilium.io/v2alpha1) with interfaces [\"^eth0\$\"] and loadBalancerIPs: true" t4
check 5 "${LAB_ANSWERS}/l2-node holds the name of the node that answers ARP for web-l2's address" \
  "kubectl -n kube-system get leases | grep l2announce" t5
finish_checks
