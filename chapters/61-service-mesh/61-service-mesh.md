# Chapter 61: Service mesh traffic management

> **Exams:** CKNE · supports D3 Advanced Traffic Management (Optimizing LLM Traffic; Implementing Cross Cluster Service Discovery and Load Balancing) and D4 Network Security and Policy (Implementing Node and Pod Level Encryption; Implementing Pod-level Authentication and Authorization)
> **Difficulty:** Advanced
> **Time:** ~60 min reading, ~50 min lab
> **Lab tier:** 1 (kind, profile `calico`, with Istio installed by the lab)
> **Prerequisites:** Chapter 44 (HTTP, mTLS), Chapter 55 (endpoints), Chapter 57 (Gateway API, Envoy); Chapter 36 for Istio's security side

## Learning objectives

After this chapter you can:

- Explain what a service mesh adds between Services, and the difference between Istio's sidecar mode and its ambient mode (ztunnel and waypoints)
- Put a namespace into the mesh in either mode, and see the proxy in the path
- Split traffic by weight between versions with a DestinationRule and a VirtualService
- Bound request time with timeouts, recover from failures with retries, and remove failing endpoints with outlier detection
- Read what a proxy was told to do: `istioctl proxy-config` for routes, clusters, and endpoints
- Apply the same layer 7 rules in ambient mode with a waypoint and an HTTPRoute

## Concepts

### Why a mesh

Chapter 53's Services spread connections over Pods and nothing more. Every
application then repeats the same code: retry a failed call, give up after a
deadline, stop calling an instance that keeps failing, send a share of
traffic to a new version, encrypt and authenticate every call. A **service
mesh** moves that work out of the applications into proxies that sit in the
path of every request between Services, configured from one place.

A mesh has two parts. The **data plane** is the proxies that carry the
traffic. The **control plane** tells them what to do: in Istio, `istiod`,
which watches Services, endpoints, and Istio's own resources, and sends each
proxy its configuration (routes, clusters, endpoints, certificates) over a
streaming API. Istio's layer 7 proxies are Envoy (Chapter 57).

The CKNE curriculum names no mesh competency of its own, but Istio's
documentation is among the pages allowed in the exam, and Chapters 62, 63, 66,
and 68 build on the mesh this chapter sets up.

### Two data planes: sidecar and ambient

Sidecar mode is Istio's original design. Each Pod gets a second
container, the **sidecar**: an Envoy proxy that intercepts all traffic in and
out of the Pod. Every hop is then two proxies, the caller's and the callee's,
and each Pod pays for its own proxy in memory and CPU. A namespace label
(`istio-injection=enabled`) makes Istio add the sidecar to new Pods; existing
Pods keep running without one until they are recreated.

**Ambient mode** splits the work in two layers:

- **ztunnel** (zero-trust tunnel), a DaemonSet with one small proxy per node,
  handles layer 4 for every Pod on its node: it encrypts and authenticates
  every connection with mTLS (Chapter 44), using the workloads' identities, and
  carries it to the destination node's ztunnel in **HBONE** (HTTP-Based Overlay
  Network Environment): mTLS-protected HTTP/2 tunnels on port 15008.
- A **waypoint** is an Envoy proxy for layer 7 rules (routing, retries,
  timeouts), deployed per namespace or per service account, only where those
  rules are needed. Traffic to a Service that uses a waypoint goes through it.

Pods need no change and no restart: the label
`istio.io/dataplane-mode=ambient` on a namespace is enough, and the Istio CNI
agent redirects the Pods' traffic to ztunnel. Waypoints are Gateway API
Gateways of class `istio-waypoint`; their rules are written as Gateway API
routes whose parent is a Service (the Gateway API calls this mesh use
**GAMMA**).

Every workload in the mesh has an identity in the **SPIFFE** (Secure
Production Identity Framework for Everyone) format,
`spiffe://<trust domain>/ns/<namespace>/sa/<service account>`, carried in its
mTLS certificate; Chapter 68 builds authorization on it.

### Istio's traffic resources

In sidecar mode, Istio's own APIs (`networking.istio.io/v1`) are the common
way to write traffic rules:

- A **DestinationRule** describes what happens after a destination is chosen:
  **subsets** (groups of a Service's endpoints by label, such as `version: v1`)
  and traffic policy: load balancing, connection limits, and outlier
  detection.
- A **VirtualService** describes how requests are routed: which host it
  applies to, matches (path, headers), route destinations with weights,
  timeouts, retries, fault injection.

The Gateway API's HTTPRoute (Chapter 57) can express weights and timeouts
too, and it is what ambient mode's waypoints use.

### Resilience: timeouts, retries, and outlier detection

Three settings protect callers from slow or broken callees:

- A **timeout** bounds how long the proxy waits for a response. After it, the
  caller gets `504 Gateway Timeout` instead of hanging. Without one, a slow
  dependency makes every caller slow.
- A **retry** sends a failed request again. Istio retries some failures by
  default (2 retries on connection failures and 503s); a VirtualService sets
  `attempts`, a `perTryTimeout`, and `retryOn` (which failures count: `5xx`,
  `gateway-error`, `connect-failure`, ...). Envoy sends each retry to a
  different endpoint where it can. Retries multiply load on a struggling
  service, so they belong only on idempotent requests and in small numbers.
- **Outlier detection** watches each endpoint's responses and ejects an
  endpoint that fails too often (say, 2 consecutive 5xx responses) from the
  load-balancing pool for a time (`baseEjectionTime`, longer each time it is
  ejected again). `maxEjectionPercent` keeps a floor of endpoints in use. This
  is Istio's form of **circuit breaking**: stop sending traffic to what is
  broken, instead of letting every caller find out on its own. Connection
  pool limits (`connectionPool`: maximum connections, pending requests) are
  the other form: past the limits, the proxy fails requests at once (a 503)
  instead of piling them onto an overloaded service.

> **Why this matters for Kubernetes:** a readiness probe (Chapter 55) removes
> an endpoint that says it is unhealthy. Outlier detection removes one that
> behaves unhealthily to real traffic, which a probe on `/` may never notice.

### Packet walk: a request through two sidecars

`client` calls `http://web/hostname` in sidecar mode. A VirtualService splits
`web` 80/20 between subsets v1 and v2, with a 1-second timeout.

```mermaid
sequenceDiagram
    participant C as curl in client
    participant SC as client's sidecar (Envoy)
    participant SW as web-v1's sidecar (Envoy)
    participant W as web-v1 container
    C->>SC: connect to web:80 (redirected inside the Pod to the sidecar)
    C->>SC: GET /hostname, Host: web
    Note over SC: route for web: weights 80/20, timeout 1s<br>pick subset v1, then an endpoint of v1
    SC->>SW: mTLS connection to web-v1's Pod address, GET /hostname
    Note over SW: terminate mTLS (the client's certificate carries its identity)
    SW->>W: GET /hostname on localhost:8080
    W->>SW: 200 web-v1-...
    SW->>SC: 200 over mTLS
    SC->>C: 200, with server: envoy
```

*Text description:* the client's connection never leaves its Pod directly:
the Pod's network rules redirect it to its own sidecar. That Envoy reads the
HTTP request, applies the route for `web` (pick a subset by weight, start the
1-second timer), picks an endpoint of the subset, and opens an mTLS connection
to it. The receiving Pod's sidecar terminates mTLS and passes the request to
the application on localhost. In ambient mode, the same request would go from
the client's node's ztunnel, through the waypoint for the route, to the
destination node's ztunnel, with no proxy inside either Pod.

## Guided walkthrough

The walkthrough needs the `calico` cluster (`make cluster`) and `istioctl`
at the version in `versions.env` (Chapter 36 shows how to install it). Step 1
installs Istio; the cleanup removes it again.

### Step 1: Install Istio

The ambient profile installs `istiod`, the Istio CNI agent, and ztunnel, and
serves sidecars as well. Waypoints need the Gateway API CRDs:

```bash
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.1/standard-install.yaml >/dev/null
istioctl install -y --set profile=ambient \
  --set values.pilot.resources.requests.cpu=50m --set values.pilot.resources.requests.memory=128Mi \
  --set values.global.proxy.resources.requests.cpu=10m --set values.global.proxy.resources.requests.memory=32Mi
kubectl -n istio-system get daemonsets,deployments
```

```text
✔ Istio core installed ⛵️
✔ Istiod installed 🧠
✔ CNI installed 🪢
✔ Ztunnel installed 🔒
✔ Installation complete
NAME                            DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR            AGE
daemonset.apps/istio-cni-node   3         3         3       3            3           kubernetes.io/os=linux   33s
daemonset.apps/ztunnel          3         3         3       3            3           kubernetes.io/os=linux   15s

NAME                     READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/istiod   1/1     1            1           33s
```

The resource requests keep the control plane small enough for the lab cluster.

### Step 2: Sidecars

[`manifests/sidecar.yaml`](manifests/sidecar.yaml) creates the namespace `demo`
with `istio-injection: enabled`: two versions of `web`, a Service `flaky`
with one good endpoint and one that breaks every response, and a client.

```bash
kubectl apply -f chapters/61-service-mesh/manifests/sidecar.yaml
kubectl -n demo get pods
kubectl -n demo get pod -l app=client -o jsonpath='init: {.items[0].spec.initContainers[*].name}  containers: {.items[0].spec.containers[*].name}'; echo
```

```text
NAME                          READY   STATUS    RESTARTS   AGE
client-78bd6fbb64-l5hts       2/2     Running   0          7s
flaky-bad-779bcfdfd7-kkbhw    2/2     Running   0          7s
flaky-good-5d6dbbb5fc-mkrvx   2/2     Running   0          7s
web-v1-9555b56dc-q4lv8        2/2     Running   0          8s
web-v2-65d95c97b6-zh7jj       2/2     Running   0          8s
init: istio-validation istio-proxy  containers: client
```

Every Pod is `2/2`: the application and `istio-proxy`, which Istio runs as a
native sidecar (an init container that keeps running). The proxy is now in the
path, and responses come back through Envoy:

```bash
kubectl -n demo exec deploy/client -c client -- curl -s -i http://web/hostname
for i in $(seq 10); do kubectl -n demo exec deploy/client -c client -- curl -s -o /dev/null -w '%{http_code}\n' http://flaky/hostname; done | sort | uniq -c
kubectl -n demo exec deploy/client -c client -- curl -s -o /dev/null -w '%{http_code} after %{time_total}s\n' 'http://web/shell?cmd=sleep%203'
```

```text
HTTP/1.1 200 OK
date: Sat, 28 Nov 2026 20:38:54 GMT
content-length: 22
content-type: text/plain; charset=utf-8
x-envoy-upstream-service-time: 12
server: envoy

web-v1-9555b56dc-q4lv8
      3 200
      7 502
200 after 3.021248s
```

Two problems to fix: most calls to `flaky` fail (502), and a slow request
(agnhost's `/shell` runs `sleep 3`) keeps the caller waiting three seconds.

### Step 3: Weighted routing and a timeout

[`manifests/web-routing.yaml`](manifests/web-routing.yaml) defines subsets v1
and v2 by the label `version`, and splits `web` 80/20 with a 1-second timeout:

```bash
kubectl apply -f chapters/61-service-mesh/manifests/web-routing.yaml
for i in $(seq 20); do kubectl -n demo exec deploy/client -c client -- curl -s http://web/hostname; echo; done | sort | uniq -c
kubectl -n demo exec deploy/client -c client -- curl -s -o /dev/null -w '%{http_code} after %{time_total}s\n' 'http://web/shell?cmd=sleep%203'
```

```text
     17 web-v1-9555b56dc-q4lv8
      3 web-v2-65d95c97b6-zh7jj
504 after 1.014573s
```

The proxy's configuration shows what `istiod` sent it: a cluster per subset,
and a route with weights and the timeout.

```bash
istioctl proxy-config cluster deploy/client -n demo --fqdn web.demo.svc.cluster.local
istioctl proxy-config routes deploy/client -n demo --name 80 -o json \
  | python3 -c 'import json,sys; [print(json.dumps(vh["routes"][0]["route"]["weightedClusters"]), vh["routes"][0]["route"]["timeout"]) for rc in json.load(sys.stdin) for vh in rc["virtualHosts"] if vh["name"].startswith("web.")]'
```

```text
SERVICE FQDN                   PORT     SUBSET     DIRECTION     TYPE     DESTINATION RULE
web.demo.svc.cluster.local     80       -          outbound      EDS      web.demo
web.demo.svc.cluster.local     80       v1         outbound      EDS      web.demo
web.demo.svc.cluster.local     80       v2         outbound      EDS      web.demo
{"clusters": [{"name": "outbound|80|v1|web.demo.svc.cluster.local", "weight": 80}, {"name": "outbound|80|v2|web.demo.svc.cluster.local", "weight": 20}]} 1s
```

### Step 4: Retries

[`manifests/flaky-retries.yaml`](manifests/flaky-retries.yaml) retries 5xx
responses up to three times:

```bash
kubectl apply -f chapters/61-service-mesh/manifests/flaky-retries.yaml
for i in $(seq 10); do kubectl -n demo exec deploy/client -c client -- curl -s -o /dev/null -w '%{http_code}\n' http://flaky/hostname; done | sort | uniq -c
```

```text
     10 200
```

Every call that hit the broken endpoint was retried on the good one; the
client never saw the failures. (The default retry policy did not help before:
it does not retry 502.)

### Step 5: Outlier detection

[`manifests/flaky-outlier.yaml`](manifests/flaky-outlier.yaml) ejects an
endpoint after one 5xx response, for 60 seconds. Look at the client's view of
`flaky`'s endpoints before and after a few calls:

```bash
kubectl apply -f chapters/61-service-mesh/manifests/flaky-outlier.yaml
istioctl proxy-config endpoint deploy/client -n demo --cluster 'outbound|80||flaky.demo.svc.cluster.local'
for i in $(seq 6); do kubectl -n demo exec deploy/client -c client -- curl -s -o /dev/null http://flaky/hostname; done
istioctl proxy-config endpoint deploy/client -n demo --cluster 'outbound|80||flaky.demo.svc.cluster.local'
kubectl -n demo get pods -l app=flaky -o wide | awk '{print $1, $6}'
```

```text
ENDPOINT                 STATUS      OUTLIER CHECK     CLUSTER
192.168.145.205:8080     HEALTHY     OK                outbound|80||flaky.demo.svc.cluster.local
192.168.29.142:8080      HEALTHY     OK                outbound|80||flaky.demo.svc.cluster.local
ENDPOINT                 STATUS      OUTLIER CHECK     CLUSTER
192.168.145.205:8080     HEALTHY     OK                outbound|80||flaky.demo.svc.cluster.local
192.168.29.142:8080      HEALTHY     FAILED            outbound|80||flaky.demo.svc.cluster.local
NAME IP
flaky-bad-779bcfdfd7-kkbhw 192.168.29.142
flaky-good-5d6dbbb5fc-mkrvx 192.168.145.205
```

The broken Pod is still ready to Kubernetes (`STATUS HEALTHY` reflects its
readiness), but the client's proxy has ejected it (`OUTLIER CHECK FAILED`) and
sends it no requests at all.

### Step 6: Ambient mode

[`manifests/ambient.yaml`](manifests/ambient.yaml) creates `demo-ambient`
with `istio.io/dataplane-mode: ambient`: the same `web` versions, a Service for
each version, and a client. No sidecars:

```bash
kubectl apply -f chapters/61-service-mesh/manifests/ambient.yaml
kubectl -n demo-ambient get pods
istioctl ztunnel-config workloads --workload-namespace demo-ambient
kubectl -n demo-ambient exec deploy/client -- curl -s http://web/hostname; echo
kubectl -n istio-system logs -l app=ztunnel --tail=200 | grep 'demo-ambient' | grep outbound | tail -1
```

```text
NAME                      READY   STATUS    RESTARTS   AGE
client-78bd6fbb64-jbvc5   1/1     Running   0          3s
web-v1-9555b56dc-z7fm7    1/1     Running   0          3s
web-v2-65d95c97b6-45cvg   1/1     Running   0          3s
NAMESPACE    POD NAME                ADDRESS         NODE          WAYPOINT PROTOCOL
demo-ambient client-78bd6fbb64-jbvc5 192.168.145.208 kbook-worker  None     HBONE
demo-ambient web-v1-9555b56dc-z7fm7  192.168.29.145  kbook-worker2 None     HBONE
demo-ambient web-v2-65d95c97b6-45cvg 192.168.29.146  kbook-worker2 None     HBONE
web-v1-9555b56dc-z7fm7
2026-11-28T20:39:41.948438Z	info	access	connection complete	src.addr=192.168.145.208:34954 src.workload="client-78bd6fbb64-jbvc5" src.namespace="demo-ambient" src.identity="spiffe://cluster.local/ns/demo-ambient/sa/default" src.cluster="Kubernetes" dst.addr=192.168.29.145:15008 dst.hbone_addr=192.168.29.145:8080 dst.service="web.demo-ambient.svc.cluster.local" dst.workload="web-v1-9555b56dc-z7fm7" dst.namespace="demo-ambient" dst.identity="spiffe://cluster.local/ns/demo-ambient/sa/default" dst.cluster="Kubernetes" direction="outbound" bytes_sent=75 bytes_recv=139 duration="9ms"
```

`1/1`: no sidecar. ztunnel carried the connection over HBONE (to port 15008
of the destination, for the application's port 8080), with both workloads'
SPIFFE identities in its access log. That is layer 4 only. For layer 7, add a
waypoint for the namespace, and the HTTPRoute from
[`manifests/ambient-route.yaml`](manifests/ambient-route.yaml), whose parent
is the Service `web`:

```bash
istioctl waypoint apply -n demo-ambient --enroll-namespace --wait
kubectl -n demo-ambient get gateway
kubectl apply -f chapters/61-service-mesh/manifests/ambient-route.yaml
kubectl -n demo-ambient get httproute web -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} {end}'; echo
for i in $(seq 40); do kubectl -n demo-ambient exec deploy/client -- curl -s http://web/hostname; echo; done | sort | uniq -c
kubectl -n demo-ambient exec deploy/client -- curl -s -o /dev/null -w '%{http_code} after %{time_total}s\n' 'http://web/shell?cmd=sleep%203'
kubectl -n demo-ambient exec deploy/client -- curl -s -i http://web/hostname | grep -iE '^(server|x-envoy)'
```

```text
✅ waypoint demo-ambient/waypoint applied
✅ waypoint demo-ambient/waypoint is ready!
✅ namespace demo-ambient labeled with "istio.io/use-waypoint: waypoint"
NAME       CLASS            ADDRESS       PROGRAMMED   AGE
waypoint   istio-waypoint   10.96.34.20   True         2s
Accepted=True ResolvedRefs=True ResolvedWaypoints=True
     31 web-v1-9555b56dc-z7fm7
      9 web-v2-65d95c97b6-45cvg
504 after 1.004164s
x-envoy-upstream-service-time: 6
server: istio-envoy
x-envoy-decorator-operation: demo-ambient~80~web.demo-ambient.svc.cluster.local:80/*
```

The waypoint (a Gateway of class `istio-waypoint`, and one Envoy Pod) now
applies the route: weights and the timeout, as the sidecars did, but in one
shared proxy for the namespace. Clean up, Istio included:

```bash
kubectl delete namespace demo demo-ambient
istioctl uninstall --purge -y
kubectl delete namespace istio-system
```

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `kubectl label namespace <ns> istio-injection=enabled` | sidecars for new Pods in the namespace |
| `kubectl label namespace <ns> istio.io/dataplane-mode=ambient` | ambient mode for the namespace, no restart |
| `istioctl waypoint apply -n <ns> --enroll-namespace` | a waypoint for layer 7 rules in the namespace |
| `istioctl proxy-config routes <pod> -n <ns>` | the routes a sidecar or waypoint was configured with (also `cluster`, `endpoint`) |
| `istioctl ztunnel-config workloads` | the workloads ztunnel handles, and their protocol |
| `istioctl analyze -n <ns>` | find mistakes in Istio resources |
| `curl -w '%{http_code} after %{time_total}s'` | see a timeout or a failure as it happens |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=61
```

The lab runs on the `calico` profile and needs `istioctl` at the version in
`versions.env`. `make lab` installs Istio (ambient profile, sidecars work too)
and the Gateway API CRDs if they are missing; `make teardown` removes them
again.

- In `ch61-shop`: `web-v1` and `web-v2` (labels `app: web` and `version: v1` or `v2`) behind the Service `web`; `flaky-good` and `flaky-bad` behind the Service `flaky` (`flaky-bad` breaks every response); and `client`. Nothing is in the mesh yet.
- In `ch61-amb`: `web` behind the Service `web`, and `client`.

Every container is named `main`. Test with
`kubectl -n ch61-shop exec deploy/client -c main -- curl -s http://web/hostname`;
`http://web/shell?cmd=sleep%203` answers after three seconds. Type `make check
CH=61` after each task. Solutions: `chapters/61-service-mesh/lab/solutions.md`.

### Task 1: Into the mesh

- `ch61-shop` has sidecar injection turned on
- All five Pods in `ch61-shop` run with an `istio-proxy` sidecar and are ready

### Task 2: A canary for web

- A DestinationRule `web` defines the subsets `v1` and `v2` of the host `web`, by the label `version`
- A VirtualService `web` for the host `web` sends 80% of requests to subset `v1` and 20% to `v2`

### Task 3: A deadline for web

- The VirtualService `web` gives every request a timeout of `1s`: a request that takes three seconds gets `504` after about a second

### Task 4: Retries for flaky

- A VirtualService `flaky` retries requests that fail with a 5xx response, up to `3` attempts
- Ten requests in a row from `client` to `http://flaky/hostname` all get `200`

### Task 5: Eject the broken endpoint

- A DestinationRule `flaky` ejects an endpoint after `2` consecutive 5xx errors, for `60s`
- After a few requests, `client`'s proxy has ejected the `flaky-bad` endpoint

### Task 6: Ambient, with a deadline

- `ch61-amb` runs in ambient mode, and its traffic uses a waypoint named `waypoint` (a Gateway of class `istio-waypoint`) that is programmed
- An HTTPRoute `web` in `ch61-amb`, whose parent is the Service `web`, gives requests a timeout of `1s` and sends them to the Service `web`
- `client` in `ch61-amb` gets `200` from `web`, and `504` after about a second for a three-second request

## Exam tips

> **Exam tip:** After labelling a namespace for injection, restart its
> Deployments (`kubectl rollout restart deployment -n <ns>`). Injection
> happens when a Pod is created; existing Pods never get a sidecar.

> **Exam tip:** Run `istioctl analyze -n <ns>` after writing Istio resources.
> A VirtualService that names a subset no DestinationRule defines fails
> silently in traffic but loudly in `analyze`.

> **Exam tip:** Check a rule where it runs, not where it is written:
> `istioctl proxy-config routes <client pod>` shows the weights, timeouts, and
> retries the caller's proxy really has.

> **Exam tip:** In ambient mode, layer 7 rules need a waypoint. Without one,
> an HTTPRoute for a Service is accepted but nothing applies it.

## Common mistakes

- **Labelling the namespace and expecting running Pods to change.** Sidecars
  arrive with new Pods; ambient mode applies at once.
- **A VirtualService with subsets but no DestinationRule.** The subsets do not
  exist, and requests fail.
- **Retries without a timeout.** Each attempt may hang as long as the first;
  combine `retries` with a route `timeout` or `perTryTimeout`.
- **Retrying everything.** Retries on non-idempotent requests (payments) can
  run them twice; keep `attempts` small.
- **`maxEjectionPercent: 100` on a small service.** If every endpoint
  misbehaves at once, all are ejected and nothing serves.
- **Expecting outlier detection to show in `kubectl`.** Kubernetes still sees
  the Pod as ready; only the proxies know it is ejected.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` What does a service mesh add that a Kubernetes Service alone does not?

- **A.** Proxies in the path of every request between workloads, configured centrally, that handle retries, timeouts, traffic splitting, and mTLS
- **B.** Pod IP addresses that are routable outside the cluster
- **C.** DNS names for Services
- **D.** A load balancer address for every Service

**2.** `CKNE` You label a namespace `istio-injection=enabled`. Its running Pods still show `1/1`. Why?

- **A.** Injection needs the ambient profile
- **B.** The label must be on each Pod, not the namespace
- **C.** Sidecars are added when a Pod is created; existing Pods get one only when they are recreated, for example by `kubectl rollout restart deployment`
- **D.** istiod has to be restarted to see the label

**3.** `CKNE` In Istio's ambient mode, which component handles mTLS and layer 4 for every Pod on a node?

- **A.** A sidecar in each Pod
- **B.** The waypoint proxy
- **C.** kube-proxy
- **D.** ztunnel, a DaemonSet with one proxy per node

**4.** `CKNE` In ambient mode, an HTTPRoute with a Service as its parent sets a timeout, but requests are never cut off. `istioctl ztunnel-config workloads` shows `WAYPOINT None` for the Service's Pods. What is missing?

- **A.** A DestinationRule for the Service
- **B.** A waypoint that the namespace (or Service) uses: ztunnel only does layer 4, and layer 7 rules run in a waypoint
- **C.** Sidecar injection
- **D.** A Gateway of class `istio` in front of the namespace

**5.** `CKNE` A VirtualService routes 10% of traffic to `subset: v2`, but there is no DestinationRule for the host. What happens?

- **A.** Istio sends all traffic to v1
- **B.** Istio creates the subset from the Pod labels automatically
- **C.** The subset is undefined, so requests routed to it fail; `istioctl analyze` reports the missing subset
- **D.** The VirtualService is rejected by the API server

**6.** `CKNE` Which field makes a caller get `504` after one second instead of waiting for a slow service?

- **A.** `timeout: 1s` on the VirtualService's http route (or `timeouts.request: 1s` on an HTTPRoute rule)
- **B.** `retries.perTryTimeout: 1s` alone
- **C.** `outlierDetection.interval: 1s`
- **D.** `terminationGracePeriodSeconds: 1`

**7.** `CKNE` With Istio's default retry policy, a service with one broken endpoint returns many `502` responses to its callers. Why are they not retried?

- **A.** Istio has no retries unless a VirtualService defines them
- **B.** Retries only work in ambient mode
- **C.** `502` responses come from the application, which Envoy never retries
- **D.** The default policy retries connection failures and `503`, not every 5xx; a VirtualService with `retryOn: 5xx` (or `gateway-error`) covers `502`

**8.** `CKNE` Why should retries be few and limited to idempotent requests?

- **A.** Envoy can only retry GET requests
- **B.** Each retry adds load to a service that may already be struggling, and a retried non-idempotent request (a payment) may run twice
- **C.** Retries disable mTLS
- **D.** Retries reset outlier detection

**9.** `CKNE` A DestinationRule has `outlierDetection: {consecutive5xxErrors: 2, baseEjectionTime: 60s}`. One Pod returns 5xx for every request but passes its readiness probe. What happens?

- **A.** Callers' proxies eject the endpoint after two consecutive 5xx responses and stop sending it requests for 60 seconds, longer if it is ejected again; Kubernetes still lists it as ready
- **B.** Kubernetes removes the Pod from the EndpointSlice
- **C.** The Pod is restarted
- **D.** Nothing, until the readiness probe fails

**10.** `CKNE` Which command shows the weights and timeout that a client Pod's sidecar actually uses for the Service `web`?

- **A.** `kubectl get virtualservice web -o yaml`
- **B.** `kubectl describe service web`
- **C.** `istioctl proxy-config routes <client pod> -n <ns>`
- **D.** `istioctl ztunnel-config workloads`

**11.** `CKNE` ztunnel's access log shows `src.identity="spiffe://cluster.local/ns/shop/sa/client"`. What is this?

- **A.** The client Pod's IP address in URL form
- **B.** The DNS name of the client Service
- **C.** The Kubernetes API server's address
- **D.** The workload's SPIFFE identity, from its mTLS certificate: trust domain, namespace, and service account

**12. (Task)** `CKNE` In namespace `shop`, whose Pods have sidecars, send 90% of the requests for the Service `api` to the Pods labelled `version: v1` and 10% to those labelled `version: v2`.

**13. (Task)** `CKNE` Calls to the Service `inventory` in namespace `shop` sometimes hang for many seconds, and one replica fails often. Give each request at most 2 seconds, retry failed (5xx) requests twice, and stop calling a replica for 30 seconds after 3 consecutive 5xx errors.

**14. (Task)** `CKNE` Put namespace `orders` into Istio's ambient mesh, and give requests to its Service `orders` a 2-second timeout.

<details>
<summary>Answers</summary>

**1. A.** A Service spreads connections over endpoints and nothing more. A mesh puts proxies (sidecars, or ztunnel and waypoints) in the path and a control plane (`istiod`) that configures them, so resilience, routing, and encryption move out of the application code. DNS names and load balancer addresses come from Kubernetes itself.

**2. C.** The injection webhook changes Pods at creation time. Restart the Deployments and the new Pods come up `2/2` with `istio-proxy`. Ambient mode is different: its label takes effect on running Pods without a restart.

**3. D.** ztunnel encrypts and authenticates connections with the workloads' identities and carries them in HBONE tunnels (port 15008). Waypoints are optional Envoy proxies for layer 7 rules; ambient Pods have no sidecar.

**4. B.** Create one with `istioctl waypoint apply -n <ns> --enroll-namespace`, which deploys a Gateway of class `istio-waypoint` and labels the namespace `istio.io/use-waypoint`. Then the route's status shows `ResolvedWaypoints=True` and the waypoint enforces the timeout.

**5. C.** Subsets are defined only in a DestinationRule (`subsets: [{name: v2, labels: {version: v2}}]`). The VirtualService is valid YAML, so the API server accepts it; the problem shows in traffic and in `istioctl analyze`.

**6. A.** The route timeout bounds the whole request, retries included; Envoy answers `504 Gateway Timeout` when it expires. `perTryTimeout` bounds each attempt of a retry, and the outlier detection interval is how often endpoints are analysed.

**7. D.** Istio retries twice by default, on connection failures and `503`. For other errors, set `retries: {attempts: 3, retryOn: 5xx}` on the route; Envoy then sends each retry to a different endpoint where it can.

**8. B.** A burst of failures with 3 retries per request can quadruple the traffic to a sick service, and a request that changed state before failing would change it again. Combine a small `attempts` with a timeout.

**9. A.** Outlier detection runs in each caller's proxy and judges endpoints by real responses. `istioctl proxy-config endpoint` shows the ejected endpoint as `OUTLIER CHECK FAILED`; `kubectl` does not know.

**10. C.** The VirtualService is what you asked for; `proxy-config routes` (with `-o json` for details) shows what `istiod` sent the proxy: weighted clusters such as `outbound|80|v1|web...` and the timeout. `proxy-config cluster` and `proxy-config endpoint` show the subsets and their endpoints.

**11. D.** Every mesh workload gets a certificate whose identity has the form `spiffe://<trust domain>/ns/<namespace>/sa/<service account>`. Authorization policies (Chapter 68) are written in terms of it, not of IP addresses.

**12.**

```yaml
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: api
  namespace: shop
spec:
  host: api
  subsets:
    - name: v1
      labels: {version: v1}
    - name: v2
      labels: {version: v2}
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: api
  namespace: shop
spec:
  hosts: [api]
  http:
    - route:
        - destination: {host: api, subset: v1}
          weight: 90
        - destination: {host: api, subset: v2}
          weight: 10
```

Check what a caller's proxy received: `istioctl proxy-config routes deploy/<client> -n shop -o json` lists the two weighted clusters.

**13.**

```yaml
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: inventory
  namespace: shop
spec:
  hosts: [inventory]
  http:
    - timeout: 2s
      retries:
        attempts: 2
        perTryTimeout: 1s
        retryOn: 5xx
      route:
        - destination: {host: inventory}
---
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: inventory
  namespace: shop
spec:
  host: inventory
  trafficPolicy:
    outlierDetection:
      consecutive5xxErrors: 3
      interval: 5s
      baseEjectionTime: 30s
```

The route timeout bounds the request including its retries, so `perTryTimeout` (here 1s) keeps a hanging attempt from using up all of it.

**14.**

```bash
kubectl label namespace orders istio.io/dataplane-mode=ambient
istioctl waypoint apply -n orders --enroll-namespace --wait
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: orders
  namespace: orders
spec:
  parentRefs:
    - group: ""
      kind: Service
      name: orders
      port: 80
  rules:
    - timeouts:
        request: 2s
      backendRefs:
        - name: orders
          port: 80
EOF
kubectl -n orders get httproute orders -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} {end}'; echo
```

No restart is needed. The ambient label gives the Pods ztunnel (layer 4, mTLS); the waypoint applies the layer 7 timeout, and the route reports `ResolvedWaypoints=True`.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Istio documentation: [Traffic Management](https://istio.io/latest/docs/concepts/traffic-management/), and the reference pages for [VirtualService](https://istio.io/latest/docs/reference/config/networking/virtual-service/) and [DestinationRule](https://istio.io/latest/docs/reference/config/networking/destination-rule/)
- Istio documentation: [Ambient mode overview](https://istio.io/latest/docs/ambient/overview/) and [Use a waypoint proxy](https://istio.io/latest/docs/ambient/usage/waypoint/)
- Gateway API documentation: [Service mesh (GAMMA)](https://gateway-api.sigs.k8s.io/mesh/)
- Envoy documentation: [Outlier detection](https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/upstream/outlier)
