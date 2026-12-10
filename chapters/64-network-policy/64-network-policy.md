# Chapter 64: Kubernetes NetworkPolicy

> **Exams:** CKNE · D4 Network Security and Policy (Securing Traffic with Network Policies)
> **Difficulty:** Intermediate
> **Time:** ~45 min reading, ~45 min lab
> **Lab tier:** 1 (kind, profile `cilium`)
> **Prerequisites:** Chapter 36 (a first NetworkPolicy), Chapter 46 (packet filtering and conntrack), Chapter 58 (Hubble)

## Learning objectives

After this chapter you can:

- Read any NetworkPolicy and say which Pods it isolates, in which direction, and what it lets through
- Write default-deny, DNS, Pod-to-Pod, cross-namespace, and CIDR rules, with both ends of every flow
- Predict what a policy never blocks: the Pod's own node, a Pod reaching itself, and replies to allowed connections
- Test a set of policies as a matrix of sources and destinations, from each Pod's own identity
- Find which end dropped a flow with Hubble, and read the rules Cilium compiled for a Pod
- Name what the standard API cannot express, which Chapter 65 picks up

## Concepts

### A firewall for Pods, enforced by the CNI

A **NetworkPolicy** (`networking.k8s.io/v1`, namespaced) lists the flows
that the Pods it selects may have. Chapter 36 wrote a first one; this chapter
takes the API apart. Kubernetes only stores the object. The CNI plugin
enforces it (Chapter 49), and a CNI that does not, such as kindnet, ignores
every policy without a word.

Three rules decide everything:

- A Pod that no policy selects is not isolated: all traffic in and out is allowed.
- A Pod is **isolated** for a direction (ingress or egress) as soon as one policy that selects it names that direction. In that direction it then has only the traffic some selecting policy allows.
- Policies only add. There is no deny rule, no priority, and no order: what a Pod may do is the union of every rule that selects it.

A flow between two Pods passes two checks: egress at the sender and ingress
at the receiver. Each check applies only if that Pod is isolated in that
direction. Under a **default deny**, a policy that selects every Pod in a
namespace for both directions and allows nothing, every flow needs a rule at
both ends.

### The parts of a policy

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: api-ingress
  namespace: shop
spec:
  podSelector:              # the Pods in this namespace that the policy is about
    matchLabels:
      app: api
  policyTypes: ["Ingress"]  # the directions it isolates
  ingress:                  # allow rules: "from these peers, to these ports"
    - from:
        - podSelector:
            matchLabels:
              app: web
      ports:
        - port: http        # a number, or the name of a container port
```

- `podSelector` selects Pods in the policy's own namespace; `{}` selects them all.
- **`policyTypes`** lists the directions the policy isolates. Leave it out and the API server fills it in: always `Ingress`, plus `Egress` if the policy has `egress` rules. So a policy written only to allow some egress also isolates its Pods for ingress, with no ingress allowed.
- Each rule under `ingress` or `egress` allows traffic that matches one of its peers (`from` or `to`) and one of its ports. A rule without peers matches any peer; a rule without ports matches any port. `ingress: [{}]` allows everything in; no rules allow nothing.

A **peer** is one item in a `from` or `to` list:

| Peer | Matches |
| --- | --- |
| `podSelector: {matchLabels: {app: monitor}}` | Pods with that label in the policy's own namespace, and nowhere else |
| `namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: ops}}` | every Pod in the namespaces with that label |
| both keys in one item | Pods with that label in those namespaces (AND) |
| `namespaceSelector: {}` | every Pod in every namespace |
| `ipBlock: {cidr: 172.18.64.0/24, except: [172.18.64.20/32]}` | addresses in the CIDR, minus the exceptions; meant for addresses outside the cluster |

An **`ipBlock`** names addresses by CIDR, with `except` ranges cut out of
it. Separate items in one list are alternatives (OR). The label
`kubernetes.io/metadata.name` is on every namespace, set by the API server,
so it is the safe way to name one namespace.

Ports name the port on the Pod: the destination Pod's port, in both
directions. A name, like `http`, is looked up in each destination Pod's
container ports, so one rule can mean 8080 on one Pod and 5432 on another.
**`endPort`** turns a numeric `port` into a range (`port: 5000`,
`endPort: 5500`). `protocol` is `TCP` unless you write `UDP` or `SCTP`.

### Where a policy applies, and what it never blocks

A policy is checked against Pods, with Pod addresses and Pod ports. A
connection to a Service is translated to one of its Pods (Chapter 54) before
the policy decides, so policies never mention ClusterIPs or Service ports:
a rule for port 80 in front of a Service that sends to 5432 allows nothing
useful.

Enforcement is **stateful**: once a connection is allowed, its replies are
allowed too, through connection tracking (Chapter 46). You write rules for
the end that opens the connection, never for the replies.

Some traffic is never blocked:

- The Pod's own node. The kubelet's probes keep working under a default deny. Other nodes are peers like any other, and are blocked.
- A Pod reaching itself, even through its own Service, on Cilium.

When a connection leaves the cluster, the egress check happens before the
node masquerades it (Chapter 41): the rule matches the destination, and the
server outside sees the node's address. In the other direction, traffic that
arrives through a NodePort or a load balancer may have been translated to a
node's address already, so an `ipBlock` for the real client can miss it.

### How Cilium enforces a policy

Cilium does not filter by address. Each set of Pod labels has a security
identity (Chapter 58), and Cilium compiles the policies of each Pod into a
**policy map** in eBPF: entries of identity, port, protocol, and direction
that are allowed.

- Egress is checked as the packet leaves the sender: Cilium looks up the destination address's identity, then the sender's policy map.
- Ingress is checked as the packet reaches the receiver, with the sender's identity. Between nodes, that identity travels inside the VXLAN header.
- Addresses outside the cluster get CIDR identities, which `ipBlock` rules allow. Members of the cluster keep their own identities: a Pod is its labels, a node is `host` or `remote-node`, and the API server is `kube-apiserver`. So on Cilium an `ipBlock` never matches a Pod, even one inside the CIDR, and by default it matches neither the nodes nor the API server. The Kubernetes documentation says `ipBlock` is for addresses outside the cluster and leaves the rest to the CNI, so other plugins can behave differently.

Hubble (Chapter 58) records each decision as a **policy verdict**:
`policy-verdict:none EGRESS DENIED` means no rule matched at the sender,
`policy-verdict:none INGRESS DENIED` no rule at the receiver, and
`policy-verdict:L3-L4 INGRESS ALLOWED` that an address-and-port rule let it in.
The direction tells you which end lacks its rule.

### Packet walk: web calls api under a default deny

`web` (identity 21963) on `kbook-worker` opens a connection to the Service
`api`. Its Pod is on `kbook-worker2` (identity 22786) and listens on 8080.
Both ends have their rule.

```mermaid
sequenceDiagram
    participant W as web Pod (identity 21963)
    participant CW as Cilium on kbook-worker
    participant CA as Cilium on kbook-worker2
    participant A as api Pod (identity 22786, port 8080)
    W->>CW: SYN to the Service api, port 80
    Note over CW: Service translated: the api Pod, port 8080<br>destination address → identity 22786<br>web's policy map, egress: 22786 TCP 8080 allowed<br>conntrack: new connection
    CW->>CA: VXLAN, source identity 21963 in the header
    Note over CA: api's policy map, ingress: 21963 TCP 8080 allowed<br>conntrack: new connection
    CA->>A: SYN
    A->>CA: SYN-ACK
    Note over CA: conntrack: a reply, no policy lookup
    CA->>CW: VXLAN
    Note over CW: conntrack: a reply, no policy lookup
    CW->>W: SYN-ACK
