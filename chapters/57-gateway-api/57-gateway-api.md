# Chapter 57: Gateway API

> **Exams:** CKNE · D2 Service Networking and DNS (Managing Traffic with the Gateway API (Gateway, HTTPRoutes))
> **Difficulty:** Intermediate
> **Time:** ~60 min reading, ~45 min lab
> **Lab tier:** 1 (kind, profile `cilium-kpr`)
> **Prerequisites:** Chapter 44 (HTTP and TLS), Chapter 53 (L4 Services, LB-IPAM), Chapter 54 (Cilium's kube-proxy replacement); Chapter 12 for the short version

## Learning objectives

After this chapter you can:

- Explain what a layer 7 gateway adds to a Service, and how the Gateway API splits the job between GatewayClass, Gateway, and Routes
- Create a Gateway and read its status: Accepted, Programmed, addresses, and attached Routes
- Route HTTP by host name, path, and header, split traffic by weight, rewrite paths, and redirect
- Send traffic to a Service in another namespace with a ReferenceGrant, and control which namespaces may attach Routes
- Route gRPC with a GRPCRoute
- Move an application from Ingress to the Gateway API

## Concepts

### Why a layer 7 gateway

A Service works at layer 4 (Chapter 53): it forwards TCP connections without
looking inside them. Many applications behind one public address need more:
send `shop.example` to one app and `api.example` to another, send `/beta` to
a new version, try a canary with one header, redirect an old host name. All of
that needs the HTTP request itself: its Host header, path, and headers
(Chapter 44).

A **reverse proxy** does it. It accepts the client's connection, reads the
request, decides which backend should answer, and opens a second connection to
that backend. The client talks only to the proxy. In Cilium, that proxy is
**Envoy**, an open-source proxy that runs as the DaemonSet `cilium-envoy` on
every node; Istio and many other implementations use Envoy too.

Kubernetes had one API for this for years: **Ingress**. It covers host and
path routing and TLS, and nothing more; everything else (rewrites, weights,
header matches, timeouts) went into annotations that differ per controller.
The Ingress API is frozen, and the most widely used controller,
ingress-nginx, was retired in March 2026. Its successor is the Gateway API.

### The Gateway API: three resources, three roles

The **Gateway API** is a set of CRDs maintained by SIG Network, installed in
each cluster at one version (`v1.6.1` in the lab cluster). It splits what one
Ingress did into resources that different people own:

| Resource | Owned by | What it says |
| --- | --- | --- |
| **GatewayClass** | the infrastructure provider | a kind of gateway, and the controller that implements it (`cilium`, `istio`, ...) |
| **Gateway** | the cluster operator | one gateway instance: its class, and its **listeners** (protocol, port, host name, TLS, and which namespaces may attach Routes) |
| **Route** (`HTTPRoute`, `GRPCRoute`, `TLSRoute`, ...) | the application developer | which requests go to which backends |

A Route names its Gateway in `parentRefs`; this is called **attaching** to the
Gateway. Its rules name Services in `backendRefs`. The operator controls
which Routes may attach with `allowedRoutes` on each listener: from the same
namespace (the default), all namespaces, or namespaces with a label.

A GatewayClass is cluster-scoped; Gateways and Routes live in namespaces.
Every implementation reports back in `status`: a Gateway has the conditions
`Accepted` and `Programmed` and its addresses; each listener reports how many
Routes it carries; each Route reports `Accepted` (it may attach) and
`ResolvedRefs` (its backends exist and may be used) per parent Gateway. Those
conditions are where every problem shows first.

### Routing HTTP

An **HTTPRoute** has `hostnames` and a list of rules. Each rule has:

- `matches`: path (`Exact`, `PathPrefix`, or `RegularExpression`), headers,
  query parameters, and method. A rule without matches catches everything.
  When several rules match, the most specific one wins: an exact path beats a
  prefix, a longer prefix beats a shorter one, and more header matches beat
  fewer.
- `filters`: changes on the way, such as `RequestHeaderModifier`,
  `URLRewrite` (change the host or path before forwarding), and
  `RequestRedirect` (answer with a 3xx redirect instead of forwarding).
- `backendRefs`: Services and ports, each with an optional `weight`. Weights
  split new requests in proportion: 90 and 10 send about one request in ten
  to the second backend. That is **traffic splitting**, the basis of a
  **canary release**: a new version gets a small share of real traffic before
  it gets all of it.

A **GRPCRoute** is the same idea for gRPC (Chapter 44): it matches the gRPC
service and method instead of a path, and makes the gateway speak HTTP/2 to
the backend. gRPC without TLS uses **h2c**, HTTP/2 over plain TCP.

### Across namespaces: ReferenceGrant

A Route may name a backend in another namespace (`namespace` in its
`backendRef`). That would let anyone who can write a Route in their namespace
send traffic into someone else's Service. So the other namespace has to agree,
with a **ReferenceGrant**: an object in the target namespace that says "Routes
of this kind, from that namespace, may refer to Services here." Without one,
the Route's `ResolvedRefs` is `False` with the reason `RefNotPermitted`, and the
gateway answers HTTP 500 for that rule.

The two cross-namespace decisions belong to different people:

- A Route attaching to a Gateway in another namespace is the Gateway owner's
  call: the listener's `allowedRoutes`.
- A Route sending traffic to a Service in another namespace is the Service
  owner's call: a ReferenceGrant in the Service's namespace.

### Cilium's implementation

Cilium implements the GatewayClass `cilium` when it runs with
`gatewayAPI.enabled=true`, and it needs its kube-proxy replacement, so the lab
uses the `cilium-kpr` profile. For each Gateway, Cilium creates a Service of
type LoadBalancer named `cilium-gateway-<gateway>` and gives it an address
from LB-IPAM (Chapter 53); an L2 announcement policy makes that address
answer ARP on the kind network (Chapter 59 explains how). Traffic to the
address is steered by eBPF to the `cilium-envoy` Pod on the node, which holds
the listeners and routes Cilium translated from the Gateway API objects.
Istio implements the class `istio` with an Envoy Deployment per Gateway; the
YAML of Gateways and Routes is the same for both.

Envoy adds the header **X-Forwarded-For** with the client's address to every
request it forwards. The backend's connection comes from the proxy, so this
header is how the application learns who the client was.

> **Why this matters for Kubernetes:** a Gateway turns the cluster's edge into
> objects with status. When a request gets a 404, 500, or 503 from Envoy, the
> answer is almost always in the conditions of the Gateway, the listener, or
> the Route, not in a log.

### From Ingress to the Gateway API

An Ingress maps onto the new resources directly:

| Ingress | Gateway API |
| --- | --- |
| IngressClass | GatewayClass |
| the controller's shared entry point | a Gateway with a listener per port (and per host name for TLS) |
| `spec.rules[].host` | `hostnames` of an HTTPRoute |
| `paths` with `pathType: Prefix` or `Exact` | `matches` with `PathPrefix` or `Exact` |
| `backend.service` | `backendRefs` |
| `spec.tls` | a listener with `protocol: HTTPS` and `tls.certificateRefs` (Chapter 67) |
| annotations (rewrites, redirects, canaries, ...) | filters, weights, and matches in the Route |

The SIG Network tool **ingress2gateway** (1.0 since March 2026) reads Ingress
objects and prints Gateway API equivalents, for several providers'
annotations: `ingress2gateway print --providers=ingress-nginx`. Its output is
a starting point to review, not a finished configuration. A safe migration
runs both side by side: create the Gateway and Routes, test them on the
Gateway's address, then move DNS, then delete the Ingress.

### Packet walk: a request through the Gateway

A client outside the cluster (`172.18.0.5`) sends `GET /hostname` with
`Host: shop.example` to the Gateway's address, `172.18.57.0`.

```mermaid
sequenceDiagram
    participant V as client (172.18.0.5)
    participant N as node announcing 172.18.57.0
    participant E as cilium-envoy on that node
    participant P as web-v1 Pod (10.244.x.x:8080)
    V->>N: ARP: who has 172.18.57.0? (answered by the node, L2 announcement)
    V->>N: SYN 172.18.0.5 → 172.18.57.0:80
    Note over N: eBPF steers the connection to the local Envoy
    N->>E: connection 1: client ↔ Envoy
    V->>E: GET /hostname, Host: shop.example
    Note over E: listener http, HTTPRoute shop:<br>no x-canary header, path / → rule 3<br>weights 90/10 pick web-v1
    E->>P: connection 2: GET /hostname, X-Forwarded-For: 172.18.0.5
    P->>E: 200 web-v1-...
    E->>V: 200 web-v1-...
```

*Text description:* the client finds the Gateway's address on the kind network
through ARP, answered by the node Cilium chose to announce it. The TCP
connection is steered by eBPF to the Envoy proxy on that node, which reads the
HTTP request, matches it against the listener and the HTTPRoute's rules, picks
a backend by weight, and forwards the request on a second connection to one of
the Service's Pods, adding X-Forwarded-For. The response travels back the same
two connections.

## Guided walkthrough

The walkthrough needs the `cilium-kpr` cluster: `make cluster PROFILE=cilium-kpr`
(this replaces a cluster on another profile). It runs in the namespaces `demo`
and `backend`, and tests from a netshoot container on the kind network.

### Step 1: The pieces

```bash
kubectl get gatewayclass
kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version} {.metadata.annotations.gateway\.networking\.k8s\.io/channel}'; echo
kubectl -n kube-system get daemonset cilium-envoy
kubectl apply -f chapters/57-gateway-api/manifests/lb.yaml
```

```text
NAME     CONTROLLER                     ACCEPTED   AGE
cilium   io.cilium/gateway-controller   True       4m13s
v1.6.1 standard
NAME           DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR            AGE
cilium-envoy   3         3         3       3            3           kubernetes.io/os=linux   4m14s
ciliumloadbalancerippool.cilium.io/ch57-demo created
ciliuml2announcementpolicy.cilium.io/ch57-demo created
```

[`manifests/lb.yaml`](manifests/lb.yaml) gives Gateways addresses from
`172.18.57.0/28` and announces them on the kind network.

### Step 2: A Gateway

[`manifests/apps.yaml`](manifests/apps.yaml) starts `web-v1` and `web-v2` in
`demo`, and `api` and a gRPC server `grpc` in `backend`.
[`manifests/gateway.yaml`](manifests/gateway.yaml) is a Gateway `web` with one
HTTP listener on port 80, for Routes in its own namespace:

```bash
kubectl apply -f chapters/57-gateway-api/manifests/apps.yaml
kubectl apply -f chapters/57-gateway-api/manifests/gateway.yaml
kubectl -n demo get gateway web
kubectl -n demo get gateway web -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}{"\n"}{range .status.listeners[*]}{.name}: attachedRoutes={.attachedRoutes}{"\n"}{end}'
kubectl -n demo get service
```

```text
NAME   CLASS    ADDRESS       PROGRAMMED   AGE
web    cilium   172.18.57.0   True         1s
Accepted=True Programmed=True
http: attachedRoutes=0
NAME                 TYPE           CLUSTER-IP      EXTERNAL-IP   PORT(S)        AGE
cilium-gateway-web   LoadBalancer   10.96.156.94    172.18.57.0   80:30097/TCP   1s
web-v1               ClusterIP      10.96.131.57    <none>        80/TCP         3s
web-v2               ClusterIP      10.96.138.105   <none>        80/TCP         3s
```

Cilium created the Service `cilium-gateway-web`, and LB-IPAM gave it the first
address of the pool. With no Route yet, Envoy answers every request with 404:

```bash
docker run -d --name ch57-visitor --network kind nicolaka/netshoot:v0.14 sleep infinity >/dev/null
docker exec ch57-visitor curl -s -i http://172.18.57.0/ | head -3
```

```text
HTTP/1.1 404 Not Found
date: Sat, 28 Nov 2026 18:34:11 GMT
server: envoy
```

### Step 3: HTTPRoutes

[`manifests/routes.yaml`](manifests/routes.yaml) holds two Routes. `shop`
serves `shop.example` with three rules: `/v2` goes to `web-v2` with the prefix
rewritten to `/`; requests with `x-canary: yes` go to `web-v2`; everything else
is split 90/10 between `web-v1` and `web-v2`. `old-shop` redirects
`old-shop.example` to `shop.example`.

```bash
kubectl apply -f chapters/57-gateway-api/manifests/routes.yaml
kubectl -n demo get httproute
kubectl -n demo get httproute shop -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

```text
NAME       HOSTNAMES              AGE
old-shop   ["old-shop.example"]   8s
shop       ["shop.example"]       8s
Accepted=True Accepted
ResolvedRefs=True ResolvedRefs
```

Now send requests. The Host header picks the Route, as with any virtual host
(Chapter 44):

```bash
for i in $(seq 20); do docker exec ch57-visitor curl -s -H 'Host: shop.example' http://172.18.57.0/hostname; echo; done | sort | uniq -c
docker exec ch57-visitor curl -s -H 'Host: shop.example' -H 'x-canary: yes' http://172.18.57.0/hostname; echo
docker exec ch57-visitor curl -s -H 'Host: shop.example' http://172.18.57.0/v2/hostname; echo
docker exec ch57-visitor curl -s -i -H 'Host: old-shop.example' http://172.18.57.0/cart | head -2
docker exec ch57-visitor curl -s -i -H 'Host: other.example' http://172.18.57.0/ | head -1
docker exec ch57-visitor curl -s -H 'Host: shop.example' 'http://172.18.57.0/header?key=X-Forwarded-For'; echo
```

```text
     18 web-v1-9555b56dc-xkz9q
      2 web-v2-65d95c97b6-rlvjx
web-v2-65d95c97b6-rlvjx
web-v2-65d95c97b6-rlvjx
HTTP/1.1 301 Moved Permanently
location: http://shop.example:80/cart
HTTP/1.1 404 Not Found
172.18.0.5
```

Eighteen to two is the 90/10 split. The canary header and the `/v2` path both
reached `web-v2`, the latter as `/hostname` after the rewrite. The redirect
kept the path, an unknown host got 404, and the backend saw the client's
address in X-Forwarded-For.

### Step 4: Across namespaces

[`manifests/api-route.yaml`](manifests/api-route.yaml) is a Route in `demo`
whose backend is the Service `api` in `backend`:

```bash
kubectl apply -f chapters/57-gateway-api/manifests/api-route.yaml
kubectl -n demo get httproute api -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'
docker exec ch57-visitor curl -s -i -H 'Host: api.example' http://172.18.57.0/hostname | head -1
```

```text
Accepted=True Accepted: Accepted HTTPRoute
ResolvedRefs=False RefNotPermitted: Cross namespace references are not allowed
HTTP/1.1 500 Internal Server Error
```

The Route attached, but its backend is refused. [`manifests/grant.yaml`](manifests/grant.yaml)
is a ReferenceGrant in `backend` that lets HTTPRoutes and GRPCRoutes from
`demo` refer to Services there:

```bash
kubectl apply -f chapters/57-gateway-api/manifests/grant.yaml
kubectl -n demo get httproute api -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
docker exec ch57-visitor curl -s -H 'Host: api.example' http://172.18.57.0/hostname; echo
```

```text
Accepted=True Accepted
ResolvedRefs=True ResolvedRefs
api-78b549cb76-lzvff
```

The other direction is the listener's decision. A Route in `backend` that names
the Gateway `web` in `demo` as its parent (`parentRefs: [{name: web, namespace:
demo}]`) is refused, because the listener allows Routes from its own namespace
only:

```text
Accepted=False NotAllowedByListeners: HTTPRoute is not allowed to attach to this Gateway due to namespace restrictions
ResolvedRefs=True ResolvedRefs: Service reference is valid
```

### Step 5: gRPC

[`manifests/grpc-route.yaml`](manifests/grpc-route.yaml) sends calls to the
standard gRPC health service for `grpc.example` to the server in `backend`
(the ReferenceGrant already covers GRPCRoutes). The test server has no
reflection, so `grpcurl` needs the service definition,
[`manifests/health.proto`](manifests/health.proto):

```bash
kubectl apply -f chapters/57-gateway-api/manifests/grpc-route.yaml
kubectl -n demo get grpcroute health -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
docker cp chapters/57-gateway-api/manifests/health.proto ch57-visitor:/tmp/health.proto
docker exec ch57-visitor grpcurl -plaintext -import-path /tmp -proto health.proto -authority grpc.example 172.18.57.0:80 grpc.health.v1.Health/Check
```

```text
Accepted=True Accepted
ResolvedRefs=True ResolvedRefs
{
  "status": "SERVING"
}
```

`-authority` is gRPC's Host header. The same call to `shop.example` reaches an
HTTPRoute, whose backends Envoy speaks HTTP/1.1 to, and fails:

```bash
docker exec ch57-visitor grpcurl -plaintext -import-path /tmp -proto health.proto -authority shop.example 172.18.57.0:80 grpc.health.v1.Health/Check
```

```text
ERROR:
  Code: Unavailable
  Message: upstream connect error or disconnect/reset before headers. reset reason: protocol error
```

### Step 6: The Ingress it replaces

[`manifests/ingress.yaml`](manifests/ingress.yaml) is the Ingress for the last
rule of the Route `shop` (host `shop.example`, path `/`, Service `web-v1`).
The lab cluster has no Ingress controller, so only validate it:

```bash
kubectl apply --dry-run=server -f chapters/57-gateway-api/manifests/ingress.yaml
kubectl get ingressclass
```

```text
ingress.networking.k8s.io/shop created (server dry run)
No resources found
```

Compare the two files: `host` became `hostnames`, the path became a match, the
`backend.service` became a `backendRef`, and the class moved from the Ingress
to the Gateway. The canary, the rewrite, and the redirect would have been
controller-specific annotations on an Ingress.

Clean up:

```bash
docker rm -f ch57-visitor
kubectl delete namespace demo backend
kubectl delete -f chapters/57-gateway-api/manifests/lb.yaml
```

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `kubectl get gatewayclass` | the classes and whether their controller accepted them |
| `kubectl get gateway -A` | Gateways, their addresses, and `PROGRAMMED` |
| `kubectl get gateway <gw> -o yaml` (the `status`) | conditions, addresses, and per listener `attachedRoutes` |
| `kubectl get httproute,grpcroute -A` | every Route and its host names |
| `kubectl get httproute <r> -o jsonpath='{.status.parents[*].conditions}'` | `Accepted` and `ResolvedRefs`, with reasons |
| `curl -H 'Host: <name>' http://<gateway address>/` | test a Route before DNS points at the Gateway |
| `grpcurl -plaintext -authority <name> <address>:80 <service>/<method>` | call gRPC through the Gateway |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=57
```

The lab runs on the `cilium-kpr` profile; `make lab` builds that cluster if
the current one runs another profile. The setup creates:

- in `ch57-gateway`: the Deployments and Services `web-v1` and `web-v2` (port 80)
- in `ch57-backend`: the Deployment and Service `api` (port 80), and `grpc`, a gRPC server with the standard health service (Service `grpc`, port 5000)
- the LB-IPAM pool `ch57-pool` (`172.18.57.16/28`) and an L2 announcement policy, so Gateways get reachable addresses
- `ch57-outside`, a netshoot container on the kind network, with `health.proto` in `/tmp`

Test from outside with `docker exec ch57-outside curl -H 'Host: <name>'
http://<Gateway address>/hostname`; every agnhost server answers `/hostname`
with its Pod's name. Type `make check CH=57` after each task. Solutions:
`chapters/57-gateway-api/lab/solutions.md`.

### Task 1: A Gateway

Create the Gateway for the shop.

- A Gateway `shop` in `ch57-gateway`, class `cilium`
- One listener `http`: protocol `HTTP`, port `80`, Routes allowed from all namespaces
- The Gateway is `Programmed` and has an address from `172.18.57.16/28`

### Task 2: A canary for the storefront

Serve `shop.example` from both versions of the web app.

- An HTTPRoute `storefront` in `ch57-gateway`, attached to `shop`, for the host name `shop.example`
- Requests with the header `x-canary: yes` go to `web-v2`
- All other requests go to `web-v1` (weight `90`) and `web-v2` (weight `10`), in one rule without matches

### Task 3: A beta path

Let testers reach the new version at `shop.example/beta/...`.

- Requests to `shop.example` whose path starts with `/beta` go to `web-v2`, with `/beta` removed from the path: `/beta/hostname` reaches `web-v2` as `/hostname`

### Task 4: The old host name

The shop used to be `old.shop.example`.

- An HTTPRoute `legacy` attached to `shop` answers every request for `old.shop.example` with a `301` redirect to `shop.example`, with the same path

### Task 5: The API in another namespace

- An HTTPRoute `api` in `ch57-gateway`, attached to `shop`, sends every request for `api.shop.example` to the Service `api` (port 80) in `ch57-backend`
- The Route's `ResolvedRefs` condition is `True`

### Task 6: gRPC

- A GRPCRoute `health` in `ch57-gateway`, attached to `shop`, sends calls to the service `grpc.health.v1.Health` for `grpc.shop.example` to the Service `grpc` (port 5000) in `ch57-backend`
- `grpcurl` from `ch57-outside` gets `"status": "SERVING"`:
  `docker exec ch57-outside grpcurl -plaintext -import-path /tmp -proto health.proto -authority grpc.shop.example <address>:80 grpc.health.v1.Health/Check`

## Exam tips

> **Exam tip:** Read status before anything else:
> `kubectl get gateway` (PROGRAMMED and ADDRESS), the listeners'
> `attachedRoutes`, and each Route's `Accepted` and `ResolvedRefs` with their
> reasons. `NotAllowedByListeners`, `RefNotPermitted`, and `BackendNotFound`
> each name their cause.

> **Exam tip:** Test a Route without DNS: `curl -H 'Host: shop.example'
> http://<gateway address>/`, or `curl --resolve shop.example:80:<address>
> http://shop.example/`.

> **Exam tip:** The Gateway API reference on gateway-api.sigs.k8s.io has a
> complete example for every match, filter, and Route type. Copy the closest
> one and change names; the field names are long and easy to misspell.

> **Exam tip:** A ReferenceGrant lives in the namespace of the target (the
> Service), never in the Route's namespace, and lists each Route kind it
> allows: an HTTPRoute grant does not cover a GRPCRoute.

## Common mistakes

- **A Route that names the wrong `parentRefs`.** Without a matching Gateway,
  the Route has no status at all for it; check `kubectl get gateway` names and
  namespaces.
- **The ReferenceGrant in the wrong namespace.** It must sit next to the
  Service it opens up.
- **Forgetting `allowedRoutes`.** By default a listener accepts Routes only
  from the Gateway's own namespace.
- **Expecting exact traffic shares from weights.** Weights are proportions of
  new requests, so small samples vary: 18 to 2 out of 20 is a 90/10 split.
- **Sending gRPC through an HTTPRoute.** Envoy then speaks HTTP/1.1 to the
  backend; use a GRPCRoute, which makes it use HTTP/2.
- **Deleting the Ingress before the Gateway works.** Run both, test the
  Gateway's address, move DNS, then delete.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` Which Gateway API resource does an application developer usually own?

- **A.** GatewayClass
- **B.** Gateway
- **C.** HTTPRoute
- **D.** The Service of type LoadBalancer the implementation creates

**2.** `CKNE` `kubectl get gateway` shows the Gateway `web` with `PROGRAMMED False` and no address. What do you check first?

- **A.** The HTTPRoutes attached to it
- **B.** The Gateway's status conditions and its GatewayClass: whether the class exists and is accepted, and whether the implementation could get an address (for Cilium, an LB-IPAM pool)
- **C.** The kube-proxy logs
- **D.** The Pods behind the Services the Routes name

**3.** `CKNE` An HTTPRoute in namespace `web` names the Service `api` in namespace `backend` as its backend. Its `ResolvedRefs` condition is `False` with reason `RefNotPermitted`. What fixes it?

- **A.** A ReferenceGrant in `web` that allows Services from `backend`
- **B.** A ReferenceGrant in `backend` that allows HTTPRoutes from `web` to refer to Services
- **C.** `allowedRoutes: {namespaces: {from: All}}` on the Gateway's listener
- **D.** A NetworkPolicy that allows traffic from `web` to `backend`

**4.** `CKNE` An HTTPRoute in namespace `team-a` names the Gateway `edge` in namespace `infra` as its parent. Its `Accepted` condition is `False`, reason `NotAllowedByListeners`. What fixes it?

- **A.** A ReferenceGrant in `infra`
- **B.** The Gateway owner allows Routes from `team-a` in the listener's `allowedRoutes` (for example `from: Selector` with a namespace label, or `from: All`)
- **C.** Moving the Route's backends to `infra`
- **D.** Setting `hostnames` on the Route

**5.** `CKNE` A rule has `backendRefs` `web-v1` with weight 90 and `web-v2` with weight 10. What happens?

- **A.** web-v1 handles the first 90 requests, then web-v2 the next 10
- **B.** About nine in ten requests go to web-v1 and one in ten to web-v2, chosen per request
- **C.** web-v2 only gets traffic when web-v1 is down
- **D.** The weights apply per client IP address

**6.** `CKNE` Requests to `shop.example/beta/cart` must reach `web-v2` as `/cart`. Which rule does that?

- **A.** A PathPrefix `/beta` match with a `RequestRedirect` filter to `/`
- **B.** A PathPrefix `/beta` match with a `URLRewrite` filter, `path: {type: ReplacePrefixMatch, replacePrefixMatch: /}`, and `backendRefs: web-v2`
- **C.** An Exact `/beta` match with `backendRefs: web-v2`
- **D.** A header match on `x-path: /beta`

**7.** `CKNE` A gateway answers a request with HTTP 404 and `server: envoy`. Which cause is the most likely?

- **A.** The backend Pod returned 404
- **B.** No Route's host names or matches fit the request (for example a wrong Host header), so the gateway has nowhere to send it
- **C.** The ReferenceGrant is missing
- **D.** The Gateway has no address

**8.** `CKNE` Why use a GRPCRoute instead of an HTTPRoute for a gRPC service?

- **A.** HTTPRoutes cannot carry TCP
- **B.** A GRPCRoute matches on gRPC service and method names, and makes the gateway speak HTTP/2 to the backend, which gRPC requires
- **C.** GRPCRoutes do not need a Gateway
- **D.** Only GRPCRoutes can use weights

**9.** `CKNE` Behind a Gateway, how can the application learn the client's IP address?

- **A.** From the TCP connection's source address
- **B.** From the `X-Forwarded-For` header the proxy adds
- **C.** From the Gateway's status
- **D.** It cannot

**10.** `CKNE` Which statement about moving from Ingress to the Gateway API is correct?

- **A.** Ingress annotations are copied unchanged into HTTPRoutes
- **B.** IngressClass maps to GatewayClass, Ingress host and path rules map to HTTPRoute hostnames and matches, and annotation features become Route filters, matches, and weights; tools such as ingress2gateway print a first draft to review
- **C.** The Gateway API needs the old Ingress controller to keep running
- **D.** Ingress objects are converted automatically by the API server

**11. (Task)** `CKNE` In namespace `shop`, create a Gateway `edge` (class `cilium`) with an HTTP listener on port 80 that accepts Routes from namespaces labelled `team=web`, and label the namespace `web` accordingly.

**12. (Task)** `CKNE` In namespace `web`, route `www.example` to the Service `site` (port 80) through the Gateway `edge` in namespace `shop`, and redirect `example.com` to `www.example` with a 301.

**13. (Task)** `CKNE` An HTTPRoute in namespace `web` sends traffic to the Service `payments` in namespace `pay`, and its `ResolvedRefs` is `False`. Allow exactly that, and nothing more.

<details>
<summary>Answers</summary>

**1. C.** The infrastructure provider defines GatewayClasses, the cluster operator creates Gateways with their listeners, and application developers write Routes that attach to a Gateway and name their own Services. Splitting the resources lets each role change its part without touching the others'.

**2. B.** `Programmed` is about the Gateway itself: a class nobody implements, a listener the implementation rejects, or no address available all show up in its conditions and messages. Routes and backends only matter once the Gateway is programmed.

**3. B.** The owner of the target namespace must agree to cross-namespace references, so the grant lives next to the Service: `from` the Route kind and namespace, `to` Services. `allowedRoutes` controls a different thing: which namespaces' Routes may attach to the Gateway.

**4. B.** By default a listener accepts Routes only from the Gateway's own namespace (`from: Same`). Attaching is the Gateway owner's decision, made in `allowedRoutes`; ReferenceGrants are for references to objects such as Services and Secrets in other namespaces.

**5. B.** Weights are proportions: the gateway picks a backend for each request at random according to them. A small sample varies (18 to 2 out of 20 in the walkthrough). This is how a canary release starts with a small share of real traffic.

**6. B.** `URLRewrite` changes the request before the gateway forwards it, so the backend sees `/cart`. A `RequestRedirect` would instead answer the client with a 3xx and a new location. An Exact match on `/beta` would not match `/beta/cart`.

**7. B.** Envoy answers 404 itself when no route matches the request's host and path. A refused cross-namespace backend gives 500, a backend without endpoints gives 503, and a Gateway without an address cannot be reached at all. Check the Host header and the Routes' `hostnames` first.

**8. B.** gRPC runs on HTTP/2. A GRPCRoute expresses matches in gRPC terms and tells the implementation to use HTTP/2 (h2c without TLS) towards the backend. Through an HTTPRoute, the walkthrough's gRPC call failed with a protocol error.

**9. B.** The gateway is a reverse proxy: the backend's connection comes from the proxy, not the client. Envoy adds the client's address to `X-Forwarded-For`, which the application (or its logging) reads.

**10. B.** The Gateway API covers in its own fields what Ingress controllers did with annotations. ingress2gateway translates the common cases for several providers, but its output needs review. Run both side by side until the Gateway is tested and DNS has moved.

**11.**

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: edge
  namespace: shop
spec:
  gatewayClassName: cilium
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: Selector
          selector:
            matchLabels:
              team: web
```

```bash
kubectl label namespace web team=web
kubectl -n shop get gateway edge
```

**12.**

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: site
  namespace: web
spec:
  parentRefs:
    - {name: edge, namespace: shop}
  hostnames: ["www.example"]
  rules:
    - backendRefs:
        - {name: site, port: 80}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: apex
  namespace: web
spec:
  parentRefs:
    - {name: edge, namespace: shop}
  hostnames: ["example.com"]
  rules:
    - filters:
        - type: RequestRedirect
          requestRedirect: {hostname: www.example, statusCode: 301}
```

The Routes attach across namespaces because the listener allows `web` (Question 11); the backend is in the Route's own namespace, so no ReferenceGrant is needed. Check both with `kubectl -n web get httproute -o yaml` (the `status.parents` conditions).

**13.**

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: web-routes-to-payments
  namespace: pay
spec:
  from:
    - {group: gateway.networking.k8s.io, kind: HTTPRoute, namespace: web}
  to:
    - {group: "", kind: Service, name: payments}
```

`name` in `to` narrows the grant to that one Service. Then `kubectl -n web get httproute <name> -o jsonpath='{.status.parents[*].conditions}'` shows `ResolvedRefs=True`.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Gateway API documentation: [gateway-api.sigs.k8s.io](https://gateway-api.sigs.k8s.io/), including the API reference, the HTTPRoute and GRPCRoute guides, and the ReferenceGrant page
- Kubernetes documentation: [Gateway API](https://kubernetes.io/docs/concepts/services-networking/gateway/)
- Kubernetes blog: [Ingress NGINX Retirement: What You Need to Know](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/) and [Announcing Ingress2Gateway 1.0](https://kubernetes.io/blog/2026/03/20/ingress2gateway-1-0-release/)
- Cilium documentation: [Gateway API Support](https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/)
