# Solutions: CKNE simulator

Read these after scoring. `solve.sh` in this folder does the same for the
test loop. Addresses, ports, and the clients at fault in Questions 2 and 15
to 17 change with every setup; the examples use one set.

```bash
source versions.env        # CILIUM_VERSION, for helm
```

## Question 1 | A smaller MTU

The MTU is the Helm value `MTU`. Question 13's three values fit into the same
upgrade, and then the agents restart only once:

```bash
helm upgrade cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" -n kube-system --reuse-values \
  --set MTU=1400 \
  --set encryption.enabled=true --set encryption.type=wireguard --set encryption.nodeEncryption=true
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
```

Without `--reuse-values`, the upgrade would put every other setting back to
the chart's default, kube-proxy replacement included. The upgrade only
changes the ConfigMap; the agents read it when they start. A restarted agent
also changes the Pods that are already running:

```bash
kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.mtu}{"\n"}'
docker exec kbook-worker cat /sys/class/net/cilium_vxlan/mtu
kubectl -n ckne-core exec deploy/web -- cat /sys/class/net/eth0/mtu
kubectl -n ckne-core exec deploy/probe -c shell -- ip route
```

```text
1400
1400
1400
default via 10.244.2.55 dev eth0 mtu 1255
10.244.2.55 dev eth0 scope link
```

The route's MTU is smaller than the device's: Cilium takes off the room that
the VXLAN header needs (1350), and WireGuard's as well once Question 13 is
done (1255).

## Question 2 | Where does it go?

`sniffer` shares the node's network, so it sees the Pod's side of `beacon`'s
veth pair and the node's `eth0`. Capture on every interface, by the Pod's
address:

```bash
kubectl -n ckne-core get pod beacon -o jsonpath='{.status.podIP}{"\n"}'
kubectl -n ckne-core exec sniffer -- tcpdump -nn -i any -c 2 udp and src host 10.244.2.18
```

```text
16:31:28.482318 lxce0f42e4afe59 In  IP 10.244.2.18.45689 > 172.18.120.11.30443: UDP, length 5
```

That is the destination. The Pod's address does not show on `eth0`, because
Cilium masquerades traffic that leaves the cluster. Capture there by the
destination:

```bash
kubectl -n ckne-core exec sniffer -- tcpdump -nn -i eth0 -c 2 udp and dst host 172.18.120.11 and dst port 30443
```

```text
16:31:28.482402 IP 172.18.0.3.45689 > 172.18.120.11.30443: UDP, length 5
```

```bash
echo 172.18.120.11:30443 > /tmp/kbook/ckne/2/destination
echo 172.18.0.3 > /tmp/kbook/ckne/2/source
```

The source is `kbook-worker`'s own address (`kubectl get nodes -o wide`).

## Question 3 | A report without its database

Ask DNS and the resolver library separately:

```bash
kubectl -n ckne-core exec deploy/report -c shell -- dig +short db.ckne-core.svc.cluster.local
kubectl -n ckne-core exec deploy/report -c shell -- getent hosts db
kubectl -n ckne-core exec deploy/report -c shell -- cat /etc/hosts
```

```text
10.96.42.226
10.96.99.99       db  db
# Kubernetes-managed hosts file.
127.0.0.1	localhost
...
# Entries added by HostAliases.
10.96.99.99	db
```

DNS is right, but `curl` never asks it: `/etc/hosts` comes first, and the Pod
template pins `db` to an address that no longer exists. The kubelet writes
that file, so an edit inside the container would not last. Take the entry out
of the template:

```bash
kubectl -n ckne-core patch deployment report --type=merge -p '{"spec":{"template":{"spec":{"hostAliases":null}}}}'
kubectl -n ckne-core rollout status deployment/report
kubectl -n ckne-core exec deploy/report -c shell -- curl -s -m 3 http://db:8080/hostname
```

## Question 4 | A Service for a server outside the cluster