```

*Text description:* web's SYN to the Service is translated to the api Pod's
address and port. Before it leaves web, Cilium finds the identity of that
address and looks in web's policy map for an egress entry for that identity
and port; there is one, so a conntrack entry is created and the packet is
tunnelled to the other node, carrying web's identity. There, Cilium looks in
api's policy map for an ingress entry for web's identity and port 8080, finds
one, and delivers the packet. The SYN-ACK and every later reply match the
conntrack entries on both nodes and pass without any policy lookup. Without
either entry, the SYN is dropped at that end and web's connection times out.

> **Why this matters for Kubernetes:** by default every Pod can open
> connections to every other Pod in the cluster, so one compromised Pod can
> probe everything. NetworkPolicy is the standard, portable way to cut that
> down to the flows an application really needs, and it is enforced next to
> each Pod rather than at the edge of the network.

### Testing a policy matrix

A **policy matrix** is a table of every source against every destination,
with the result you expect in each cell. Test every cell, especially the
ones that must fail: a policy that allows too much passes every test that
only checks what should work. Three habits help:

- Test from the Pod the policy selects, with `kubectl exec` into it or an ephemeral `kubectl debug` container in it. A separate test Pod has other labels, so it has another identity and tests another row.
- Test by address and port first, then by name: a DNS failure looks just like a policy failure.
- Use short timeouts (`curl -m 2`). A denied connection is a dropped packet, so it times out instead of being refused.

### What NetworkPolicy cannot express

The standard API stops at addresses, ports, and labels. It has:

- No deny rules and no priorities: you cannot allow a namespace except for one Pod, or let a platform team override an application team.
- No cluster-wide policy: each namespace needs its own.
- No layer 7: it cannot allow `GET /status` and refuse `DELETE /orders`.
- No names: egress to `api.partner.example` needs an address range, or a CNI policy that understands DNS.
- No logging: the API has no field for it; the CNI's tools (Hubble here) show the drops.
- No encryption: a policy decides whether a packet is delivered, not how (Chapter 66).

Chapter 65 covers the policies that fill these gaps: `CiliumNetworkPolicy`,
Calico's `GlobalNetworkPolicy`, and the Kubernetes `ClusterNetworkPolicy`.

## Guided walkthrough

The walkthrough needs the `cilium` cluster (`make cluster PROFILE=cilium`).
[`manifests/shop.yaml`](manifests/shop.yaml) creates three namespaces. In
`shop`, the Deployments `web` and `api` serve on port 8080 and `db` on 5432;
each Pod has a netshoot container named `shell` to test from, and each
Service listens on port 80. `stranger` in `shop`, `monitor` and `intruder` in
`ops`, and `monitor` in `dev` are netshoot Pods. Two test servers outside the
cluster, on the kind network, answer `/clientip`.

### Step 1: The shop, and a matrix to test it

```bash
docker run -d --name ch64-partner --network kind --ip 172.18.64.10 registry.k8s.io/e2e-test-images/agnhost:2.66.1 netexec --http-port=8080 >/dev/null
docker run -d --name ch64-other --network kind --ip 172.18.64.20 registry.k8s.io/e2e-test-images/agnhost:2.66.1 netexec --http-port=8080 >/dev/null
kubectl apply -f chapters/64-network-policy/manifests/shop.yaml
for ns in shop ops dev; do kubectl -n $ns wait --for=condition=Available deployment --all --timeout=300s >/dev/null; done
kubectl get pods -A -l 'app in (web,api,db,stranger,monitor,intruder)' -o wide
```

```text
namespace/shop created
namespace/ops created
namespace/dev created
deployment.apps/web created
service/web created
deployment.apps/api created
service/api created
deployment.apps/db created
service/db created
deployment.apps/stranger created
deployment.apps/monitor created
deployment.apps/intruder created
deployment.apps/monitor created
NAMESPACE   NAME                        READY   STATUS    RESTARTS   AGE   IP             NODE            NOMINATED NODE   READINESS GATES
dev         monitor-5cb94b9d45-vnqqr    1/1     Running   0          14s   10.244.2.220   kbook-worker2   <none>           <none>
ops         intruder-5ddcc75cb8-wq7bn   1/1     Running   0          14s   10.244.1.110   kbook-worker    <none>           <none>
ops         monitor-5cb94b9d45-sgqhx    1/1     Running   0          15s   10.244.2.195   kbook-worker2   <none>           <none>
shop        api-b9fdcdc76-ddkxt         2/2     Running   0          16s   10.244.1.150   kbook-worker    <none>           <none>
shop        db-7c9b5c8d86-pwvhb         2/2     Running   0          16s   10.244.1.34    kbook-worker    <none>           <none>
shop        stranger-79b6cbd9c7-7fxmc   1/1     Running   0          15s   10.244.2.85    kbook-worker2   <none>           <none>
shop        web-8498968cf8-xgq7x        2/2     Running   0          16s   10.244.1.223   kbook-worker    <none>           <none>
```

The matrix: from each test Pod, one request to each Service's ClusterIP
(so that DNS cannot confuse the result), with a two-second timeout. Define
the function in your shell:

```bash
matrix() {
  local from to ip
  printf '%-16s' from; for to in web api db; do printf '%-6s' "$to"; done; echo
  for from in shop/web shop/api shop/stranger ops/monitor ops/intruder dev/monitor; do
    printf '%-16s' "$from"
    for to in web api db; do
      ip=$(kubectl -n shop get service "$to" -o jsonpath='{.spec.clusterIP}')
      if [[ $from == shop/$to ]]; then printf '%-6s' self
      elif kubectl -n "${from%/*}" exec "deploy/${from#*/}" -c shell -- curl -s -o /dev/null -m 2 "http://$ip/" 2>/dev/null; then printf '%-6s' ok
      else printf '%-6s' -
      fi
    done
    echo
  done
}
matrix
```

```text
from            web   api   db    
shop/web        self  ok    ok    
shop/api        ok    self  ok    
shop/stranger   ok    ok    ok    
ops/monitor     ok    ok    ok    
ops/intruder    ok    ok    ok    
dev/monitor     ok    ok    ok    
```

With no policy, every cell is open, across namespaces too. The `self` cells
are a Pod reaching its own Service, which ends at itself and which Cilium
never blocks.

### Step 2: Default deny

[`manifests/default-deny.yaml`](manifests/default-deny.yaml) selects every
Pod in `shop` for both directions and allows nothing:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: shop
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
```

