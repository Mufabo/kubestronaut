# Chapter 65: Policies beyond the standard

> **Exams:** CKNE · D4 Network Security and Policy (Securing Traffic with Network Policies)
> **Difficulty:** Advanced
> **Time:** ~55 min reading, ~45 min lab
> **Lab tier:** 1 (kind, profile `cilium`; the Calico steps of the walkthrough use profile `calico`)
> **Prerequisites:** Chapter 64 (NetworkPolicy), Chapter 56 (CoreDNS), Chapter 58 (Hubble)

## Learning objectives

After this chapter you can:

- Write a CiliumNetworkPolicy, and say which Pods its selectors match
- Allow only some HTTP requests with layer 7 rules, and read the `403`s and Hubble's HTTP records
- Allow egress by DNS name, and explain why the DNS rule is what makes it work
- Use Cilium's entities for the API server, the nodes, and the world outside
- Enforce a deny that no allow can override, cluster-wide, without isolating Pods for everything else
- Read Calico's tiers and write GlobalNetworkPolicies with `Deny` and `Pass`
- Use ClusterNetworkPolicy's `Admin` and `Baseline` tiers, the CNI-neutral way to set rules for the whole cluster

## Concepts

### Where the standard stops

Chapter 64 ended with what a NetworkPolicy cannot say: no deny rules, no
cluster-wide policy, nothing about HTTP, no DNS names. Every CNI plugin that
enforces policy fills some of those gaps with its own resources, and
Kubernetes SIG Network is filling the first two with a standard one. This
chapter covers three of them:

- Cilium's **CiliumNetworkPolicy** and **CiliumClusterwideNetworkPolicy**, which add HTTP rules, DNS names, entities, and deny rules.
- Calico's **GlobalNetworkPolicy**, with ordered tiers and the actions `Allow`, `Deny`, and `Pass`.
- The Kubernetes **ClusterNetworkPolicy**, a cluster-scoped policy with `Admin` and `Baseline` tiers around the namespaces' own NetworkPolicies.

They do not replace NetworkPolicy. Each CNI enforces its own resources and
the standard ones together, so a cluster usually has both: NetworkPolicies
written by application teams, and the richer resources where they are needed.

### CiliumNetworkPolicy

```yaml
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: api-l7
  namespace: shop
spec:
  endpointSelector:          # the Pods (endpoints) in this namespace the policy is about
    matchLabels:
      app: api
  ingress:                   # allow rules; egress works the same way with to* fields
    - fromEndpoints:         # peers by labels
        - matchLabels:
            app: web
      toPorts:               # ports on the selected Pods, with optional layer 7 rules
        - ports:
            - port: "8080"
              protocol: TCP
          rules:
            http:
              - method: GET
                path: /hostname
```

A CiliumNetworkPolicy (short name `cnp`) selects Pods with
`endpointSelector`, and its rules name peers in one of several ways:

| Field | Peers |
| --- | --- |
| `fromEndpoints` / `toEndpoints` | Pods by labels. Without a namespace label, only Pods in the policy's own namespace; `k8s:io.kubernetes.pod.namespace: ops` names another one |
| `fromEntities` / `toEntities` | groups Cilium knows, such as `kube-apiserver`, `host`, `remote-node`, `cluster`, and `world` |
| `fromCIDR` / `toCIDR`, `toCIDRSet` | addresses outside the cluster (`toCIDRSet` takes `except` ranges) |
| `toFQDNs` | addresses that DNS names resolved to (egress only) |

The labels inside a selector can carry a source prefix: `k8s:` means a label
that came from Kubernetes, so `k8s:io.kubernetes.pod.namespace` is the
namespace label Cilium adds to every Pod's identity (Chapter 64, Step 8).

Every identity also carries `k8s:io.cilium.k8s.policy.cluster`, the name of
the Pod's cluster (`default` when the cluster has no name). It matters once
clusters are connected with ClusterMesh (Chapter 62): there, a selector that
names no cluster matches only Pods of the policy's own cluster (the agents'
setting `policy-default-local-cluster`). A policy admits Pods of another
cluster by naming it, for example `app: reporter` together with
`io.cilium.k8s.policy.cluster: kbook2` in one `fromEndpoints` selector.

Policies add up as in Chapter 64: a Pod is isolated in a direction once any
policy (standard or Cilium) with rules for that direction selects it, and
the allows of all of them form a union. `kubectl get cnp` shows a `VALID`
column: `True` means the policy parsed. The agents need a moment more to
enforce it.

A CiliumClusterwideNetworkPolicy (`ccnp`) has the same spec but no
namespace: its `endpointSelector` and its peers match Pods in every namespace,
so name the namespaces you mean.

### Layer 7 rules: Envoy in the path

A port with `rules` is handled differently. Cilium sends connections to that
port through Envoy (Chapter 57), which runs on every node as the
DaemonSet `cilium-envoy`. Envoy parses each HTTP request and forwards it
only if it matches one of the rules; otherwise it answers `403 Access
denied` itself, so the client gets an answer instead of a timeout. A rule can
match `method`, `path`, `host`, and `headers`. Method and path are regular
expressions that must match the whole value, and the path includes the query
string: `path: /echo` does not match `/echo?msg=hi`, and
`path: '/echo(\?.*)?'` matches both.

Only the peers named in that rule go through those HTTP rules. Another rule
for the same port without `rules` (from another peer) still allows everything
on it, as Step 2 shows.

### DNS-aware egress: the DNS proxy

Addresses outside the cluster change, and many services hide behind names. A
`toFQDNs` rule allows the addresses that names resolve to, and Cilium learns
those addresses by watching the Pod's own lookups:

- A `rules: dns` section on the egress rule to CoreDNS sends the Pod's DNS queries through Cilium's **DNS proxy**, which runs inside the agent.
- The proxy forwards queries whose name matches a `matchPattern` (`*` matches any) or `matchName`, and answers others with `REFUSED`.
- From every answer it forwards, it records which addresses the name resolved to, in the agent's **FQDN cache** (`cilium-dbg fqdn cache list`).
- Each `toFQDNs` selector then matches the addresses recorded for its names, as CIDR identities, for as long as the answer's TTL (and open connections) keep them.

Without the `dns` section, queries still reach CoreDNS (the port is allowed),
but nothing records the answers, so a `toFQDNs` rule matches nothing: the
name resolves and the connection times out. The cache belongs to the node's
agent, not to one Pod, so such a policy can work by accident when another
Pod on the same node has just looked up the same name through the proxy.

### Packet walk: api looks up the partner, then connects

`api` has the policy from Step 3 of the walkthrough: DNS to CoreDNS through
the proxy, and TCP 8080 to `api.partner.example`.

```mermaid
sequenceDiagram
    participant A as api Pod
    participant C as Cilium (eBPF) on the node
    participant P as DNS proxy (in the agent)
    participant D as CoreDNS
    participant X as api.partner.example (172.18.65.10)
    A->>C: DNS query, A api.partner.example, to 10.96.0.10:53
    Note over C: api's egress rule to CoreDNS has a dns rule:<br>redirect to the DNS proxy
    C->>P: the query
    Note over P: name matches "*": forward
    P->>D: the query
    D->>P: answer 172.18.65.10, TTL 30
    Note over P: FQDN cache: api.partner.example → 172.18.65.10<br>matchName selector now includes its CIDR identity<br>api's policy map: allow that identity, TCP 8080
    P->>A: the answer
    A->>C: SYN to 172.18.65.10:8080
    Note over C: policy map lookup: allowed<br>then masquerade to the node's address
    C->>X: SYN, from the node
```

*Text description:* api sends a DNS query to the CoreDNS Service. Because
api's egress rule for port 53 has a `dns` section, Cilium redirects the query
to the DNS proxy in the agent instead of letting it go straight to CoreDNS.
The proxy checks the name against the rule's patterns, forwards it to
CoreDNS, and gets the answer. Before handing the answer back to api, it
records that `api.partner.example` resolved to `172.18.65.10`, which adds
that address to the `toFQDNs` selector and to api's policy map. When api
then opens a connection to that address on port 8080, the policy map allows
it, and the packet leaves the cluster masqueraded to the node's address. A
query that bypasses the proxy teaches Cilium nothing, and the same SYN would
be dropped.