A Service without a selector gets no EndpointSlice from Kubernetes; you write
it. The label `kubernetes.io/service-name` ties it to the Service, and the
port's name must be the same on both sides.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: warehouse
  namespace: ckne-shop
spec:
  ports:
    - name: http
      port: 80
      targetPort: 8080
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: warehouse-1
  namespace: ckne-shop
  labels:
    kubernetes.io/service-name: warehouse
addressType: IPv4
ports:
  - name: http
    port: 8080
    protocol: TCP
endpoints:
  - addresses: ["172.18.120.20"]
```

```bash
kubectl -n ckne-shop exec deploy/client -c shell -- curl -s -m 3 http://warehouse/hostname
```

An ExternalName Service would not do: it has no address of its own, only a
DNS alias, and it cannot change the port.

## Question 5 | An answer from the wrong Pod

```bash
kubectl -n ckne-shop get endpointslices -l kubernetes.io/service-name=quotes \
  -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name}{"\n"}{end}'
kubectl -n ckne-shop get service quotes -o jsonpath='{.spec.selector}{"\n"}'
kubectl -n ckne-shop get pods -l tier=backend --show-labels
```

Four endpoints, one of them an `audit` Pod: the selector is `tier: backend`,
a label both Deployments carry. Select by the label only `quotes` has:

```bash
kubectl -n ckne-shop patch service quotes --type=json \
  -p '[{"op": "replace", "path": "/spec/selector", "value": {"app": "quotes"}}]'
```

## Question 6 | The company's zone

```bash
kubectl -n ckne-dns get service corp-dns
kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}'
```

The block for `corp.test` forwards to an address that is not the Service's.
Put in the ClusterIP of `corp-dns`, and add a `hosts` block for the one name
CoreDNS answers itself:

```text
corp.test:53 {
    errors
    cache 30
    hosts {
        192.0.2.99 vpn.corp.test
        fallthrough
    }
    forward . 10.96.213.56
}
```

Without `fallthrough`, `hosts` would answer every other name of the zone with
NXDOMAIN and `forward` would never be asked. Edit the ConfigMap
(`kubectl -n kube-system edit configmap coredns`), then restart CoreDNS; its
`reload` plugin would also pick the file up, a minute or two later.

```bash
kubectl -n kube-system rollout restart deployment coredns
kubectl -n kube-system rollout status deployment coredns
kubectl -n ckne-shop exec deploy/client -c shell -- dig +short api.corp.test vpn.corp.test kubernetes.default.svc.cluster.local
```

## Question 7 | Routes through a shared Gateway

The Route's status says why it is not attached, and the Gateway says what it
asks for:

```bash
kubectl -n ckne-shop get httproute shop -o jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].reason}{"\n"}'
kubectl -n ckne-gw get gateway edge -o jsonpath='{.spec.listeners[0].allowedRoutes}{"\n"}'
```

```text
NotAllowedByListeners
{"namespaces":{"from":"Selector","selector":{"matchLabels":{"edge-access":"granted"}}}}
```

```bash
kubectl label namespace ckne-shop edge-access=granted
```

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: preview
  namespace: ckne-shop
spec:
  parentRefs:
    - name: edge
      namespace: ckne-gw
  hostnames: ["preview.ckne.test"]
  rules:
    - filters:
        - type: RequestHeaderModifier
          requestHeaderModifier:
            set:
              - name: x-preview
                value: "true"
      backendRefs:
        - name: preview
          port: 80
```

```bash
gw="$(kubectl -n ckne-gw get gateway edge -o jsonpath='{.status.addresses[0].value}')"
docker exec ckne-client curl -s -H 'Host: shop.ckne.test' "http://${gw}/hostname"
docker exec ckne-client curl -s -H 'Host: preview.ckne.test' "http://${gw}/header?key=x-preview"
```

## Question 8 | The router learns nothing

Two faults, one behind the other. First the session:

