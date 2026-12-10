# Part VIII simulator: solutions

Read these after scoring. Every answer starts with
`kubectl config use-context p8-a`.

## Question 1 | The edge router

```bash
kubectl label node kbook-worker kbook-worker2 p8-bgp=peer
kubectl apply -f - <<'YAML'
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
YAML
kubectl -n p8-edge expose deployment shop --name=shop-lb --type=LoadBalancer --port=80 --target-port=8080 \
  --labels=exposure=bgp
kubectl -n p8-edge get service shop-lb -o jsonpath='{.status.loadBalancer.ingress[0].ip}' > /tmp/kbook/part8/1/ip
docker exec p8-router vtysh -c 'show bgp summary'       # two sessions, Established
docker exec p8-router ip route show $(cat /tmp/kbook/part8/1/ip)   # nexthop via both workers
docker exec p8-client curl -s http://$(cat /tmp/kbook/part8/1/ip)/hostname
```

The `nodeSelector` keeps the control-plane node from peering: the router
accepts any address in `172.18.0.0/16`, so without it there would be three
sessions. `kubectl expose --labels` puts the label on the Service, which is
what both the pool and the advertisement select. Chapter 59.

## Question 2 | The kiosk on the LAN

```bash
kubectl apply -f - <<'YAML'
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
YAML
kubectl -n p8-lan expose deployment kiosk --type=LoadBalancer --port=80 --target-port=8080
kubectl -n p8-lan get service kiosk          # EXTERNAL-IP from 172.18.80.0/28
docker exec p8-client curl -s http://<that address>/hostname
kubectl -n kube-system get lease cilium-l2announce-p8-lan.kiosk -o jsonpath='{.spec.holderIdentity}' \
  > /tmp/kbook/part8/2/node
```

LB-IPAM matches `io.kubernetes.service.namespace` against every Service's
namespace, so a pool can serve one namespace without labelling each Service. One node holds
the Lease for each address and answers ARP for it. Chapter 59.

## Question 3 | Payments need a fixed address

```bash
kubectl get ciliumegressgatewaypolicy payments-egress -o yaml
kubectl -n p8-pay get pods --show-labels           # app=payments, not payment
kubectl get nodes -l egress-gateway=true           # nothing
kubectl label node kbook-worker2 egress-gateway=true
kubectl patch ciliumegressgatewaypolicy payments-egress --type=json \
  -p '[{"op":"replace","path":"/spec/selectors/0/podSelector/matchLabels/app","value":"payments"}]'
for p in $(kubectl -n p8-pay get pods -l app=payments -o name); do
  kubectl -n p8-pay exec $p -- curl -s http://172.18.80.100:8080/clientip; echo
done
```

Two faults: the policy selected `app: payment`, which no Pod has, and no node
matched its `nodeSelector`. Both Pods now reach the bank as `172.18.80.50`.
Chapter 60.

## Question 4 | One Pod outside the mesh

```bash
kubectl -n p8-mesh get pods                        # orders is 1/1, the others 2/2
kubectl -n p8-mesh get deployment orders -o jsonpath='{.spec.template.metadata.annotations}'; echo
kubectl -n p8-mesh patch deployment orders --type=json \
  -p '[{"op":"remove","path":"/spec/template/metadata/annotations/sidecar.istio.io~1inject"}]'
kubectl -n p8-mesh rollout status deployment orders
kubectl -n p8-mesh exec deploy/client -c main -- curl -s http://orders/hostname
```

The namespace label turns injection on, but the annotation
`sidecar.istio.io/inject: "false"` on the Pod template opts one workload out.
Changing the template rolls out new Pods, which get the sidecar. Chapter 61.

## Question 5 | A canary with a deadline

```bash
kubectl -n p8-mesh apply -f - <<'YAML'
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
YAML
kubectl -n p8-mesh exec deploy/client -c main -- curl -s -o /dev/null -w '%{http_code} %{time_total}\n' \
  'http://web/shell?cmd=sleep%203'          # 504 after about 1 second
```

Chapter 61.

## Question 6 | A flaky backend

```bash
kubectl -n p8-mesh apply -f - <<'YAML'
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
for i in $(seq 10); do
  kubectl -n p8-mesh exec deploy/client -c main -- curl -s -o /dev/null -w '%{http_code} ' http://flaky/hostname
done; echo
```

Istio's retries try a different endpoint than the one that failed, so with
two endpoints every request that meets the broken one gets its answer from the
good one. Outlier detection alone is not enough: it ejects the broken
endpoint only after it has already failed some requests. Chapter 61.

## Question 7 | Serve the chat model

```bash
kubectl -n p8-llm get pods                         # chat-epp is not ready: its pool does not exist yet
kubectl -n p8-llm apply -f - <<'YAML'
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
kubectl -n p8-llm get httproute chat -o jsonpath='{.status.parents[0].conditions[*].type}'; echo
kubectl -n p8-llm exec deploy/client -- curl -s -i http://llm-gw-istio/v1/completions \
  -H 'Content-Type: application/json' \
  -d '{"model": "kbook/chat-8b", "prompt": "Hello", "max_tokens": 100, "ignore_eos": true}' | head -12
```

The answer carries `x-inference-pod` (a `chat` Pod) and
`x-went-into-resp-headers` (the picker handled it). The `chat-v2` route only
matches requests with its header, so it does not catch these. Chapter 63.

## Question 8 | Version 2 goes through its picker

```bash
kubectl -n p8-llm logs deploy/llm-gw-istio | grep ext_proc | tail -1   # Cluster not available
kubectl -n p8-llm get inferencepool chat-v2 -o jsonpath='{.spec.endpointPickerRef}'; echo   # port 9003
kubectl -n p8-llm get service chat-v2-epp                               # 9002/TCP
kubectl -n p8-llm patch inferencepool chat-v2 --type=merge \
  -p '{"spec": {"endpointPickerRef": {"port": {"number": 9002}}}}'
kubectl -n p8-llm exec deploy/client -- curl -s -i http://llm-gw-istio/v1/completions \
  -H 'x-model-version: v2' -H 'Content-Type: application/json' \
  -d '{"model": "kbook/chat-8b", "prompt": "Hi", "max_tokens": 2}' | grep -i -e '^HTTP' -e x-inference-pod
```

The pool named the picker's health port, 9003, which its Service does not
serve, so the Gateway had no route to the picker and, failing closed, answered
`500`. Switching to `FailOpen` would hide the fault: requests would get
answers, but without the picker's choice. Chapter 63.