```bash
kubectl apply -f chapters/64-network-policy/manifests/default-deny.yaml
matrix
kubectl -n shop exec deploy/web -c shell -- dig +time=2 +tries=1 api.shop.svc.cluster.local
```

```text
networkpolicy.networking.k8s.io/default-deny created
from            web   api   db    
shop/web        self  -     -     
shop/api        -     self  -     
shop/stranger   -     -     -     
ops/monitor     -     -     -     
ops/intruder    -     -     -     
dev/monitor     -     -     -     
;; communications error to 10.96.0.10#53: timed out

; <<>> DiG 9.20.10 <<>> +time=2 +tries=1 api.shop.svc.cluster.local
;; global options: +cmd
;; no servers could be reached
command terminated with exit code 9
```

Everything into and out of `shop` stops, DNS included: a DNS query is
egress to the CoreDNS Pods. Hubble says so. The function `flows` asks the
Hubble Relay (Chapter 58) through the Cilium agent:

```bash
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
flows() { kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server "$relay:80" -o compact "$@"; }
flows --type policy-verdict --from-pod shop/web --last 1
```

```text
Dec 10 19:04:57.562: shop/web-8498968cf8-xgq7x:38999 (ID:21963) <> kube-system/coredns-559f6c778d-j2ttm:53 (ID:8426) policy-verdict:none EGRESS DENIED (UDP)
```

The Pods themselves are fine, because the kubelet's probes come from the
Pod's own node. Any other node is refused:

```bash
kubectl -n shop get pods
ip=$(kubectl -n shop get pod -l app=web -o jsonpath='{.items[0].status.podIP}')
kubectl -n shop get pod -l app=web -o custom-columns=POD:.metadata.name,IP:.status.podIP,NODE:.spec.nodeName
for n in kbook-control-plane kbook-worker kbook-worker2; do echo "$n: $(docker exec $n curl -s -o /dev/null -w "%{http_code}" -m 2 http://$ip:8080/)"; done
```

```text
NAME                        READY   STATUS    RESTARTS   AGE
api-b9fdcdc76-ddkxt         2/2     Running   0          68s
db-7c9b5c8d86-pwvhb         2/2     Running   0          68s
stranger-79b6cbd9c7-7fxmc   1/1     Running   0          67s
web-8498968cf8-xgq7x        2/2     Running   0          68s
POD                    IP             NODE
web-8498968cf8-xgq7x   10.244.1.223   kbook-worker
kbook-control-plane: 000
kbook-worker: 200
kbook-worker2: 000
```

### Step 3: Let DNS out

[`manifests/allow-dns.yaml`](manifests/allow-dns.yaml) lets every Pod in
`shop` send DNS to the CoreDNS Pods, and nowhere else. The two selectors sit
in one item, so they mean "Pods labelled `k8s-app: kube-dns` in
`kube-system`":

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
  namespace: shop
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
```

```bash
kubectl apply -f chapters/64-network-policy/manifests/allow-dns.yaml
kubectl -n shop exec deploy/web -c shell -- dig +short +time=2 +tries=1 api.shop.svc.cluster.local
kubectl -n shop exec deploy/web -c shell -- curl -s -m 2 http://api/hostname; echo "exit $?"
```

```text
networkpolicy.networking.k8s.io/allow-dns created
10.96.112.75
exit 28
```

Names resolve again. The request itself still times out (curl's exit code
28): no rule allows it yet.

### Step 4: Both ends of a flow

[`manifests/web-egress.yaml`](manifests/web-egress.yaml) lets web call the
api Pods on their port named `http`. It has no `policyTypes`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: web-egress
  namespace: shop
spec:
  podSelector:
    matchLabels:
      app: web
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: api
      ports:
        - port: http
```