### Entities

An **entity** is a group of peers that Cilium recognizes without labels or
addresses:

| Entity | Means |
| --- | --- |
| `host` | the Pod's own node (including Pods with `hostNetwork: true` on it) |
| `remote-node` | every other node of the cluster |
| `kube-apiserver` | the Kubernetes API server, wherever it runs |
| `cluster` | every Pod and node of the cluster |
| `world` | everything outside the cluster (all addresses that are not cluster members) |
| `all` | `cluster` and `world` together |

`toEntities: [kube-apiserver]` is how a Pod that talks to the API server gets
through a default deny on Cilium; Chapter 64 showed that an `ipBlock` with
the API server's address does not match it.

### Deny rules, and what isolates a Pod

`ingressDeny` and `egressDeny` list traffic to drop, with the same peers and
ports as allow rules. A deny wins over every allow from every policy,
standard or Cilium, so one cluster-wide deny can enforce a rule that no
namespace can override. Hubble records such drops as
`Policy denied by denylist`.

A policy isolates the Pods it selects in each direction it has rules for,
deny rules included. A deny-only policy would therefore cut its Pods off
from everything else in that direction. `enableDefaultDeny: {egress: false}`
(or `ingress: false`) keeps a policy from isolating its Pods: it then only
adds its rules on top of whatever else applies, which is what a guard rail
like "no Pod may reach the metadata service" needs.

### Calico: tiers, order, and Pass

Calico has its own policy resources in the API group `projectcalico.org/v3`:
a namespaced `NetworkPolicy` and the cluster-scoped `GlobalNetworkPolicy`.
With the manifest install this book uses, there is no API server for that
group, so they are written with `calicoctl` (pinned to the Calico version in
`versions.env`), which stores them in Calico's own custom resources.

Calico evaluates policies in **tiers**, which are ordered by their `order`
(lowest first). Inside a tier, the policies that select the Pod are ordered
by their own `order`, and their rules by position:

- `Allow` and `Deny` end the evaluation.
- `Pass` skips the rest of this tier and goes on to the next tier.
- `Log` records the packet and goes on.
- If policies in a tier select the Pod but none of their rules matches, the tier's `defaultAction` applies, which is `Deny` unless the tier says `Pass`.

Calico creates three tiers itself: `kube-admin` (order 1000), `default`
(1,000,000), and `kube-baseline` (10,000,000). Kubernetes NetworkPolicies and
Calico policies without a `tier` are evaluated in `default`; the other two
hold ClusterNetworkPolicies (next section). A tier with a lower order, such
as 100, is evaluated before all of them, so its policies can deny traffic
before anything else is consulted, and pass the rest down with a final
`Pass` rule.

Selectors use Calico's expression syntax: `app == 'api'`, `has(app)`,
`all()`, and `kubernetes.io/metadata.name in {'shop', 'ops'}` in a
`namespaceSelector`. A **GlobalNetworkSet** gives a list of addresses labels,
so rules can select it by label like a group of Pods.

### ClusterNetworkPolicy: the standard for the cluster administrator

SIG Network's Network Policy API project defines ClusterNetworkPolicy
(`policy.networking.k8s.io/v1alpha2`, cluster-scoped), which replaced its
earlier AdminNetworkPolicy and BaselineAdminNetworkPolicy. It is an alpha
API that some CNIs implement: the Calico manifest in this book installs its
CRD and enforces it; Cilium 1.20 has a Helm setting for it that is off by
default. On a Cilium cluster, the short name `cnp` means
CiliumNetworkPolicy; on Calico, it means ClusterNetworkPolicy.

Three tiers decide a connection, in this order:

1. The **`Admin` tier**: ClusterNetworkPolicies with `tier: Admin`. An `Accept` or `Deny` here is final; `Pass` hands the connection to the next tier.
2. The namespaces' NetworkPolicies, as in Chapter 64.
3. The **`Baseline` tier**: ClusterNetworkPolicies with `tier: Baseline`, applied only to connections that no NetworkPolicy decided, so a namespace can override them.

If none decides, the connection is allowed. Within a tier, a lower
`priority` (0 to 1000) wins. A policy names its `subject` (namespaces, or
Pods in namespaces) and lists `ingress` and `egress` rules, each with an
`action`, peers (`namespaces`, `pods`, and for egress `networks`), and
optional `protocols`.

| | NetworkPolicy | CiliumNetworkPolicy | Calico GlobalNetworkPolicy | ClusterNetworkPolicy |
| --- | --- | --- | --- | --- |
| Scope | namespace | namespace (`ccnp`: cluster) | cluster | cluster |
| Deny | no | yes, wins over allows | yes, ordered | yes, ordered |
| Order or priority | none | none (deny wins) | tiers and `order` | `Admin`, NetworkPolicy, `Baseline`; `priority` |
| Layer 7, DNS names | no | HTTP, DNS (also Kafka) | HTTP with application layer policy turned on; DNS names in the commercial editions | no |
| Who writes it | application team | either | platform team | platform team |

> **Why this matters for Kubernetes:** NetworkPolicy lets each team protect
> its own namespace, but a platform team also needs rules that no namespace
> can loosen (no Pod reaches the cloud metadata service) and defaults that
> teams may refine. CNI policies, and now ClusterNetworkPolicy, give it
> those, and Cilium's layer 7 and DNS rules let a policy follow an API's
> paths and a partner's names instead of addresses.

## Guided walkthrough

The walkthrough needs the `cilium` cluster (`make cluster PROFILE=cilium`)
until Step 6, then the `calico` cluster for Steps 7 to 9.
[`manifests/shop.yaml`](manifests/shop.yaml) creates `shop`, where `web`
(netshoot) calls `api` (HTTP on port 8080, Service on port 80, with a
netshoot container named `shell`), and `ops`, with a netshoot Pod `monitor`.

### Step 1: The shop, and servers with names

Four test servers outside the cluster, on the kind network. Docker's DNS on
that network answers for the names given with `--network-alias`, and CoreDNS
forwards to it through the node, so Pods can resolve them:

```bash
for s in partner:10:api other:20:other files:30:files; do
  IFS=: read -r c n name <<<"$s"
  docker run -d --name ch65-$c --network kind --ip 172.18.65.$n --network-alias $name.partner.example registry.k8s.io/e2e-test-images/agnhost:2.66.1 netexec --http-port=8080 >/dev/null
done
docker run -d --name ch65-metadata --network kind --ip 172.18.65.254 registry.k8s.io/e2e-test-images/agnhost:2.66.1 netexec --http-port=8080 >/dev/null
kubectl apply -f chapters/65-cni-policies/manifests/shop.yaml
for ns in shop ops; do kubectl -n $ns wait --for=condition=Available deployment --all --timeout=300s >/dev/null; done
kubectl get pods -A -l 'app in (web,api,monitor)' -o wide
kubectl -n shop exec deploy/web -- dig +short api.partner.example
kubectl -n shop exec deploy/web -- curl -s -m 2 http://api.partner.example:8080/hostname; echo
```

```text
namespace/shop created
namespace/ops created
deployment.apps/web created
deployment.apps/api created
service/api created
deployment.apps/monitor created
NAMESPACE   NAME                       READY   STATUS    RESTARTS   AGE   IP             NODE           NOMINATED NODE   READINESS GATES
ops         monitor-7d49b4ccfb-wndhz   1/1     Running   0          4s    10.244.1.94    kbook-worker   <none>           <none>
shop        api-79869758c4-pv2sh       2/2     Running   0          4s    10.244.1.207   kbook-worker   <none>           <none>
shop        web-fb794b78d-w5rdc        1/1     Running   0          4s    10.244.1.84    kbook-worker   <none>           <none>
172.18.65.10
c30b169467d2
```

The partner answered `/hostname` with its container's name. The metadata
server at `172.18.65.254` stands in for the service clouds run at
`169.254.169.254`, which hands out a node's credentials to anyone who asks.

### Step 2: HTTP rules

[`manifests/api-l7.yaml`](manifests/api-l7.yaml) is the policy from the
Concepts section with a second rule: web may send `GET /hostname` and
`GET /echo` to api, and nothing else.