```bash
docker exec ckne-router vtysh -c 'show running-config' | grep remote-as
kubectl get ciliumbgpclusterconfigs ckne -o jsonpath='{.spec.bgpInstances[0].localASN}{"\n"}'
```

```text
 neighbor CLUSTER remote-as 65120
65102
```

The router refuses a peer that names another AS than the one it expects.

```bash
kubectl patch ciliumbgpclusterconfigs ckne --type=json \
  -p '[{"op": "replace", "path": "/spec/bgpInstances/0/localASN", "value": 65120}]'
docker exec ckne-router vtysh -c 'show bgp summary'
```

Now three sessions are up, with `0` under `State/PfxRcd`: the nodes announce
nothing. The peer configuration picks advertisements by a label that the
advertisement does not have:

```bash
kubectl get ciliumbgppeerconfigs ckne -o jsonpath='{.spec.families[0].advertisements}{"\n"}'
kubectl get ciliumbgpadvertisements --show-labels
kubectl label ciliumbgpadvertisements ckne-pods advertise=ckne --overwrite
docker exec ckne-router ip route | grep 10.244
docker exec ckne-client curl -s -m 3 "http://$(kubectl -n ckne-edge get pods -l app=dash -o jsonpath='{.items[0].status.podIP}'):8080/hostname"
```

## Question 9 | An address nobody answers for

```bash
kubectl get ciliuml2announcementpolicies ckne-lan -o jsonpath='{.spec}{"\n"}'
docker exec kbook-worker ip -br link | grep -v lxc
```

The policy announces on interfaces that match `^ens[0-9]+$`, and the nodes
have `eth0`. Nothing complains: a node holds the lease for the Service and
answers on no interface. Fix the pattern, and select the one node:

```bash
kubectl patch ciliuml2announcementpolicies ckne-lan --type=merge -p '{"spec": {"interfaces": ["^eth0$"],
  "nodeSelector": {"matchExpressions": null, "matchLabels": {"kubernetes.io/hostname": "kbook-worker2"}}}}'
```

The node that announces holds a Lease in `kube-system`, and it answers ARP
with the MAC address of its `eth0`:

```bash
kubectl -n kube-system get lease cilium-l2announce-ckne-edge.kiosk
ip="$(kubectl -n ckne-edge get service kiosk -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
docker exec ckne-client arping -c 2 -I eth0 "$ip"
docker exec kbook-worker2 cat /sys/class/net/eth0/address
docker exec ckne-client curl -s -m 3 "http://${ip}/hostname"
```

## Question 10 | One address towards the clearing house

```bash
kubectl label node kbook-worker2 egress-gateway=true
```

```yaml
apiVersion: cilium.io/v2
kind: CiliumEgressGatewayPolicy
metadata:
  name: pay-egress
spec:
  selectors:
    - podSelector:
        matchLabels:
          io.kubernetes.pod.namespace: ckne-pay
  destinationCIDRs: ["172.18.120.96/28"]
  excludedCIDRs: ["172.18.120.110/32"]
  egressGateway:
    nodeSelector:
      matchLabels:
        egress-gateway: "true"
    egressIP: 172.18.120.50
```

The policy is cluster-wide, so the Namespace is a label in the Pod selector.
`excludedCIDRs` cuts the monitor out of the destination range.

```bash
kubectl -n ckne-pay exec deploy/teller -c shell -- curl -s -m 3 http://172.18.120.100:8080/clientip
kubectl -n ckne-pay exec deploy/teller -c shell -- curl -s -m 3 http://172.18.120.110:8080/clientip
```

The bank sees `172.18.120.50`, the monitor the address of `teller`'s node.

## Question 11 | One policy around the ledger

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ledger
  namespace: ckne-ledger
spec:
  podSelector:
    matchLabels:
      app: ledger
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: clerk
      ports:
        - {protocol: TCP, port: 8080}
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: ckne-ops
          podSelector:
            matchLabels:
              app: monitor
      ports:
        - {protocol: TCP, port: 9090}
  egress:
    - to:
        - ipBlock:
            cidr: 172.18.120.100/32
      ports:
        - {protocol: TCP, port: 8080}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