```bash
kubectl apply -f chapters/64-network-policy/manifests/web-egress.yaml
kubectl -n shop get networkpolicy web-egress -o jsonpath='{.spec.policyTypes}{"\n"}'
kubectl -n shop exec deploy/web -c shell -- curl -s -m 2 http://api/hostname; echo "exit $?"
flows --type policy-verdict --from-pod shop/web --to-pod shop/api --last 1
```

```text
networkpolicy.networking.k8s.io/web-egress created
["Ingress","Egress"]
exit 28
Dec 10 19:05:15.262: shop/web-8498968cf8-xgq7x:39338 (ID:21963) <> shop/api-b9fdcdc76-ddkxt:8080 (ID:22786) policy-verdict:none INGRESS DENIED (TCP Flags: SYN)
```

Two lessons. The API server filled in `policyTypes` with both directions, so
this policy alone would also have cut off all traffic into web (here the
default deny already did). And the packet now gets out of web, but is denied
at api's ingress: the other end of the flow is missing.
[`manifests/api-ingress.yaml`](manifests/api-ingress.yaml) is that end, the
policy from the Concepts section:

```bash
kubectl apply -f chapters/64-network-policy/manifests/api-ingress.yaml
kubectl -n shop exec deploy/web -c shell -- curl -s -m 2 http://api/hostname; echo
flows --type policy-verdict --from-pod shop/web --to-pod shop/api --last 1
kubectl -n shop describe networkpolicy api-ingress
```

```text
networkpolicy.networking.k8s.io/api-ingress created
api-b9fdcdc76-ddkxt
Dec 10 19:05:19.925: shop/web-8498968cf8-xgq7x:39342 (ID:21963) -> shop/api-b9fdcdc76-ddkxt:8080 (ID:22786) policy-verdict:L3-L4 INGRESS ALLOWED (TCP Flags: SYN)
Name:         api-ingress
Namespace:    shop
Created on:   2026-12-10 19:05:16 +0000 UTC
Labels:       <none>
Annotations:  <none>
Spec:
  PodSelector:     app=api
  Allowing ingress traffic:
    To Port: http/TCP
    From:
      PodSelector: app=web
  Not affecting egress traffic
  Policy Types: Ingress
```

`kubectl describe` reads a policy back in words, which is the quickest way to
see what a YAML file really says.

### Step 5: Who counts as "from"

The monitor in `ops` should reach api.
[`manifests/api-monitor-or.yaml`](manifests/api-monitor-or.yaml) tries it
with two items under `from`; [`manifests/api-monitor.yaml`](manifests/api-monitor.yaml)
puts both selectors in one item. The difference is one dash:

```yaml
# api-monitor-or.yaml: two peers (OR)
      - from:
          - namespaceSelector:
              matchLabels:
                kubernetes.io/metadata.name: ops
          - podSelector:
              matchLabels:
                app: monitor
# api-monitor.yaml: one peer (AND)
      - from:
          - namespaceSelector:
              matchLabels:
                kubernetes.io/metadata.name: ops
            podSelector:
              matchLabels:
                app: monitor
```

```bash
kubectl apply -f chapters/64-network-policy/manifests/api-monitor-or.yaml
matrix
kubectl apply -f chapters/64-network-policy/manifests/api-monitor.yaml
matrix
```

```text
networkpolicy.networking.k8s.io/api-monitor created
from            web   api   db    
shop/web        self  ok    -     
shop/api        -     self  -     
shop/stranger   -     -     -     
ops/monitor     -     ok    -     
ops/intruder    -     ok    -     
dev/monitor     -     -     -     
networkpolicy.networking.k8s.io/api-monitor configured
from            web   api   db    
shop/web        self  ok    -     
shop/api        -     self  -     
shop/stranger   -     -     -     
ops/monitor     -     ok    -     
ops/intruder    -     -     -     
dev/monitor     -     -     -     
```

The OR version lets in every Pod in `ops`, intruder included. Its second
peer did not let in the monitor in `dev`: a `podSelector` on its own only
looks in the policy's own namespace. The AND version lets in exactly the
monitor in `ops`. The `ops` Pods needed no egress rule, because no policy
selects them.

### Step 6: The Pod's port, not the Service's

The Service `db` listens on port 80 and sends to port 5432 on its Pod.
[`manifests/api-db.yaml`](manifests/api-db.yaml) writes both ends of api to
db, with port 80 in each:

```bash
kubectl -n shop get service db -o wide
kubectl -n shop get endpointslices -l kubernetes.io/service-name=db
kubectl apply -f chapters/64-network-policy/manifests/api-db.yaml
kubectl -n shop exec deploy/api -c shell -- curl -s -m 2 http://db/hostname; echo "exit $?"
flows --type policy-verdict --from-pod shop/api --to-pod shop/db --last 1
```

```text
NAME   TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)   AGE     SELECTOR
db     ClusterIP   10.96.154.77   <none>        80/TCP    2m50s   app=db
NAME       ADDRESSTYPE   PORTS   ENDPOINTS     AGE
db-4prsh   IPv4          5432    10.244.1.34   2m49s
networkpolicy.networking.k8s.io/api-to-db created
networkpolicy.networking.k8s.io/db-ingress created
exit 28
Dec 10 19:06:46.846: shop/api-b9fdcdc76-ddkxt:49000 (ID:22786) <> shop/db-7c9b5c8d86-pwvhb:5432 (ID:10714) policy-verdict:none EGRESS DENIED (TCP Flags: SYN)
```