```bash
kubectl apply -f chapters/65-cni-policies/manifests/api-l7.yaml
kubectl -n shop get ciliumnetworkpolicies
for path in /hostname /echo "/echo?msg=hi" /clientip "/shell?cmd=id"; do echo "GET $path: $(kubectl -n shop exec deploy/web -- curl -s -o /dev/null -m 2 -w "%{http_code}" "http://api$path")"; done
echo "POST /echo: $(kubectl -n shop exec deploy/web -- curl -s -o /dev/null -m 2 -w "%{http_code}" -X POST http://api/echo)"
kubectl -n shop exec deploy/web -- curl -s -m 2 http://api/clientip; echo
```

```text
ciliumnetworkpolicy.cilium.io/api-l7 created
NAME     AGE   VALID
api-l7   5s    True
GET /hostname: 200
GET /echo: 200
GET /echo?msg=hi: 403
GET /clientip: 403
GET /shell?cmd=id: 403
POST /echo: 403
Access denied
```

The `403`s and the body `Access denied` come from Envoy, not from api: the
requests never reached it. That includes `/shell`, which on this test server
would run a command. `/echo?msg=hi` was refused too, because the path rule
must match the whole path, query string included. Hubble records each
request as Envoy saw it. The function `flows` is the one from Chapter 64:

```bash
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
flows() { kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server "$relay:80" -o compact "$@"; }
flows --type l7 --to-pod shop/api --last 6
```

```text
Dec 10 19:55:41.621: shop/web-fb794b78d-w5rdc:51630 (ID:55097) -> shop/api-79869758c4-pv2sh:8080 (ID:22786) http-request FORWARDED (HTTP/1.1 GET http://api/echo)
Dec 10 19:55:41.859: shop/web-fb794b78d-w5rdc:51642 (ID:55097) -> shop/api-79869758c4-pv2sh:8080 (ID:22786) http-request DROPPED (HTTP/1.1 GET http://api/echo?msg=hi)
Dec 10 19:55:42.105: shop/web-fb794b78d-w5rdc:51658 (ID:55097) -> shop/api-79869758c4-pv2sh:8080 (ID:22786) http-request DROPPED (HTTP/1.1 GET http://api/clientip)
Dec 10 19:55:42.397: shop/web-fb794b78d-w5rdc:51668 (ID:55097) -> shop/api-79869758c4-pv2sh:8080 (ID:22786) http-request DROPPED (HTTP/1.1 GET http://api/shell?cmd=id)
Dec 10 19:55:42.651: shop/web-fb794b78d-w5rdc:39218 (ID:55097) -> shop/api-79869758c4-pv2sh:8080 (ID:22786) http-request DROPPED (HTTP/1.1 POST http://api/echo)
Dec 10 19:55:42.905: shop/web-fb794b78d-w5rdc:39234 (ID:55097) -> shop/api-79869758c4-pv2sh:8080 (ID:22786) http-request DROPPED (HTTP/1.1 GET http://api/clientip)
```

Allow an optional query string after `/echo`:

```bash
kubectl -n shop patch ciliumnetworkpolicy api-l7 --type=json -p '[{"op": "replace", "path": "/spec/ingress/0/toPorts/0/rules/http/1/path", "value": "/echo(\\?.*)?"}]'
kubectl -n shop get ciliumnetworkpolicy api-l7 -o jsonpath="{.spec.ingress[0].toPorts[0].rules.http[1].path}"; echo
echo "GET /echo?msg=hi: $(kubectl -n shop exec deploy/web -- curl -s -o /dev/null -m 2 -w "%{http_code}" "http://api/echo?msg=hi")"
```

```text
ciliumnetworkpolicy.cilium.io/api-l7 patched
/echo(\?.*)?
GET /echo?msg=hi: 200
```

The policy also isolated api for ingress, so the monitor in `ops` lost it.
[`manifests/api-monitor.yaml`](manifests/api-monitor.yaml) lets it in on
port 8080, or tries to:

```bash
kubectl -n ops exec deploy/monitor -- curl -s -m 2 http://api.shop/hostname; echo "exit $?"
kubectl apply -f chapters/65-cni-policies/manifests/api-monitor.yaml
kubectl -n ops exec deploy/monitor -- curl -s -m 2 http://api.shop/hostname; echo "exit $?"
flows --type policy-verdict --from-pod ops/monitor --last 1
```

```text
command terminated with exit code 28
exit 28
ciliumnetworkpolicy.cilium.io/api-monitor created
command terminated with exit code 28
exit 28
Dec 10 19:55:55.710: ops/monitor-7d49b4ccfb-wndhz:59194 (ID:1988) <> shop/api-79869758c4-pv2sh:8080 (ID:22786) policy-verdict:none INGRESS DENIED (TCP Flags: SYN)
```

Its `fromEndpoints` names only `app: monitor`, so it means monitors in
`shop`. Name the namespace:

```bash
kubectl -n shop patch ciliumnetworkpolicy api-monitor --type=json -p '[{"op": "add", "path": "/spec/ingress/0/fromEndpoints/0/matchLabels/k8s:io.kubernetes.pod.namespace", "value": "ops"}]'
kubectl -n ops exec deploy/monitor -- curl -s -m 2 http://api.shop/clientip; echo
```

```text
ciliumnetworkpolicy.cilium.io/api-monitor patched
10.244.1.94:59206
```

The monitor got `/clientip`, which web may not: its rule has no HTTP section,
so its connections are not filtered by path.

### Step 3: Egress by name

[`manifests/api-egress.yaml`](manifests/api-egress.yaml) sends api's DNS
queries through the proxy and allows TCP 8080 to `api.partner.example`:

```yaml
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: kube-dns
      toPorts:
        - ports:
            - port: "53"
              protocol: ANY
          rules:
            dns:
              - matchPattern: "*"
    - toFQDNs:
        - matchName: api.partner.example
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
```

```bash
kubectl apply -f chapters/65-cni-policies/manifests/api-egress.yaml
kubectl -n shop exec deploy/api -c shell -- dig +short other.partner.example
kubectl -n shop exec deploy/api -c shell -- curl -s -m 2 http://api.partner.example:8080/hostname; echo
kubectl -n shop exec deploy/api -c shell -- curl -s -m 2 http://other.partner.example:8080/hostname; echo "exit $?"
kubectl -n shop exec deploy/api -c shell -- curl -s -m 2 http://172.18.65.10:8080/hostname; echo
flows --type policy-verdict --from-pod shop/api --last 2
```

```text
ciliumnetworkpolicy.cilium.io/api-egress created
172.18.65.20
c30b169467d2
command terminated with exit code 28
exit 28
c30b169467d2
Dec 10 19:56:07.550: shop/api-79869758c4-pv2sh:46884 (ID:22786) <> 172.18.65.20:8080 (world) policy-verdict:none EGRESS DENIED (TCP Flags: SYN)
Dec 10 19:56:08.692: shop/api-79869758c4-pv2sh:44240 (ID:22786) -> 172.18.65.10:8080 (ID:16777245) policy-verdict:L3-L4 EGRESS ALLOWED (TCP Flags: SYN)
```

Any name resolves, but only the partner's address is allowed, even when
called by address: what the rule allows is the address the name resolved to.
The other server is plain `world`; the partner's address got a CIDR identity
of its own. Hubble shows the lookups as the proxy saw them, and the agent on
api's node shows what it learned:

```bash
kubectl -n shop exec deploy/api -c shell -- dig +short api.partner.example
flows --type l7 --from-pod shop/api --last 2
node=$(kubectl -n shop get pod -l app=api -o jsonpath='{.items[0].spec.nodeName}')
agent=$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=$node -o name)
kubectl -n kube-system exec $agent -c cilium-agent -- cilium-dbg fqdn cache list
```