```

`namespaceSelector` and `podSelector` in one list entry mean both must match.
As two entries they would mean either: every Pod of `ckne-ops`, and every
`monitor` Pod of `ckne-ledger`. Each ingress rule has its own port, so
neither client reaches the other's port.

## Question 12 | By name only

```yaml
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: sync-egress
  namespace: ckne-sync
spec:
  endpointSelector:
    matchLabels:
      app: sync
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: kube-dns
      toPorts:
        - ports:
            - {port: "53", protocol: ANY}
          rules:
            dns:
              - matchPattern: "*"
    - toFQDNs:
        - matchName: api.partner.test
      toPorts:
        - ports:
            - {port: "8080", protocol: TCP}
    - toEndpoints:
        - {}
```

The `dns` rule sends the lookups through Cilium's DNS proxy. That is where
Cilium learns which addresses `api.partner.test` has; without it, the
`toFQDNs` rule matches nothing. The empty selector in the last rule means
every Pod of the policy's own Namespace.

```bash
kubectl -n ckne-sync exec deploy/sync -c shell -- curl -s -m 3 http://api.partner.test:8080/hostname
kubectl -n ckne-sync exec deploy/sync -c shell -- curl -s -m 3 http://other.partner.test:8080/hostname
```

## Question 13 | Nothing in clear text between the nodes

The values are in Question 1's command: `encryption.enabled=true`,
`encryption.type=wireguard`, and `encryption.nodeEncryption=true`, then a
restart of the agents.

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg encrypt status
kubectl -n ckne-core exec sniffer -- tcpdump -nn -i eth0 -c 4 udp port 51871
```

```text
Encryption: Wireguard
Interface: cilium_wg0
	Public key: hyxPmEFP6a8RUPdJLOkdDrq3iA9fyw/UHb3RO1wAMjI=
	Number of peers: 2
```

Without `nodeEncryption`, only traffic between Pods is encrypted, and the
request from `kbook-worker` itself would still be readable. Node encryption
leaves out the control plane node by default, which is why the question asks
about the two workers.

## Question 14 | HTTPS for the portal

Three objects: the listener, the grant in the Secret's Namespace, and a Route
for each listener.

```bash
kubectl -n ckne-portal patch gateway portal --type=json -p '[{"op": "add", "path": "/spec/listeners/-", "value":
  {"name": "https", "protocol": "HTTPS", "port": 443, "hostname": "portal.ckne.test",
   "tls": {"mode": "Terminate", "certificateRefs": [{"name": "portal-tls", "namespace": "ckne-certs"}]}}}]'
```

```yaml
apiVersion: gateway.networking.k8s.io/v1beta1
kind: ReferenceGrant
metadata:
  name: portal-tls
  namespace: ckne-certs
spec:
  from:
    - group: gateway.networking.k8s.io
      kind: Gateway
      namespace: ckne-portal
  to:
    - group: ""
      kind: Secret
      name: portal-tls
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: portal
  namespace: ckne-portal
spec:
  parentRefs:
    - name: portal
      sectionName: https
  hostnames: ["portal.ckne.test"]
  rules:
    - backendRefs:
        - name: portal
          port: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: portal-redirect
  namespace: ckne-portal
spec:
  parentRefs:
    - name: portal
      sectionName: http
  hostnames: ["portal.ckne.test"]
  rules:
    - filters:
        - type: RequestRedirect
          requestRedirect:
            scheme: https
            statusCode: 301
```

Without the grant, the listener's condition `ResolvedRefs` is false with the
reason `RefNotPermitted`. A grant without `name` would open every Secret of
`ckne-certs`. The Route `portal` had no `sectionName`, so it was attached to
every listener; left like that, plain HTTP would keep serving the pages.