Hubble shows the packet as the policy sees it: to the db Pod on port 5432.
Fix both policies:

```bash
kubectl -n shop patch networkpolicy api-to-db --type=json -p '[{"op": "replace", "path": "/spec/egress/0/ports/0/port", "value": 5432}]'
kubectl -n shop patch networkpolicy db-ingress --type=json -p '[{"op": "replace", "path": "/spec/ingress/0/ports/0/port", "value": 5432}]'
kubectl -n shop exec deploy/api -c shell -- curl -s -m 2 http://db/hostname; echo
```

```text
networkpolicy.networking.k8s.io/api-to-db patched
networkpolicy.networking.k8s.io/db-ingress patched
db-7c9b5c8d86-pwvhb
```

### Step 7: Leaving the cluster

[`manifests/api-partners.yaml`](manifests/api-partners.yaml) lets api reach
the partners' network on port 8080, except one address:

```yaml
  egress:
    - to:
        - ipBlock:
            cidr: 172.18.64.0/24
            except: ["172.18.64.20/32"]
      ports:
        - protocol: TCP
          port: 8080
```

```bash
kubectl apply -f chapters/64-network-policy/manifests/api-partners.yaml
kubectl -n shop exec deploy/api -c shell -- curl -s -m 2 http://172.18.64.10:8080/clientip; echo
kubectl -n shop exec deploy/api -c shell -- curl -s -m 2 http://172.18.64.20:8080/clientip; echo "exit $?"
flows --type policy-verdict --from-pod shop/api --to-ip 172.18.64.20 --last 1
```

```text
networkpolicy.networking.k8s.io/api-partners created
172.18.0.4:36584
exit 28
Dec 10 19:06:56.446: shop/api-b9fdcdc76-ddkxt:54796 (ID:22786) <> 172.18.64.20:8080 (ID:16777224) policy-verdict:none EGRESS DENIED (TCP Flags: SYN)
```

The partner sees `172.18.0.4`, api's node: the policy allowed the
destination, then the node masqueraded the source. The exception got an
identity of its own, `16777224`, a CIDR identity that no rule allows.

Now try to reach the API server the same way, with an `ipBlock` for the
control plane node's address and port 6443:

```bash
cp=$(kubectl get node kbook-control-plane -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'); echo $cp
kubectl apply -f - <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: api-to-apiserver
  namespace: shop
spec:
  podSelector:
    matchLabels:
      app: api
  policyTypes: ["Egress"]
  egress:
    - to:
        - ipBlock:
            cidr: ${cp}/32
      ports:
        - protocol: TCP
          port: 6443
EOF
kubectl -n shop exec deploy/api -c shell -- curl -sk -m 3 https://kubernetes.default.svc/version; echo "exit $?"
flows --type policy-verdict --from-pod shop/api --to-port 6443 --last 1
kubectl -n shop delete networkpolicy api-to-apiserver
```

```text
172.18.0.2
networkpolicy.networking.k8s.io/api-to-apiserver created
exit 28
Dec 10 19:07:03.422: shop/api-b9fdcdc76-ddkxt:47142 (ID:22786) <> 172.18.0.2:6443 (kube-apiserver) policy-verdict:none EGRESS DENIED (TCP Flags: SYN)
networkpolicy.networking.k8s.io "api-to-apiserver" deleted from shop namespace
```

Denied. To Cilium the destination is not an address in a CIDR but the
identity `kube-apiserver`, which an `ipBlock` does not match. The same holds
for Pods: an `ipBlock` with the whole Pod CIDR lets no Pod through. Chapter
65 shows Cilium's own way to name the API server.

### Step 8: The policy as Cilium sees it

Each Pod is a Cilium endpoint with an identity. On api's node, its policy
map lists what the six policies that select it add up to:

```bash
kubectl -n shop get ciliumendpoints
node=$(kubectl -n shop get pod -l app=api -o jsonpath='{.items[0].spec.nodeName}')
agent=$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=$node -o name)
id=$(kubectl -n shop get ciliumendpoint -l app=api -o jsonpath='{.items[0].status.id}'); echo $id
kubectl -n kube-system exec $agent -c cilium-agent -- cilium-dbg bpf policy get $id
```