```text
172.18.65.10
Dec 10 19:56:06.503: shop/api-79869758c4-pv2sh:40400 (ID:22786) -> kube-system/coredns-559f6c778d-ss29s:53 (ID:8426) dns-request proxy FORWARDED (DNS Query other.partner.example. AAAA)
Dec 10 19:56:09.269: shop/api-79869758c4-pv2sh:60785 (ID:22786) -> kube-system/coredns-559f6c778d-j2ttm:53 (ID:8426) dns-request proxy FORWARDED (DNS Query api.partner.example. A)
Endpoint   Source   FQDN                     TTL   ExpirationTime             IPs                     
409        lookup   other.partner.example.   30    2026-12-10T19:56:36.504Z   172.18.65.20            
409        lookup   other.partner.example.   30    2026-12-10T19:56:36.505Z   fc00:f853:ccd:e793::6   
409        lookup   api.partner.example.     30    2026-12-10T19:56:39.271Z   172.18.65.10            
409        lookup   api.partner.example.     1     2026-12-10T19:56:07.201Z   fc00:f853:ccd:e793::5   
```

The cache holds both names api looked up, with their IPv4 and IPv6
addresses (the kind network has both); only `api.partner.example` is in the
policy. A narrower pattern limits what api may look up at all:

```bash
kubectl -n shop patch ciliumnetworkpolicy api-egress --type=json -p '[{"op": "replace", "path": "/spec/egress/0/toPorts/0/rules/dns/0/matchPattern", "value": "*.partner.example"}]'
kubectl -n shop exec deploy/api -c shell -- dig +time=2 +tries=1 kubernetes.default.svc.cluster.local | grep -E "status|ANSWER SECTION"
flows --type l7 --from-pod shop/api --last 1
kubectl -n shop patch ciliumnetworkpolicy api-egress --type=json -p '[{"op": "replace", "path": "/spec/egress/0/toPorts/0/rules/dns/0/matchPattern", "value": "*"}]'
```

```text
ciliumnetworkpolicy.cilium.io/api-egress patched
;; ->>HEADER<<- opcode: QUERY, status: REFUSED, id: 58912
Dec 10 19:56:14.611: shop/api-79869758c4-pv2sh:40634 (ID:22786) -> kube-system/coredns-559f6c778d-ss29s:53 (ID:8426) dns-request proxy DROPPED (DNS Query kubernetes.default.svc.cluster.local. A)
ciliumnetworkpolicy.cilium.io/api-egress patched
```

The proxy refused the cluster name itself, with `REFUSED` rather than a
timeout. The last command put `*` back, because api also needs cluster names.

### Step 4: A toFQDNs rule without the DNS rule

[`manifests/monitor-files.yaml`](manifests/monitor-files.yaml) lets the
monitor download from `files.partner.example`, but its rule for port 53 has
no `dns` section:

```bash
kubectl apply -f chapters/65-cni-policies/manifests/monitor-files.yaml
kubectl -n ops exec deploy/monitor -- dig +short files.partner.example
kubectl -n ops exec deploy/monitor -- curl -s -m 2 http://files.partner.example:8080/hostname; echo "exit $?"
flows --type policy-verdict --from-pod ops/monitor --last 1
flows --type l7 --from-pod ops/monitor --since 1m
```

```text
ciliumnetworkpolicy.cilium.io/monitor-files created
172.18.65.30
command terminated with exit code 28
exit 28
Dec 10 19:56:27.838: ops/monitor-7d49b4ccfb-wndhz:54566 (ID:1988) <> 172.18.65.30:8080 (world) policy-verdict:none EGRESS DENIED (TCP Flags: SYN)
```

The name resolves, the connection is denied as plain `world`, and Hubble has
no DNS records from the monitor at all: its lookups went straight to CoreDNS,
so Cilium never learned the address. Add the `dns` section:

```bash
kubectl -n ops patch ciliumnetworkpolicy monitor-files --type=json -p '[{"op": "add", "path": "/spec/egress/0/toPorts/0/rules", "value": {"dns": [{"matchPattern": "*"}]}}]'
kubectl -n ops exec deploy/monitor -- curl -s -m 2 http://files.partner.example:8080/hostname; echo
flows --type l7 --from-pod ops/monitor --last 2
```

```text
ciliumnetworkpolicy.cilium.io/monitor-files patched
1d918d9fccf3
Dec 10 19:56:35.820: ops/monitor-7d49b4ccfb-wndhz:38783 (ID:1988) -> kube-system/coredns-559f6c778d-j2ttm:53 (ID:8426) dns-request proxy FORWARDED (DNS Query files.partner.example. AAAA)
Dec 10 19:56:35.821: ops/monitor-7d49b4ccfb-wndhz:38783 (ID:1988) -> kube-system/coredns-559f6c778d-j2ttm:53 (ID:8426) dns-request proxy FORWARDED (DNS Query files.partner.example. A)
```

Before those two, Hubble also recorded the same name with each search domain
from the Pod's `/etc/resolv.conf` appended (`files.partner.example.ops.svc.cluster.local.`
and so on): a name with fewer dots than `ndots` (5 in Kubernetes) is tried
with every search domain first (Chapter 56), and each try passes the proxy.

### Step 5: The API server, by entity

api's egress is now limited to DNS and the partner, so it lost the API
server. [`manifests/api-apiserver.yaml`](manifests/api-apiserver.yaml) adds
it back with `toEntities: [kube-apiserver]` on port 6443, the port behind the
`kubernetes` Service:

```bash
kubectl -n shop exec deploy/api -c shell -- curl -sk -m 2 https://kubernetes.default.svc/version; echo "exit $?"
kubectl apply -f chapters/65-cni-policies/manifests/api-apiserver.yaml
kubectl -n shop exec deploy/api -c shell -- curl -sk -m 2 https://kubernetes.default.svc/version
flows --type policy-verdict --from-pod shop/api --to-port 6443 --last 1
```

```text
command terminated with exit code 28
exit 28
ciliumnetworkpolicy.cilium.io/api-apiserver created
{
  "major": "1",
  "minor": "37",
  "emulationMajor": "1",
  "emulationMinor": "37",
  "minCompatibilityMajor": "1",
  "minCompatibilityMinor": "36",
  "gitVersion": "v1.37.0",
  "gitCommit": "f54c212e3a2f75d674b717a9b29052b20b60aefc",
  "gitTreeState": "clean",
  "buildDate": "2026-08-26T10:44:25Z",
  "goVersion": "go1.26.6",
  "compiler": "gc",
  "platform": "linux/amd64"
}
Dec 10 19:56:44.897: shop/api-79869758c4-pv2sh:57484 (ID:22786) -> 172.18.0.2:6443 (kube-apiserver) policy-verdict:L3-L4 EGRESS ALLOWED (TCP Flags: SYN)
```

The same destination that Chapter 64's `ipBlock` could not allow.

### Step 6: A deny for the whole cluster

[`manifests/monitor-egress.yaml`](manifests/monitor-egress.yaml) replaces
the monitor's file-server policy with one that allows all egress
(`toEntities: [world, cluster]`), so the monitor reaches the metadata server.
[`manifests/block-metadata.yaml`](manifests/block-metadata.yaml) is a
CiliumClusterwideNetworkPolicy that denies it to every Pod in `shop` and
`ops`:

```yaml
apiVersion: cilium.io/v2
kind: CiliumClusterwideNetworkPolicy
metadata:
  name: block-metadata
spec:
  endpointSelector:
    matchExpressions:
      - key: k8s:io.kubernetes.pod.namespace
        operator: In
        values: [shop, ops]
  enableDefaultDeny:
    egress: false
  egressDeny:
    - toCIDR:
        - 172.18.65.254/32
```

```bash
kubectl -n ops delete ciliumnetworkpolicy monitor-files
kubectl apply -f chapters/65-cni-policies/manifests/monitor-egress.yaml
kubectl -n ops exec deploy/monitor -- curl -s -m 2 http://172.18.65.254:8080/hostname; echo
kubectl apply -f chapters/65-cni-policies/manifests/block-metadata.yaml
kubectl get ciliumclusterwidenetworkpolicies
kubectl -n ops exec deploy/monitor -- curl -s -m 2 http://172.18.65.254:8080/hostname; echo "exit $?"
flows --from-pod ops/monitor --to-ip 172.18.65.254 --last 2
kubectl -n shop exec deploy/web -- curl -s -m 2 http://172.18.65.254:8080/hostname; echo "exit $?"
kubectl -n shop exec deploy/web -- curl -s -m 2 http://172.18.65.10:8080/hostname; echo
```