```bash
gw="$(kubectl -n ckne-portal get gateway portal -o jsonpath='{.status.addresses[0].value}')"
docker exec ckne-client curl -s --cacert /tmp/ca.crt --resolve "portal.ckne.test:443:${gw}" https://portal.ckne.test/hostname
docker exec ckne-client curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' --resolve "portal.ckne.test:80:${gw}" http://portal.ckne.test/hostname
```

```text
portal-6b9b866cf9-sxpbt
301 https://portal.ckne.test:443/hostname
```

## Question 15 | One server, one client, one status

Every agent counts the requests that its own node's proxy saw, so ask all
three nodes:

```bash
for n in kbook-control-plane kbook-worker kbook-worker2; do
  docker exec "$n" curl -s localhost:9965/metrics
done | grep '^hubble_http_requests_total' | grep 'status="5'
```

```text
hubble_http_requests_total{destination_namespace="ckne-apps",destination_workload="orders",method="GET",protocol="HTTP/1.1",reporter="server",source_app="partner",source_namespace="ckne-apps",status="503"} 22
```

```bash
echo orders > /tmp/kbook/ckne/15/workload
echo 503 > /tmp/kbook/ckne/15/status
echo partner > /tmp/kbook/ckne/15/client
```

The 404 and 403 series are other stories (the second one is Question 16's).

## Question 16 | Who is trying to delete?

The requests go through Cilium's HTTP proxy because of `api-http`, so Hubble
has them as HTTP flows. Ask the Relay, which has every node's flows:

```bash
relay="$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')"
kubectl -n kube-system exec ds/cilium -c cilium-agent -- \
  hubble observe --server "${relay}:80" --namespace ckne-apps --protocol http --http-method DELETE --last 4
```

```text
Dec 16 16:31:38.283: ckne-apps/partner-cffff7dbf-qmvcm:40732 (ID:35047) -> ckne-apps/prices-86456c677-qsp42:8080 (ID:42190) http-request DROPPED (HTTP/1.1 DELETE http://prices/items/7469)
Dec 16 16:31:38.283: ckne-apps/partner-cffff7dbf-qmvcm:40732 (ID:35047) <- ckne-apps/prices-86456c677-qsp42:8080 (ID:42190) http-response FORWARDED (HTTP/1.1 403 1ms (DELETE http://prices/items/7469))
```

```bash
echo partner > /tmp/kbook/ckne/16/client
echo /items/7469 > /tmp/kbook/ckne/16/path
```

## Question 17 | May this policy go?

A policy verdict names the policy that allowed the connection:

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- \
  hubble observe --server "${relay}:80" --namespace ckne-apps --type policy-verdict \
  --to-label app=archive --print-policy-names --last 20
```

```text
Dec 16 16:31:37.992: ckne-apps/web-7dcb4c7567-2b5ch:38056 (ID:6201) -> ckne-apps/archive-7556bdb7cd-4twql:8080 (ID:17868) policy-verdict:L3-L4 INGRESS ALLOWED BY archive-clients (NetworkPolicy) (TCP Flags: SYN)
Dec 16 16:31:38.126: 10.244.1.133:42654 (host) -> ckne-apps/archive-7556bdb7cd-4twql:8080 (ID:17868) policy-verdict:L3-Only INGRESS ALLOWED (TCP Flags: SYN)
Dec 16 16:31:38.308: ckne-apps/partner-cffff7dbf-qmvcm:42078 (ID:35047) -> ckne-apps/archive-7556bdb7cd-4twql:8080 (ID:17868) policy-verdict:L3-L4 INGRESS ALLOWED BY legacy-access (NetworkPolicy) (TCP Flags: SYN)
```

```bash
echo partner > /tmp/kbook/ckne/17/client
echo 8080 > /tmp/kbook/ckne/17/port
```

`web` is let in by `archive-clients`, and the lines from `(host)` are the
kubelet's probes. The other client with the label never calls `archive`, so
the labels alone would not have told you. For about a minute after the agents
restart, verdicts carry no policy names; ask again then.
