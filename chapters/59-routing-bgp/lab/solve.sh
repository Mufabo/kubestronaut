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

kubectl apply -f - >/dev/null <<YAML
# Task 1: every node peers with the router
apiVersion: cilium.io/v2
kind: CiliumBGPClusterConfig
metadata:
  name: ch59
spec:
  bgpInstances:
    - name: ch59
      localASN: 65010
      peers:
        - name: router
          peerASN: 65000
          peerAddress: ${ROUTER_IP}
          peerConfigRef:
            name: ch59
---
apiVersion: cilium.io/v2
kind: CiliumBGPPeerConfig
metadata:
  name: ch59
spec:
  families:
    - afi: ipv4
      safi: unicast
      advertisements:
        matchLabels:
          advertise: ch59
---
# Tasks 2 and 3: Pod CIDRs, and the addresses of Services labelled bgp=announce
apiVersion: cilium.io/v2
kind: CiliumBGPAdvertisement
metadata:
  name: ch59
  labels:
    advertise: ch59
spec:
  advertisements:
    - advertisementType: PodCIDR
    - advertisementType: Service
      service:
        addresses: [LoadBalancerIP]
      selector:
        matchLabels:
          bgp: announce
---
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: ch59-bgp-pool
spec:
  blocks:
    - cidr: 10.59.0.0/24
  serviceSelector:
    matchLabels: {bgp: announce}
---
apiVersion: v1
kind: Service
metadata:
  name: web-bgp
  namespace: ${ns}
  labels: {bgp: announce}
spec:
  type: LoadBalancer
  selector: {app: web}
  ports:
    - port: 80
      targetPort: 8080
---
# Task 4: an address on the kind network, answered with ARP
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: ch59-l2-pool
spec:
  blocks:
    - cidr: 172.18.59.0/28
  serviceSelector:
    matchLabels: {l2: announce}
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: ch59-l2
spec:
  serviceSelector:
    matchLabels: {l2: announce}
  interfaces: ["^eth0$"]
  loadBalancerIPs: true
---
apiVersion: v1
kind: Service
metadata:
  name: web-l2
  namespace: ${ns}
  labels: {l2: announce}
spec:
  type: LoadBalancer
  selector: {app: web}
  ports:
    - port: 80
      targetPort: 8080
YAML

# Every node reports its session in its CiliumBGPNodeConfig's status, a little
# after the session itself is up.
sessions_reported() {
  local n
  for n in "${CLUSTER_NAME}-control-plane" "${CLUSTER_NAME}-worker" "${CLUSTER_NAME}-worker2"; do
    [[ "$(kubectl get ciliumbgpnodeconfigs.cilium.io "$n" -o jsonpath='{.status.bgpInstances[*].peers[?(@.peerAddress=="'"${ROUTER_IP}"'")].peeringState}' 2>/dev/null)" == established ]] || return 1
  done
}
wait_for "every node to report its BGP session as established" 120 sessions_reported
lb_ip() { kubectl -n "$ns" get service "$1" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null; }
reachable() {
  local bgp l2
  bgp="$(lb_ip web-bgp)" l2="$(lb_ip web-l2)"
  [[ -n "$bgp" && -n "$l2" ]] &&
    [[ "$(docker exec "$CLIENT" curl -s -m 3 "http://${bgp}/hostname")" == web-* ]] &&
    [[ "$(docker exec "$CLIENT" curl -s -m 3 "http://${l2}/hostname")" == web-* ]]
}
wait_for "both Services to answer the client" 120 reachable

# Task 5: the lease holder is the node that answers ARP for the address.
holder() { kubectl -n kube-system get lease "cilium-l2announce-${ns}.web-l2" -o jsonpath='{.spec.holderIdentity}' 2>/dev/null; }
wait_for "the announcement lease" 60 holder
holder > "${LAB_ANSWERS}/l2-node"