```text
ciliumnetworkpolicy.cilium.io "monitor-files" deleted from ops namespace
ciliumnetworkpolicy.cilium.io/monitor-egress created
743bd21696f7
ciliumclusterwidenetworkpolicy.cilium.io/block-metadata created
NAME             VALID
block-metadata   True
command terminated with exit code 28
exit 28
Dec 10 19:56:56.639: ops/monitor-7d49b4ccfb-wndhz:35424 (ID:1988) <> 172.18.65.254:8080 (ID:16777249) policy-verdict:L3-Only EGRESS DENIED (TCP Flags: SYN)
Dec 10 19:56:56.639: ops/monitor-7d49b4ccfb-wndhz:35424 (ID:1988) <> 172.18.65.254:8080 (ID:16777249) Policy denied by denylist DROPPED (TCP Flags: SYN)
command terminated with exit code 28
exit 28
c30b169467d2
```

The deny beat the monitor's allow-everything policy. web, which has no
egress policy of its own, lost the metadata server and kept everything else.
In the monitor's policy map the deny sits above the entities it may reach:

```bash
node=$(kubectl -n ops get pod -l app=monitor -o jsonpath='{.items[0].spec.nodeName}')
agent=$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=$node -o name)
id=$(kubectl -n ops get ciliumendpoint -l app=monitor -o jsonpath='{.items[0].status.id}')
kubectl -n kube-system exec $agent -c cilium-agent -- cilium-dbg bpf policy get $id | grep -E "^POLICY|Egress"
```

```text
POLICY   DIRECTION   LABELS (source:key[=value])       PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE
Deny     Egress      cidr:172.18.65.254/32             ANY          NONE         disabled    148     2         0        0
Allow    Egress      reserved:host                     ANY          NONE         disabled    -       -         0        0
Allow    Egress      reserved:world                    ANY          NONE         disabled    494     6         0        0
Allow    Egress      reserved:unmanaged                ANY          NONE         disabled    -       -         0        0
Allow    Egress      reserved:health                   ANY          NONE         disabled    -       -         0        0
Allow    Egress      reserved:init                     ANY          NONE         disabled    -       -         0        0
Allow    Egress      reserved:remote-node              ANY          NONE         disabled    -       -         0        0
Allow    Egress      reserved:kube-apiserver           ANY          NONE         disabled    -       -         0        0
Allow    Egress      reserved:ingress                  ANY          NONE         disabled    -       -         0        0
Allow    Egress      reserved:world-ipv4               ANY          NONE         disabled    -       -         0        0
Allow    Egress      reserved:world-ipv6               ANY          NONE         disabled    -       -         0        0
Allow    Egress      reserved:aggregate-cluster        ANY          NONE         disabled    2040    22        0        0
Allow    Egress      reserved:aggregate-world          ANY          NONE         disabled    -       -         0        0
```

Now remove `enableDefaultDeny` and watch web:

```bash
kubectl patch ciliumclusterwidenetworkpolicy block-metadata --type=json -p '[{"op": "remove", "path": "/spec/enableDefaultDeny"}]'
kubectl -n shop exec deploy/web -- curl -s -m 2 http://172.18.65.10:8080/hostname; echo "exit $?"
kubectl -n shop exec deploy/web -- dig +short +time=2 +tries=1 api.shop.svc.cluster.local; echo "exit $?"
kubectl apply -f chapters/65-cni-policies/manifests/block-metadata.yaml
kubectl -n shop exec deploy/web -- curl -s -m 2 http://172.18.65.10:8080/hostname; echo
```

```text
ciliumclusterwidenetworkpolicy.cilium.io/block-metadata patched
command terminated with exit code 28
exit 28
;; communications error to 10.96.0.10#53: timed out
;; no servers could be reached
command terminated with exit code 9
exit 9
ciliumclusterwidenetworkpolicy.cilium.io/block-metadata configured
c30b169467d2
```

Without it, the deny-only policy isolated every Pod in `shop` and `ops` for
egress, and web lost even DNS. Clean up the Cilium half:

```bash
kubectl delete -f chapters/65-cni-policies/manifests/block-metadata.yaml
kubectl delete -f chapters/65-cni-policies/manifests/shop.yaml
docker rm -f ch65-partner ch65-other ch65-files ch65-metadata
```

### Step 7: Calico's tiers

Rebuild the cluster on the `calico` profile (`make cluster PROFILE=calico`),
and install `calicoctl` at the Calico version in `versions.env` (the release
asset `calicoctl-linux-amd64`). Then run Step 1's commands again to start the
four servers and the shop.

```bash
calicoctl version
calicoctl get tiers
```

```text
Client Version:    v3.33.0
Git commit:        d2060a8417a60c37946901f1beb951011ea24557
Cluster Version:   v3.33.0
Cluster Type:      k8s,bgp,kubeadm,kdd
NAME            ORDER   
kube-admin      1000    
default         1e+06   
kube-baseline   1e+07   
```

`calicoctl` reads the cluster through your kubeconfig (`kdd`: the Kubernetes
datastore). A small function tests one cell of the matrix and prints the
HTTP status (`000`: no answer):

```bash
probe() { echo "$1 -> $2: $(kubectl -n ${1%/*} exec deploy/${1#*/} -c shell -- curl -s -o /dev/null -m 2 -w '%{http_code}' "$2" 2>/dev/null)"; }
probe ops/monitor http://172.18.65.254:8080/hostname
```

```text
ops/monitor -> http://172.18.65.254:8080/hostname: 200
```

[`manifests/calico-security-tier.yaml`](manifests/calico-security-tier.yaml)
creates a tier `security` with order 100, ahead of all the others, and
[`manifests/calico-block-metadata.yaml`](manifests/calico-block-metadata.yaml)
puts the metadata rule in it:

```yaml
apiVersion: projectcalico.org/v3
kind: GlobalNetworkPolicy
metadata:
  name: block-metadata
spec:
  tier: security
  order: 10
  namespaceSelector: kubernetes.io/metadata.name in {'shop', 'ops'}
  types: [Egress]
  egress:
    - action: Deny
      destination:
        nets: [172.18.65.254/32]
    - action: Pass
```

```bash
calicoctl apply -f chapters/65-cni-policies/manifests/calico-security-tier.yaml
calicoctl apply -f chapters/65-cni-policies/manifests/calico-block-metadata.yaml
calicoctl get globalnetworkpolicies -o wide
probe ops/monitor http://172.18.65.254:8080/hostname
probe ops/monitor http://172.18.65.10:8080/hostname
probe shop/web http://api.shop/hostname
```

```text
Successfully applied 1 'Tier' resource(s)
Successfully applied 1 'GlobalNetworkPolicy' resource(s)
NAME             TIER       ORDER   SELECTOR   
block-metadata   security   10                 
ops/monitor -> http://172.18.65.254:8080/hostname: 000
ops/monitor -> http://172.18.65.10:8080/hostname: 200
shop/web -> http://api.shop/hostname: 200
```

The metadata server is gone for `shop` and `ops`, and everything else passed
on to the `default` tier, where nothing restricts it. Take the `Pass` rule
out:

```bash
calicoctl patch globalnetworkpolicy block-metadata -p '{"spec": {"egress": [{"action": "Deny", "destination": {"nets": ["172.18.65.254/32"]}}]}}'
probe ops/monitor http://172.18.65.10:8080/hostname
probe shop/web http://api.shop/hostname
calicoctl get tier security -o yaml | grep -A2 "^spec"
calicoctl apply -f chapters/65-cni-policies/manifests/calico-block-metadata.yaml
probe shop/web http://api.shop/hostname
```

```text
Successfully patched 1 'GlobalNetworkPolicy' resource
ops/monitor -> http://172.18.65.10:8080/hostname: 000
shop/web -> http://api.shop/hostname: 000
spec:
  defaultAction: Deny
  order: 100
Successfully applied 1 'GlobalNetworkPolicy' resource(s)
shop/web -> http://api.shop/hostname: 200
```

