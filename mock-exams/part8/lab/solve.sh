#!/usr/bin/env bash
# Reference solution for the Part VIII simulator.
set -euo pipefail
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

# 1: the workers peer with the router and advertise shop-lb's address.
k label node "${CLUSTER_NAME}-worker" "${CLUSTER_NAME}-worker2" p8-bgp=peer --overwrite >/dev/null
k apply -f - >/dev/null <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumBGPClusterConfig
metadata:
  name: p8
spec:
  nodeSelector:
    matchLabels:
      p8-bgp: peer
  bgpInstances:
    - name: p8
      localASN: 65080
      peers:
        - name: router
          peerAddress: 172.18.80.254
          peerASN: 65000
          peerConfigRef:
            name: p8
---
apiVersion: cilium.io/v2
kind: CiliumBGPPeerConfig
metadata:
  name: p8
spec:
  families:
    - afi: ipv4
      safi: unicast
      advertisements:
        matchLabels:
          advertise: p8
---
apiVersion: cilium.io/v2
kind: CiliumBGPAdvertisement
metadata:
  name: p8-shop
  labels:
    advertise: p8
spec:
  advertisements:
    - advertisementType: Service
      service:
        addresses: [LoadBalancerIP]
      selector:
        matchLabels:
          exposure: bgp
---
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: p8-bgp-pool
spec:
  blocks:
    - cidr: 10.80.0.0/24
  serviceSelector:
    matchLabels:
      exposure: bgp
---
apiVersion: v1
kind: Service
metadata:
  name: shop-lb
  namespace: p8-edge
  labels:
    exposure: bgp
spec:
  type: LoadBalancer
  selector:
    app: shop
  ports:
    - port: 80
      targetPort: 8080
YAML

# 2: an address for kiosk, announced with ARP.
k apply -f - >/dev/null <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: p8-l2-pool
spec:
  blocks:
    - cidr: 172.18.80.0/28
  serviceSelector:
    matchLabels:
      io.kubernetes.service.namespace: p8-lan
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: p8-l2
spec:
  interfaces: ["^eth0$"]
  loadBalancerIPs: true
---
apiVersion: v1
kind: Service
metadata:
  name: kiosk
  namespace: p8-lan
spec:
  type: LoadBalancer
  selector:
    app: kiosk
  ports:
    - port: 80
      targetPort: 8080
YAML

# 3: fix the policy's Pod selector, and label the gateway node.
k label node "${GW_NODE}" egress-gateway=true --overwrite >/dev/null
k patch ciliumegressgatewaypolicies.cilium.io payments-egress --type=json \
  -p '[{"op": "replace", "path": "/spec/selectors/0/podSelector/matchLabels/app", "value": "payments"}]' >/dev/null

# 4: orders opted out of the sidecar; let it in, and restart it.
k -n p8-mesh patch deployment orders --type=json \
  -p '[{"op": "remove", "path": "/spec/template/metadata/annotations/sidecar.istio.io~1inject"}]' >/dev/null

# 5 and 6: subsets, a 75/25 split with a deadline, and retries.
k -n p8-mesh apply -f - >/dev/null <<'YAML'
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: web
spec:
  host: web
  subsets:
    - name: v1
      labels:
        version: v1
    - name: v2
      labels:
        version: v2
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: web
spec:
  hosts: [web]
  http:
    - timeout: 1s
      route:
        - destination:
            host: web
            subset: v1
          weight: 75
        - destination:
            host: web
            subset: v2
          weight: 25
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: flaky
spec:
  hosts: [flaky]
  http:
    - retries:
        attempts: 3
        retryOn: 5xx
      route:
        - destination:
            host: flaky
YAML

# 7: the pool for chat, and a route to it with room for long answers.
k -n p8-llm apply -f - >/dev/null <<'YAML'
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata:
  name: chat
spec:
  selector:
    matchLabels:
      app: chat
  targetPorts:
    - number: 8000
  endpointPickerRef:
    name: chat-epp
    port:
      number: 9002
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: chat
spec:
  parentRefs:
    - name: llm-gw
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /v1
      timeouts:
        request: 120s
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: chat
YAML

# 8: the pool chat-v2 points at the picker's health port; its Service serves 9002.
k -n p8-llm patch inferencepool chat-v2 --type=merge -p '{"spec": {"endpointPickerRef": {"port": {"number": 9002}}}}' >/dev/null

# Answer files, once the addresses exist.
has_ip() { [[ -n "$(k -n "$1" get service "$2" -o jsonpath='{.status.loadBalancer.ingress[0].ip}')" ]]; }
wait_for "shop-lb's address" 120 has_ip p8-edge shop-lb
wait_for "kiosk's address" 120 has_ip p8-lan kiosk
k -n p8-edge get service shop-lb -o jsonpath='{.status.loadBalancer.ingress[0].ip}' > "${C}/1/ip"
lease() { k -n kube-system get lease cilium-l2announce-p8-lan.kiosk -o jsonpath='{.spec.holderIdentity}' 2>/dev/null; }
has_lease() { [[ -n "$(lease)" ]]; }
wait_for "an announcing node for kiosk" 120 has_lease
lease > "${C}/2/node"

# Wait until everything has settled, so scoring sees the final state.
k -n p8-mesh rollout status deployment/orders --timeout=180s >/dev/null
no_old() { [[ -z "$(k -n p8-mesh get pods -o jsonpath='{range .items[?(@.metadata.deletionTimestamp)]}{.metadata.name}{end}')" ]]; }
wait_for "the old orders Pod to be gone" 120 no_old
k -n p8-llm rollout status deployment/chat-epp --timeout=180s >/dev/null
routed() {
  local ip; ip="$(k -n p8-edge get service shop-lb -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
  [[ "$(docker exec "$CLIENT" curl -s -m 3 "http://${ip}/hostname")" == shop-* ]]
}
wait_for "the router to route shop-lb's address" 180 routed
egress() { [[ "$(k -n p8-pay exec deploy/payments -- curl -s -m 3 "http://${BANK_IP}:8080/clientip")" == "${EGRESS_IP}:"* ]]; }
wait_for "payments to leave through the egress gateway" 120 egress
llm() { [[ "$(llm_ask)" == *" picked 200" && "$(llm_ask -H 'x-model-version: v2')" == chat-v2-*" picked 200" ]]; }
wait_for "both model pools to answer through their pickers" 180 llm