```text
NAME                        SECURITY IDENTITY   ENDPOINT STATE   IPV4           IPV6
api-b9fdcdc76-ddkxt         22786               ready            10.244.1.150   
db-7c9b5c8d86-pwvhb         10714               ready            10.244.1.34    
stranger-79b6cbd9c7-7fxmc   11792               ready            10.244.2.85    
web-8498968cf8-xgq7x        21963               ready            10.244.1.223   
3290
POLICY   DIRECTION   LABELS (source:key[=value])                                                       PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE
Allow    Ingress     reserved:host                                                                     ANY          NONE         disabled    40936   476       0        0
Allow    Ingress     k8s:app=monitor                                                                   8080/TCP     NONE         disabled    960     12        24       0
                     k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name=ops                                                                                 
                     k8s:io.cilium.k8s.policy.cluster=default                                                                                                           
                     k8s:io.cilium.k8s.policy.serviceaccount=default                                                                                                    
                     k8s:io.kubernetes.pod.namespace=ops                                                                                                                
Allow    Ingress     gen:io.cilium.k8s.named-ports=http.TCP.8080                                       8080/TCP     NONE         disabled    1439    18        24       0
                     k8s:app=web                                                                                                                                        
                     k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name=shop                                                                                
                     k8s:io.cilium.k8s.policy.cluster=default                                                                                                           
                     k8s:io.cilium.k8s.policy.serviceaccount=default                                                                                                    
                     k8s:io.kubernetes.pod.namespace=shop                                                                                                               
Allow    Egress      gen:io.cilium.k8s.named-ports-1=metrics.TCP.9153_readiness-probe.TCP.8181         53/TCP       NONE         disabled    -       -         24       0
                     gen:io.cilium.k8s.named-ports=dns.UDP.53_dns-tcp.TCP.53_liveness-probe.TCP.8080                                                                    
                     k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name=kube-system                                                                         
                     k8s:io.cilium.k8s.policy.cluster=default                                                                                                           
                     k8s:io.cilium.k8s.policy.serviceaccount=coredns                                                                                                    
                     k8s:io.kubernetes.pod.namespace=kube-system                                                                                                        
                     k8s:k8s-app=kube-dns                                                                                                                               
Allow    Egress      gen:io.cilium.k8s.named-ports-1=metrics.TCP.9153_readiness-probe.TCP.8181         53/UDP       NONE         disabled    1124    10        24       0
                     gen:io.cilium.k8s.named-ports=dns.UDP.53_dns-tcp.TCP.53_liveness-probe.TCP.8080                                                                    
                     k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name=kube-system                                                                         
                     k8s:io.cilium.k8s.policy.cluster=default                                                                                                           
                     k8s:io.cilium.k8s.policy.serviceaccount=coredns                                                                                                    
                     k8s:io.kubernetes.pod.namespace=kube-system                                                                                                        
                     k8s:k8s-app=kube-dns                                                                                                                               
Allow    Egress      gen:io.cilium.k8s.named-ports=http.TCP.5432                                       5432/TCP     NONE         disabled    478     6         24       0
                     k8s:app=db                                                                                                                                         
                     k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name=shop                                                                                
                     k8s:io.cilium.k8s.policy.cluster=default                                                                                                           
                     k8s:io.cilium.k8s.policy.serviceaccount=default                                                                                                    
                     k8s:io.kubernetes.pod.namespace=shop                                                                                                               
Allow    Egress      cidr:172.18.64.0/24                                                               8080/TCP     NONE         disabled    493     6         24       0
                     reserved:world                                                                                                                                     
```

Every policy has become entries of identity (shown by its labels), port, and
direction: in from the monitor in `ops` and from web, out to CoreDNS, to db,
and to the partners' CIDR. The named port `http` was resolved to 8080 on api.
`reserved:host`, the node itself, is always allowed in. Each identity also
carries `io.cilium.k8s.namespace.labels.*`, the namespace's labels, which is
how a `namespaceSelector` becomes an identity match.

The final state:

```bash
kubectl -n shop get networkpolicy
matrix
```

```text
NAME           POD-SELECTOR   AGE
allow-dns      <none>         2m1s
api-ingress    app=api        109s
api-monitor    app=api        105s
api-partners   app=api        14s
api-to-db      app=api        23s
db-ingress     app=db         23s
default-deny   <none>         2m49s
web-egress     app=web        115s
from            web   api   db    
shop/web        self  ok    -     
shop/api        -     self  ok    
shop/stranger   -     -     -     
ops/monitor     -     ok    -     
ops/intruder    -     -     -     
dev/monitor     -     -     -     
```

Clean up:

```bash
kubectl delete -f chapters/64-network-policy/manifests/shop.yaml
docker rm -f ch64-partner ch64-other
```

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `kubectl -n <ns> get networkpolicy` | the policies in a namespace, with their Pod selectors |
| `kubectl -n <ns> describe networkpolicy <name>` | a policy in words: selected Pods, allowed peers and ports, directions |
| `kubectl -n <ns> exec deploy/<name> -c <container> -- curl -s -o /dev/null -m 2 http://<ip>:<port>/` | one cell of the matrix, from that Pod's own identity |
| `hubble observe --server <relay IP>:80 --type policy-verdict --from-pod <ns>/<pod>` (in an agent) | each policy decision, with the direction that denied or allowed it |
| `kubectl -n <ns> get ciliumendpoints` | each Pod's security identity |
| `cilium-dbg bpf policy get <endpoint id>` (in the agent on the Pod's node) | what all the policies selecting that Pod compiled to |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=64
```

The lab runs on the `cilium` profile. In the namespace `ch64-shop`, the
Deployments `web` and `api` serve on port 8080 and `db` on port 5432, each
port named `http`; their Services listen on port 80. Each of these Pods has
a netshoot container named `shell` to test from; `stranger` is a netshoot
Pod with no role in the shop. In `ch64-ops`, `monitor`, `intruder`, and
`reports` are netshoot Pods, and `ch64-dev` has another `monitor`. Outside
the cluster, `ch64-partner` (`172.18.64.10`) and `ch64-other`
(`172.18.64.20`) answer on port 8080. `ch64-shop` has one NetworkPolicy so
far, `api-reports`.

Test from a Pod's own identity, for example:

```bash
kubectl -n ch64-shop exec deploy/web -c shell -- curl -s -m 2 http://api/hostname
kubectl -n ch64-ops exec deploy/monitor -c shell -- curl -s -m 2 http://db.ch64-shop/hostname
```

Type `make check CH=64` after each task. Solutions:
`chapters/64-network-policy/lab/solutions.md`.

### Task 1: Lock the shop

- A NetworkPolicy `default-deny` in `ch64-shop` selects every Pod, isolates it for ingress and egress, and allows nothing
- A NetworkPolicy `allow-dns` in `ch64-shop` selects every Pod and only allows egress to the CoreDNS Pods (label `k8s-app: kube-dns` in the namespace `kube-system`) on port 53, over UDP and TCP
- Every Pod in `ch64-shop` resolves `kubernetes.default.svc.cluster.local`
- `stranger` gets no answer from `web`

### Task 2: Three tiers

Write each flow at both ends.

- `web` gets an answer from `api`, and `api` gets an answer from `db`
- `web` gets no answer from `db`
- `stranger` gets no answer from `api` or `db`

### Task 3: The monitor scrapes the shop

The monitor in `ch64-ops` reads every shop Pod on that Pod's `http` port.

- `monitor` in `ch64-ops` gets an answer from `web`, `api`, and `db`
- `intruder` in `ch64-ops` gets no answer from any of them
- `monitor` in `ch64-dev` gets no answer from any of them

### Task 4: The partners outside

The api may call the partners' network, `172.18.64.0/24`, on TCP port 8080,
except `ch64-other`, which is not part of the agreement.

- `api` gets an answer from `http://172.18.64.10:8080/`
- `api` gets no answer from `http://172.18.64.20:8080/`

### Task 5: Reports cannot reach the api

`reports` in `ch64-ops` should be able to call the api, and the policy
`api-reports` was written for that, but `reports` gets no answer. Fix the
policy.

- `reports` in `ch64-ops` gets an answer from `api`
- `intruder` in `ch64-ops` still gets no answer from `api`
- The NetworkPolicy `api-reports` still exists, and the namespace `ch64-ops` keeps its labels

## Exam tips

> **Exam tip:** Read a policy back with `kubectl describe networkpolicy`.
> It prints the selected Pods, each allowed peer and port, and the
> directions, so an OR that should have been an AND shows at a glance.

> **Exam tip:** After a default deny, check DNS first:
> `dig +short <service>` from the Pod. A request that times out by name may
> be a DNS failure, not a missing rule for the flow.

> **Exam tip:** Name a namespace with its `kubernetes.io/metadata.name`
> label. It is on every namespace already; a label like `name: ops` exists
> only if someone added it.

> **Exam tip:** When a flow fails under policies, ask which end dropped it:
> `hubble observe --type policy-verdict` says `EGRESS DENIED` (the sender
> needs a rule) or `INGRESS DENIED` (the receiver does).

## Common mistakes

- **Writing one end of a flow.** Under a default deny, the sender needs an egress rule and the receiver an ingress rule.
- **Using the Service's port.** Policies see the Pod's port after the Service has translated the connection.
- **Leaving out `policyTypes` on an egress-only policy.** The API server adds `Ingress` too, and the selected Pods stop receiving anything.
- **Splitting a peer in two.** Two items under `from` are an OR; the namespace and Pod selectors belong in one item.
- **Expecting a bare `podSelector` to match other namespaces.** It only matches Pods in the policy's own namespace.
- **Allowing Pods, nodes, or the API server with `ipBlock` on Cilium.** Cilium matches those by identity, not address.
- **Testing from a different Pod.** A test Pod with other labels has another identity; it says nothing about the Pod you are securing.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` A NetworkPolicy selects the Pods labelled `app: api`, has `policyTypes: ["Ingress"]`, and one ingress rule from `app: web`. No other policy selects these Pods. What may the api Pods send?

- **A.** Anything: the policy does not isolate them for egress
- **B.** Only replies to the web Pods
- **C.** Nothing: a policy isolates its Pods in both directions
- **D.** Only traffic to the web Pods

**2.** `CKNE` A policy selects `app: web`, has one egress rule to `app: api`, and no `policyTypes` field. What does it do to traffic into the web Pods?

- **A.** Nothing: the policy has no ingress rules
- **B.** It allows only the api Pods to call web
- **C.** It isolates the web Pods for ingress, with nothing allowed in
- **D.** The API server rejects a policy without policyTypes

**3.** `CKNE` A policy in namespace `shop` selects the api Pods. Its ingress rule has two items under `from`: a namespaceSelector for `kubernetes.io/metadata.name: ops`, and a podSelector for `app: monitor`. Who may connect?

- **A.** Only Pods labelled `app: monitor` in `ops`
- **B.** Every Pod in `ops`, and the Pods labelled `app: monitor` in `shop`
- **C.** Every Pod in `ops`, and the Pods labelled `app: monitor` in any namespace
- **D.** Nobody: a rule cannot mix the two selectors

**4.** `CKNE` The Service `db` listens on port 80 and sends to `targetPort: 5432` on the db Pods. Which port must an ingress rule on the db Pods allow so that the api Pods can use the Service?

- **A.** 80
- **B.** Both 80 and 5432
- **C.** Any port, because Service traffic bypasses policies
- **D.** 5432

**5.** `CKNE` A default deny for both directions applies to every Pod in a namespace, and nothing else is allowed. Which still works?

- **A.** The kubelet's readiness probes from the Pod's own node
- **B.** DNS lookups from the Pods
- **C.** Requests from Pods in other namespaces
- **D.** Requests from the other nodes of the cluster

**6.** `CKNE` `hubble observe --type policy-verdict` shows `web ... <> api ... policy-verdict:none INGRESS DENIED` for a request from web to api. What is missing?

- **A.** An egress rule for api on the web Pods
- **B.** An ingress rule for web in a policy that selects the api Pods
- **C.** A DNS rule for the web Pods
- **D.** A Service for the api Pods

**7.** `CKNE` On Cilium, a policy gives the web Pods one egress rule: `ipBlock: {cidr: 10.244.0.0/16}`, the cluster's whole Pod CIDR. What can web reach?

- **A.** Every Pod in the cluster
- **B.** Every Pod in its own namespace
- **C.** No Pod: Cilium matches Pods by identity, and ipBlock only matches addresses outside the cluster
- **D.** Only Pods on its own node

**8.** `CKNE` The api Pods are isolated for egress with no egress rules. A policy lets web connect to api on port 8080. Does web get api's responses?

- **A.** No: api needs an egress rule to web
- **B.** Only if web is not isolated for ingress
- **C.** Only for UDP
- **D.** Yes: enforcement is stateful, so replies to an allowed connection pass

**9.** `CKNE` Which of these can a standard NetworkPolicy express?

- **A.** Allow egress to 192.0.2.0/24 except 192.0.2.7
- **B.** Deny one Pod while the rest of its namespace is allowed
- **C.** Allow only `GET /status` requests to the api
- **D.** Allow egress to `api.partner.example` by name

**10.** `CKNE` Why should you test a policy matrix from inside the Pods the policies select, for example with `kubectl exec`, instead of from a new test Pod?

- **A.** Because a new Pod cannot use curl under a default deny
- **B.** Because a test Pod has other labels, so policies treat it as a different source
- **C.** Because exec bypasses the policies
- **D.** Because Hubble only records traffic from exec sessions

**11.** `CKNE` Which ports entry allows TCP ports 5000 to 5500 to the selected Pods?

- **A.** `port: 5000-5500`
- **B.** `ports: [5000, 5500]`
- **C.** `port: 5000` with `endPort: 5500`
- **D.** `port: 5000` with `range: 500`

**12. (Task)** `CKNE` In namespace `pay`, deny all traffic into and out of every Pod, then let every Pod resolve names through CoreDNS, and only through CoreDNS. Show that a lookup works from the Deployment `checkout`.

**13. (Task)** `CKNE` The Prometheus Pods (label `app: prometheus`) in namespace `monitoring` must scrape every Pod in namespace `pay` on its container port named `metrics`. No other Pod may use that permission. `pay` has a default deny.

**14. (Task)** `CKNE` In namespace `pay`, the Pods labelled `app: payments` may call the bank's network, 192.0.2.0/24, on TCP port 443, except 192.0.2.7. Write the policy, and show which end drops a request to 192.0.2.7 on a Cilium cluster.

<details>
<summary>Answers</summary>

**1. A.** A Pod is isolated only for the directions a selecting policy names. This policy names Ingress, so the api Pods' egress is untouched. Replies to web would pass anyway, because enforcement is stateful.

**2. C.** When policyTypes is missing, the API server fills it in: Ingress always, plus Egress because the policy has egress rules. With Ingress listed and no ingress rules, the web Pods accept nothing new unless another policy allows it.

**3. B.** Separate items are alternatives (OR). The namespaceSelector item allows every Pod in ops, intruders included. A podSelector on its own only matches Pods in the policy's own namespace, shop. Putting both selectors in one item would mean monitor Pods in ops only.

**4. D.** The connection to the Service is translated to a Pod address and the Pod's port before the policy decides. The policy sees port 5432 on the db Pod; port 80 never reaches it.

**5. A.** Traffic from a Pod's own node is not blocked, so probes keep the Pods ready (Cilium always allows reserved:host in). DNS is egress to CoreDNS and needs its own rule; other namespaces and other nodes are peers like any other and are dropped.

**6. B.** The packet got out of web, so web's egress is fine. It was denied as it reached api: no policy selecting the api Pods allows web in. The direction in the verdict names the end that lacks its rule.

**7. C.** Cilium gives Pods label-based identities and gives CIDR identities only to addresses outside the cluster, so an ipBlock never matches a Pod, even one inside the range. Pods are allowed with podSelector and namespaceSelector. Other CNIs may treat ipBlock differently; the Kubernetes documentation says it is meant for addresses outside the cluster.

**8. D.** Connection tracking remembers the allowed connection, and its replies pass in both directions without a policy lookup. Rules are written for the end that opens a connection.

**9. A.** An ipBlock can carve exceptions out of its CIDR. The API has no deny rules or priorities, nothing at layer 7, and no DNS names; Chapter 65 shows the CNI policies that add those.

**10. B.** Policies select by labels and namespaces, and Cilium enforces them on identities made of those labels. A test Pod with other labels is another row of the matrix. An ephemeral debug container inside the Pod shares its identity.

**11. C.** endPort turns a numeric port into an inclusive range. It works with numbers only, not named ports, and the protocol defaults to TCP.

**12.**

```bash
kubectl -n pay apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
EOF
kubectl -n pay exec deploy/checkout -- nslookup kubernetes.default
```

The namespace and Pod selectors share one item, so only the CoreDNS Pods are allowed, not all of `kube-system`. TCP 53 covers large answers.

**13.**

```bash
kubectl -n pay apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-prometheus
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
          podSelector:
            matchLabels:
              app: prometheus
      ports:
        - port: metrics
EOF
kubectl -n pay describe networkpolicy allow-prometheus
```

One peer with both selectors means Prometheus Pods in `monitoring` only. The named port resolves on each `pay` Pod, whatever number it has there. If `monitoring` also has a default deny, the Prometheus Pods need a matching egress rule there.

**14.**

```bash
kubectl -n pay apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: payments-bank
spec:
  podSelector:
    matchLabels:
      app: payments
  policyTypes: ["Egress"]
  egress:
    - to:
        - ipBlock:
            cidr: 192.0.2.0/24
            except: ["192.0.2.7/32"]
      ports:
        - protocol: TCP
          port: 443
EOF
kubectl -n pay exec deploy/payments -- curl -sk -m 2 https://192.0.2.7/; echo "exit $?"
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server "$relay:80" \
  --type policy-verdict --from-pod pay/payments --to-ip 192.0.2.7 --last 1
```

curl times out (exit 28), and Hubble shows `policy-verdict:none EGRESS DENIED`: the payments Pod's own egress check dropped it. The policy isolates the payments Pods for egress, so if they need DNS, they need a DNS rule too.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Kubernetes documentation: [Network Policies](https://kubernetes.io/docs/concepts/services-networking/network-policies/)
- Kubernetes API reference: [NetworkPolicy](https://kubernetes.io/docs/reference/kubernetes-api/policy-resources/network-policy-v1/)
- Cilium documentation: [Network Policy](https://docs.cilium.io/en/stable/security/policy/)
- Cilium documentation: [Policy Troubleshooting](https://docs.cilium.io/en/stable/security/policy-troubleshooting/)