Without `Pass`, all other egress of the selected Pods fell through to the
tier's `defaultAction: Deny`. It is the same trap as Cilium's deny-only
policy in Step 6, with a different fix.

### Step 8: A labelled set of addresses

[`manifests/calico-partners.yaml`](manifests/calico-partners.yaml) is a
GlobalNetworkSet with the label `role: partners` and the addresses of
`api.partner.example` and `files.partner.example`.
[`manifests/calico-api-egress.yaml`](manifests/calico-api-egress.yaml), a
policy in the `default` tier, lets api send DNS to CoreDNS and TCP 8080 to
that set:

```yaml
spec:
  order: 100
  selector: app == 'api'
  namespaceSelector: kubernetes.io/metadata.name == 'shop'
  types: [Egress]
  egress:
    - action: Allow
      protocol: UDP
      destination:
        namespaceSelector: kubernetes.io/metadata.name == 'kube-system'
        selector: k8s-app == 'kube-dns'
        ports: [53]
    - action: Allow
      protocol: TCP
      destination:
        selector: role == 'partners'
        ports: [8080]
```

```bash
calicoctl apply -f chapters/65-cni-policies/manifests/calico-partners.yaml
calicoctl apply -f chapters/65-cni-policies/manifests/calico-api-egress.yaml
calicoctl get globalnetworksets -o wide
calicoctl get globalnetworkpolicies -o wide
for url in http://api.partner.example:8080/hostname http://files.partner.example:8080/hostname http://other.partner.example:8080/hostname; do probe shop/api $url; done
kubectl get globalnetworkpolicies.crd.projectcalico.org
```

```text
Successfully applied 1 'GlobalNetworkSet' resource(s)
Successfully applied 1 'GlobalNetworkPolicy' resource(s)
NAME       NETS                              
partners   172.18.65.10/32,172.18.65.30/32   
NAME             TIER       ORDER   SELECTOR       
api-egress       default    100     app == 'api'   
block-metadata   security   10                     
shop/api -> http://api.partner.example:8080/hostname: 200
shop/api -> http://files.partner.example:8080/hostname: 200
shop/api -> http://other.partner.example:8080/hostname: 000
NAME             AGE
api-egress       6s
block-metadata   24s
```

The rule selects the set by its label, the way it would select Pods; adding
an address to the set changes every rule that uses it. The last command
shows where `calicoctl` stored the policies: in Calico's own custom
resources, which are not meant to be edited with `kubectl`. Remove them one
file at a time (`calicoctl delete` takes one `-f`):

```bash
calicoctl delete -f chapters/65-cni-policies/manifests/calico-api-egress.yaml
calicoctl delete -f chapters/65-cni-policies/manifests/calico-partners.yaml
calicoctl delete -f chapters/65-cni-policies/manifests/calico-block-metadata.yaml
calicoctl delete -f chapters/65-cni-policies/manifests/calico-security-tier.yaml
```

```text
Successfully deleted 1 'GlobalNetworkPolicy' resource(s)
Successfully deleted 1 'GlobalNetworkSet' resource(s)
Successfully deleted 1 'GlobalNetworkPolicy' resource(s)
Successfully deleted 1 'Tier' resource(s)
```

### Step 9: ClusterNetworkPolicy

The same cluster enforces the standard API. Start with a default for `shop`
in the `Baseline` tier ([`manifests/shop-baseline.yaml`](manifests/shop-baseline.yaml)):
nothing may connect to its Pods.

```yaml
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: shop-baseline
spec:
  tier: Baseline
  priority: 10
  subject:
    namespaces:
      matchLabels:
        kubernetes.io/metadata.name: shop
  ingress:
    - name: deny-everyone
      action: Deny
      from:
        - namespaces: {}
```

```bash
kubectl apply -f chapters/65-cni-policies/manifests/shop-baseline.yaml
kubectl get clusternetworkpolicies
probe shop/web http://api.shop/hostname
probe ops/monitor http://api.shop/hostname
kubectl -n shop get pods
```

```text
clusternetworkpolicy.policy.networking.k8s.io/shop-baseline created
NAME            TIER       PRIORITY   AGE
shop-baseline   Baseline   10         0s
shop/web -> http://api.shop/hostname: 000
ops/monitor -> http://api.shop/hostname: 000
NAME                   READY   STATUS    RESTARTS   AGE
api-79869758c4-554bx   2/2     Running   0          39s
web-fb794b78d-2nc28    1/1     Running   0          39s
```

The kubelet's probes still pass, as under any default deny. Now `shop` writes
its own NetworkPolicy, [`manifests/api-from-web.yaml`](manifests/api-from-web.yaml),
which lets web and every Pod in `ops` call api:

```bash
kubectl apply -f chapters/65-cni-policies/manifests/api-from-web.yaml
probe shop/web http://api.shop/hostname
probe ops/monitor http://api.shop/hostname
```

```text
networkpolicy.networking.k8s.io/api-from-web created
shop/web -> http://api.shop/hostname: 200
ops/monitor -> http://api.shop/hostname: 200
```

The namespace's policy decided, so the baseline never got a say. A rule in
the `Admin` tier comes first instead.
[`manifests/ops-out-of-shop.yaml`](manifests/ops-out-of-shop.yaml) denies
everything from `ops` into `shop` (priority 20), and
[`manifests/monitor-everywhere.yaml`](manifests/monitor-everywhere.yaml)
accepts the monitor into every namespace (priority 10):

```bash
kubectl apply -f chapters/65-cni-policies/manifests/ops-out-of-shop.yaml
probe ops/monitor http://api.shop/hostname
probe shop/web http://api.shop/hostname
kubectl apply -f chapters/65-cni-policies/manifests/monitor-everywhere.yaml
probe ops/monitor http://api.shop/hostname
```

```text
clusternetworkpolicy.policy.networking.k8s.io/ops-out-of-shop created
ops/monitor -> http://api.shop/hostname: 000
shop/web -> http://api.shop/hostname: 200
clusternetworkpolicy.policy.networking.k8s.io/monitor-everywhere created
ops/monitor -> http://api.shop/hostname: 200
```

The admin deny overrode shop's own allow. The accept with the lower priority
number was checked first and let the monitor back in; anyone else in `ops`
stays out. Last, the CNI-neutral version of Step 6's guard rail,
[`manifests/no-metadata.yaml`](manifests/no-metadata.yaml), with an egress
rule to a network:

```yaml
spec:
  tier: Admin
  priority: 5
  subject:
    namespaces: {}
  egress:
    - name: deny-metadata
      action: Deny
      to:
        - networks: ["172.18.65.254/32"]
```

```bash
kubectl apply -f chapters/65-cni-policies/manifests/no-metadata.yaml
probe ops/monitor http://172.18.65.254:8080/hostname
probe ops/monitor http://172.18.65.10:8080/hostname
kubectl get clusternetworkpolicies
```

```text
clusternetworkpolicy.policy.networking.k8s.io/no-metadata created
ops/monitor -> http://172.18.65.254:8080/hostname: 000
ops/monitor -> http://172.18.65.10:8080/hostname: 200
NAME                 TIER       PRIORITY   AGE
monitor-everywhere   Admin      10         10s
no-metadata          Admin      5          6s
ops-out-of-shop      Admin      20         15s
shop-baseline        Baseline   10         27s
```

Unlike a deny-only Cilium policy, a ClusterNetworkPolicy never isolates a
Pod: whatever no tier decides stays allowed. Clean up:

```bash
kubectl delete -f chapters/65-cni-policies/manifests/no-metadata.yaml -f chapters/65-cni-policies/manifests/monitor-everywhere.yaml -f chapters/65-cni-policies/manifests/ops-out-of-shop.yaml -f chapters/65-cni-policies/manifests/shop-baseline.yaml
kubectl delete -f chapters/65-cni-policies/manifests/shop.yaml
docker rm -f ch65-partner ch65-other ch65-files ch65-metadata
```

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `kubectl get cnp -A`, `kubectl get ccnp` | Cilium's policies; `VALID` says whether they parsed |
| `hubble observe --type l7 --from-pod <ns>/<pod>` (in an agent, with `--server <relay IP>:80`) | HTTP requests and DNS queries as Envoy and the DNS proxy saw them |
| `cilium-dbg fqdn cache list` (in the agent on the Pod's node) | which addresses each name resolved to, as learned by the DNS proxy |
| `cilium-dbg bpf policy get <endpoint id>` | the compiled allow and deny entries of one Pod |
| `calicoctl get tiers`, `calicoctl get globalnetworkpolicies -o wide` | Calico's tiers and global policies, with their order |
| `calicoctl get globalnetworksets -o wide` | Calico's named address sets |
| `kubectl get clusternetworkpolicies` | the cluster's ClusterNetworkPolicies, with tier and priority |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=65
```

The lab runs on the `cilium` profile. In `ch65-shop`, the Deployment `api`
serves HTTP on port 8080 behind the Service `api` (port 80); `web` and
`stranger` are netshoot Pods. In `ch65-ops`, `monitor` may send anything
anywhere (its policy `monitor-egress` allows all egress), and `backup` and
`reports` are netshoot Pods; `reports` has a policy, `reports-egress`.
`ch65-dev` has a netshoot Pod `tester`. Outside the cluster, on the kind
network, four servers answer on port 8080: `api.partner.example`
(`172.18.65.10`), `other.partner.example` (`172.18.65.20`),
`files.partner.example` (`172.18.65.30`), and a stand-in for a cloud
metadata service at `172.18.65.254`, which has no name. Every Pod has a
container named `shell` to test from, for example:

```bash
kubectl -n ch65-shop exec deploy/web -c shell -- curl -s -m 2 -w ' %{http_code}\n' http://api/hostname
kubectl -n ch65-ops exec deploy/reports -c shell -- curl -s -m 2 http://files.partner.example:8080/hostname
```

Type `make check CH=65` after each task. Solutions:
`chapters/65-cni-policies/lab/solutions.md`.

### Task 1: Only some requests reach the api

`web` may call `api` on port 8080 only with `GET /hostname` and `GET /echo`,
with or without a query string; nothing else may reach `api`.

- `web` gets `200` from `GET /hostname` and from `GET /echo?msg=hi`
- `web` gets `403` from `GET /clientip` and from `POST /echo`
- `stranger` gets no answer from `api`

### Task 2: The partner, and nothing else outside

`api` may call the partner, `api.partner.example`, on TCP port 8080, and
nothing else outside the cluster.

- `api` gets an answer from `http://api.partner.example:8080/`
- `api` gets no answer from `http://other.partner.example:8080/` or from `http://172.18.65.254:8080/`
- `api` still resolves `kubernetes.default.svc.cluster.local`

### Task 3: Backups talk to the API server

`backup` in `ch65-ops` copies objects from the Kubernetes API server, and
should reach nothing outside the cluster.

- `backup` gets the API server's version from `https://kubernetes.default.svc/version`
- `backup` gets no answer from `http://172.18.65.10:8080/`

### Task 4: No metadata service for the shop

A CiliumClusterwideNetworkPolicy named `block-metadata` keeps every Pod in
`ch65-shop` and `ch65-ops` away from `172.18.65.254`, whatever other policies
allow, and changes nothing else for them.

- The CiliumClusterwideNetworkPolicy `block-metadata` exists
- `monitor` gets no answer from `http://172.18.65.254:8080/`, but still gets one from `http://172.18.65.10:8080/`
- `stranger` gets no answer from `http://172.18.65.254:8080/`, but still gets one from `http://172.18.65.10:8080/`
- `tester` in `ch65-dev` still gets an answer from `http://172.18.65.254:8080/`

### Task 5: Reports cannot reach the file server

`reports` should download from `files.partner.example` on port 8080, and the
policy `reports-egress` was written for that. The name resolves, but
`reports` gets no answer. Fix the policy.

- `reports` gets an answer from `http://files.partner.example:8080/`
- `reports` gets no answer from `http://other.partner.example:8080/`
- `reports-egress` still allows the file server by name (`toFQDNs`), and has no `toCIDR`, `toCIDRSet`, or `toEntities` rules

## Exam tips

> **Exam tip:** A `toFQDNs` rule needs a `dns` rule on the egress rule to
> CoreDNS. If a name resolves but the connection times out, look for DNS
> records in `hubble observe --type l7`: none means the lookups bypass the
> proxy.

> **Exam tip:** A `403` with the body `Access denied` comes from Cilium's
> Envoy, not from the application: an HTTP rule did not match. Check the
> method and the full path, query string included.

> **Exam tip:** In a CiliumNetworkPolicy, `fromEndpoints` and `toEndpoints`
> match the policy's own namespace unless the selector names
> `k8s:io.kubernetes.pod.namespace`. To reach CoreDNS, name `kube-system`.

> **Exam tip:** For "no one may ever reach X" use a deny rule (or a
> ClusterNetworkPolicy in the `Admin` tier), and make sure the policy does
> not isolate its Pods for everything else.

## Common mistakes

- **A toFQDNs rule without a DNS proxy rule.** The name resolves, nothing is learned, and the connection times out (or works only while another Pod's lookup is cached).
- **An HTTP path rule without the query string.** `path: /echo` refuses `/echo?msg=hi`.
- **Forgetting that a CiliumClusterwideNetworkPolicy matches every namespace.** Without a namespace in its selectors, it selects Pods cluster-wide.
- **A deny-only policy that isolates its Pods.** Without `enableDefaultDeny: false` for that direction, everything else the Pods did is now denied.
- **Allowing the API server by address.** On Cilium it is the entity `kube-apiserver`, not a CIDR.
- **A Calico policy tier without a final `Pass`.** Traffic the tier's policies do not match is denied at the end of the tier, before any NetworkPolicy is consulted.
- **Expecting a Baseline ClusterNetworkPolicy to win.** Any NetworkPolicy that selects the Pod decides first.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` A CiliumNetworkPolicy in namespace `shop` selects `app: api` and has one ingress rule: `fromEndpoints: [{matchLabels: {app: monitor}}]`. A Pod labelled `app: monitor` in namespace `ops` calls api. What happens?

- **A.** It is allowed: the selector matches the label in every namespace
- **B.** It is dropped: without a namespace label, the selector only matches Pods in `shop`
- **C.** It is allowed, because CiliumNetworkPolicies ignore namespaces
- **D.** The policy is rejected as invalid

**2.** `CKNE` web calls api and gets `403` with the body `Access denied`. api's only policy is a CiliumNetworkPolicy with HTTP rules on port 8080. Where did the 403 come from?

- **A.** From api, which checked the request itself
- **B.** From CoreDNS, which refused the name
- **C.** From Envoy on the node, which refused a request no HTTP rule matched; api never saw it
- **D.** From kube-proxy, because the Service port is wrong

**3.** `CKNE` An HTTP rule allows `method: GET`, `path: /echo`. Which request is refused?

- **A.** `GET /echo?msg=hi`
- **B.** `GET /echo`
- **C.** Neither: the query string is ignored
- **D.** Both: GET rules need a host

**4.** `CKNE` A policy lets `reports` send UDP and TCP 53 to CoreDNS and has a `toFQDNs` rule for `files.partner.example` on port 8080. `dig` from reports resolves the name, but `curl` to it times out. What is missing?

- **A.** A Service for files.partner.example
- **B.** An ingress rule on the file server
- **C.** A toCIDR rule for CoreDNS
- **D.** A `rules: dns` section on the rule to CoreDNS, so the lookups go through the DNS proxy

**5.** `CKNE` api's DNS rule has `matchPattern: "*.partner.example"`. What does a lookup of `kubernetes.default.svc.cluster.local` from api get?

- **A.** The Service's ClusterIP
- **B.** `REFUSED` from Cilium's DNS proxy
- **C.** A timeout
- **D.** `NXDOMAIN` from CoreDNS

**6.** `CKNE` On Cilium, which egress rule lets a Pod reach the Kubernetes API server?

- **A.** `toEntities: [kube-apiserver]` with port 6443
- **B.** `toCIDR` with the control plane node's address and port 6443
- **C.** `toEndpoints` with `k8s:component: kube-apiserver`
- **D.** `toFQDNs` with `matchName: kubernetes.default.svc`

**7.** `CKNE` A CiliumClusterwideNetworkPolicy selects every Pod in `shop` and has only an `egressDeny` rule for 172.18.65.254/32, with no `enableDefaultDeny` field. No other policy selects these Pods. What can they still reach?

- **A.** Everything except 172.18.65.254
- **B.** Only Pods in their own namespace
- **C.** Nothing: the policy isolates them for egress, and it allows nothing
- **D.** Everything: a deny-only policy has no effect

**8.** `CKNE` monitor's CiliumNetworkPolicy allows egress to `world`. A clusterwide policy denies egress to 172.18.65.254 for the same Pod. What happens to monitor's connection to 172.18.65.254?

- **A.** Allowed: the namespaced policy is more specific
- **B.** Allowed, because the allow was created first
- **C.** It depends on the policies' names
- **D.** Denied: a deny rule wins over every allow

**9.** `CKNE` A Calico GlobalNetworkPolicy in tier `security` (order 100) selects the Pods in `shop` for egress. Its only rule denies 172.18.65.254/32. A NetworkPolicy in `shop` allows egress to the partner. Does a shop Pod reach the partner?

- **A.** No: no rule in `security` matched, so the tier's default action denies it before the default tier is reached
- **B.** Yes: the NetworkPolicy allows it
- **C.** Yes: Calico ignores tiers for NetworkPolicies
- **D.** Only if the GlobalNetworkPolicy's order is above 1000

**10.** `CKNE` A ClusterNetworkPolicy in the `Admin` tier denies ingress from namespace `ops` to namespace `shop`. A NetworkPolicy in `shop` allows ingress from `ops`. Can Pods in `ops` connect to `shop`?

- **A.** Yes: the namespace's own policy wins
- **B.** Yes, if the NetworkPolicy was created after the ClusterNetworkPolicy
- **C.** No: an Admin-tier Deny is final, before NetworkPolicies are consulted
- **D.** No, but only for Pods without labels

**11.** `CKNE` A `Baseline` ClusterNetworkPolicy denies all ingress to `shop`. A NetworkPolicy in `shop` allows web to call api. Does web reach api?

- **A.** No: Baseline denies are final
- **B.** Yes: the NetworkPolicy decides first, and the Baseline tier only applies when no NetworkPolicy did
- **C.** No, unless the Baseline policy has a higher priority number
- **D.** Yes, but only on port 80

**12. (Task)** `CKNE` In namespace `pay`, Pods labelled `app: checkout` may call the Pods labelled `app: payments` on port 8080 only with `POST /charge`. Nothing else may reach the payments Pods. Write the policy and show both outcomes.

**13. (Task)** `CKNE` Pods labelled `app: payments` in `pay` must reach `api.bank.example` on TCP 443 by name, resolve names through CoreDNS, and reach nothing else. Write the policy, and show what Cilium learned.

**14. (Task)** `CKNE` On a cluster whose CNI implements ClusterNetworkPolicy, make sure no Pod in any namespace can reach 169.254.169.254, whatever the namespaces' own policies say, without changing anything else.

<details>
<summary>Answers</summary>

**1. B.** Like a NetworkPolicy's podSelector, an endpoint selector in a namespaced CiliumNetworkPolicy is limited to the policy's own namespace. Adding `k8s:io.kubernetes.pod.namespace: ops` to the selector names the other namespace.

**2. C.** A port with HTTP rules sends connections through Cilium's Envoy proxy. Envoy forwards matching requests and answers the others with 403 itself. Hubble records them as http-request DROPPED.

**3. A.** Method and path are regular expressions that must match the whole value, and the path includes the query string. `path: '/echo(\?.*)?'` allows `/echo` with or without one.

**4. D.** Cilium learns which addresses a name resolved to only from lookups that pass its DNS proxy, and only a dns rule sends them there. Without it the query reaches CoreDNS directly, the toFQDNs selector stays empty, and the connection is dropped. It may work by accident while another Pod's proxied lookup of the same name is cached on that node.

**5. B.** The proxy forwards only names that match the rule's patterns and answers the others with REFUSED, which Hubble records as dns-request proxy DROPPED. `matchPattern: "*"` allows every name.

**6. A.** Cilium knows the API server as the entity kube-apiserver, not as an address outside the cluster, so CIDR rules do not match it. The kubernetes Service's port 443 is translated to 6443 before the policy decides.

**7. C.** Any policy with egress rules, deny rules included, isolates its Pods for egress. `enableDefaultDeny: {egress: false}` makes the policy add only its deny, so everything else stays as it was.

**8. D.** Cilium has no priorities between policies: deny rules always take precedence over allow rules, wherever they come from. Hubble records the drop as Policy denied by denylist.

**9. A.** When policies in a tier select a Pod and none of their rules matches, the tier's defaultAction (Deny) applies. A final `action: Pass` rule hands the rest of the traffic to the next tier, where the NetworkPolicy is.

**10. C.** The Admin tier is evaluated first, and its Accept or Deny ends the evaluation. Only Pass, or no matching rule, lets the NetworkPolicies decide.

**11. B.** Baseline rules are defaults that a namespace can override. A NetworkPolicy that selects the Pod decides the connection (allow or deny), so the baseline is never consulted for it.

**12.**

```bash
kubectl -n pay apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: payments-http
spec:
  endpointSelector:
    matchLabels:
      app: payments
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: checkout
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
          rules:
            http:
              - method: POST
                path: /charge
EOF
kubectl -n pay exec deploy/checkout -- curl -s -o /dev/null -w '%{http_code}\n' -X POST http://payments/charge
kubectl -n pay exec deploy/checkout -- curl -s -o /dev/null -w '%{http_code}\n' http://payments/charge
```

The first request is forwarded; the GET gets 403 from Envoy. Pods other than checkout get no answer at all, because no rule names them.

**13.**

```bash
kubectl -n pay apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: payments-bank
spec:
  endpointSelector:
    matchLabels:
      app: payments
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: kube-dns
      toPorts:
        - ports:
            - port: "53"
              protocol: ANY
          rules:
            dns:
              - matchPattern: "*"
    - toFQDNs:
        - matchName: api.bank.example
      toPorts:
        - ports:
            - port: "443"
              protocol: TCP
EOF
kubectl -n pay exec deploy/payments -- curl -s -m 3 -o /dev/null -w '%{http_code}\n' https://api.bank.example/
node=$(kubectl -n pay get pod -l app=payments -o jsonpath='{.items[0].spec.nodeName}')
agent=$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=$node -o name)
kubectl -n kube-system exec $agent -c cilium-agent -- cilium-dbg fqdn cache list
```

The dns rule sends the lookups through the DNS proxy, which records the bank's addresses in the FQDN cache for the toFQDNs rule.

**14.**

```bash
kubectl apply -f - <<'EOF'
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: no-metadata
spec:
  tier: Admin
  priority: 5
  subject:
    namespaces: {}
  egress:
    - name: deny-metadata
      action: Deny
      to:
        - networks: ["169.254.169.254/32"]
EOF
kubectl get clusternetworkpolicies
```

The Admin tier is evaluated before NetworkPolicies, so no namespace can allow it back. A ClusterNetworkPolicy does not isolate Pods: connections no tier decides stay allowed. On Cilium, the same guard rail is a CiliumClusterwideNetworkPolicy with egressDeny and `enableDefaultDeny: {egress: false}`.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Cilium documentation: [Layer 7 Policy](https://docs.cilium.io/en/stable/security/policy/language/#layer-7-examples) and [DNS-based policies](https://docs.cilium.io/en/stable/security/policy/language/#dns-based)
- Cilium documentation: [Deny policies](https://docs.cilium.io/en/stable/security/policy/language/#deny-policies) and [Entities based](https://docs.cilium.io/en/stable/security/policy/language/#entities-based)
- Calico documentation: [Get started with Calico network policy](https://docs.tigera.io/calico/latest/network-policy/get-started/calico-policy/calico-network-policy) and [Policy tiers](https://docs.tigera.io/calico/latest/network-policy/policy-tiers/tiered-policy)
- Kubernetes SIG Network: [Network Policy API](https://network-policy-api.sigs.k8s.io/)
