# Chapter 55: Pod endpoint availability

> **Exams:** CKNE · D2 Service Networking and DNS (Configuring Pod Endpoint Availability)
> **Difficulty:** Intermediate
> **Time:** ~50 min reading, ~45 min lab
> **Lab tier:** 1 (kind, profile `cilium`)
> **Prerequisites:** Chapter 10 (probes), Chapter 53 (L4 Services), Chapter 54 (kube-proxy and Cilium)

## Learning objectives

After this chapter you can:

- Read an EndpointSlice and explain its `ready`, `serving`, and `terminating` conditions
- Use readiness probes to control which Pods receive traffic, and find out why a Pod is not ready
- Publish Pods that are not ready yet with `publishNotReadyAddresses`
- Shut Pods down without dropping requests: preStop hooks and grace periods
- Choose between `externalTrafficPolicy` and `internalTrafficPolicy` `Cluster` and `Local`, and explain the source address and health check consequences
- Prefer nearby endpoints with `trafficDistribution`, and know which component has to honor it

## Concepts

### From Pods to endpoints

Chapter 53 showed that a Service sends traffic to its endpoints: the
addresses and ports of the Pods its selector matches. The EndpointSlice
controller in the control plane keeps that list. For every Pod it records more
than the address:

- `nodeName`, and `zone` when the node has a zone label
- `targetRef`, the Pod the endpoint belongs to
- three **endpoint conditions**:
  - `serving`: the Pod passes its readiness checks
  - `terminating`: the Pod is shutting down
  - `ready`: `serving` and not `terminating`. Only ready endpoints get new connections.

kube-proxy and CNI plugins read EndpointSlices. The older Endpoints object
(`kubectl get endpoints`) still exists, but the v1 Endpoints API is deprecated
since Kubernetes v1.33, and it lists only ready addresses. An EndpointSlice
holds up to 100 endpoints; a large Service has several slices, all labelled
`kubernetes.io/service-name=<service>`.

Everything in this chapter changes what the endpoint list contains, or how a
proxy chooses from it.

### Readiness decides who gets traffic

A **readiness probe** is the kubelet's regular check of whether a container
can serve: an HTTP request, a TCP connection, a gRPC health check, or a
command (Chapter 10). Its result sets the Pod's `Ready` condition, and through
it the endpoint's `serving` condition. A Pod that fails the probe keeps
running; it only leaves the rotation, and returns when the probe passes again.
That is the difference from a liveness probe, whose failure restarts the
container.

A Pod without a readiness probe counts as ready as soon as its containers
start, whether or not the application inside can answer yet. A probe that
checks the wrong port or path has the opposite effect: the Pod never becomes
ready, and the Service has no endpoints to send to. The kubelet records every
failure as an `Unhealthy` event with the reason.

### Publishing Pods that are not ready

Some applications need each other before they can be ready. A database
cluster, for example, may report ready only once it has found a quorum of its
peers, and it finds them through the DNS names of a headless Service
(Chapter 53). A headless Service publishes only ready Pods, so nobody finds
anybody, and nobody becomes ready.

`publishNotReadyAddresses: true` on the Service breaks the circle. The
EndpointSlice controller then marks every endpoint `ready`, whatever its
readiness probe says, so CoreDNS publishes all of them, including the
per-Pod names such as `db-0.db`. Use it only on Services meant for the peers
themselves; a Service for clients should keep sending them to ready Pods only.

### Graceful termination

Deleting a Pod starts two things at once. The kubelet on the Pod's node begins
to stop its containers, and the endpoint change travels from the API server to
the kube-proxy or CNI agent on every node. These take different amounts of
time. If the application exits before every node has stopped sending it
traffic, the last new connections hit a closed port.

While a Pod shuts down, its endpoint is `terminating: true` and `ready: false`,
and `serving` keeps following its readiness probe. Proxies send new
connections only to ready endpoints; only if every endpoint is terminating do
they fall back to the ones still serving. Two Pod settings close the gap:

- A **preStop hook** runs in the container before it gets the termination
  signal (SIGTERM). A short sleep (`lifecycle.preStop.sleep.seconds`, no shell
  needed) keeps the application serving while the endpoint change spreads.
- `terminationGracePeriodSeconds` (default 30) is the total time the kubelet
  waits, hook included, before it kills the container. It must cover the hook
  and the application's own shutdown.

Together they make **graceful termination**: no request is refused during a
rollout, a scale-down, or a node drain.

### Traffic policies: Cluster or Local

By default, a node that receives a Service connection may forward it to an
endpoint on any node. Two **traffic policy** fields restrict that:

- `externalTrafficPolicy` applies to traffic from outside the cluster that
  arrives on a NodePort, a LoadBalancer address, or an external IP.
- `internalTrafficPolicy` applies to traffic to the ClusterIP from inside the
  cluster.

Both are `Cluster` by default: every endpoint is a candidate.

With `externalTrafficPolicy: Local`, a node forwards only to endpoints on
itself. That has two consequences:

- The client's address survives. With `Cluster`, a node that forwards a
  connection to a Pod on another node must masquerade it (Chapter 41), so the
  reply comes back through it. The Pod then sees a node-side address instead
  of the client. With `Local` there is no second hop, so no SNAT, and the Pod
  sees the real client address: what logs, rate limits, and allow lists need.
- Nodes without a local endpoint drop the traffic. For a LoadBalancer
  Service, Kubernetes therefore allocates a **health check node port**
  (`spec.healthCheckNodePort`). kube-proxy answers on it on every node: HTTP
  200 where there is a local endpoint, 503 where there is none. The cloud
  load balancer checks that port and sends traffic only to nodes that answer
  200. Load is then spread per node, not per Pod: a node with one Pod gets as
  much as a node with three.

`internalTrafficPolicy: Local` keeps in-cluster traffic on the client's own
node. It suits node agents, such as a log or metrics collector that runs as a
DaemonSet: every Pod talks to the agent next to it. It is strict: when the
node has no endpoint, the connection fails instead of going elsewhere.

### Traffic distribution: a preference, not a rule

`trafficDistribution` expresses a softer wish: use nearby endpoints when there
are any, and the others otherwise. On Kubernetes v1.37 it takes two values:

- `PreferSameZone`: prefer endpoints in the client's **zone**, a failure domain
  such as one data center of a cloud region. Nodes carry their zone in the
  label `topology.kubernetes.io/zone`. (`PreferClose` is the older name of
  this value and is deprecated.)
- `PreferSameNode`: prefer an endpoint on the client's own node, then fall back
  to the same zone.

Staying in a zone saves the latency and the cross-zone data charges of cloud
providers. The mechanism is **topology hints**: the EndpointSlice controller
writes `hints.forZones` (and, for `PreferSameNode`, `hints.forNodes`) on each
endpoint, and a proxy that honors them filters the endpoints by its own node
and zone. kube-proxy does. Other implementations decide for themselves:
Cilium honors hints only when its `loadBalancer.serviceTopology` option is on.
The older annotation `service.kubernetes.io/topology-mode: Auto` (topology
aware routing) uses the same hints, but the controller sets them only when the
endpoints are spread in proportion to the nodes in each zone.

> **Why this matters for Kubernetes:** a Service field only states an intent;
> the component that implements Services decides what happens. On the lab
> cluster, kube-proxy handles traffic from nodes and from outside, and Cilium
> handles traffic from Pods (Chapter 54), so the same Service can behave
> differently depending on where a connection starts.

### Packet walk: externalTrafficPolicy Cluster and Local

A client outside the cluster (`172.18.0.5`) connects to NodePort 30055 on
`kbook-worker` (`172.18.0.2`). The Service `web-np` has one endpoint on
`kbook-worker` and others on the other nodes.

```mermaid
sequenceDiagram
    participant V as client (172.18.0.5)
    participant N as kbook-worker (172.18.0.2), kube-proxy rules
    participant R as web Pod on another node
    participant L as web Pod on kbook-worker
    V->>N: SYN 172.18.0.5 → 172.18.0.2:30055
    alt externalTrafficPolicy: Cluster
        Note over N: KUBE-NODEPORTS: pick any endpoint<br>DNAT to it, and masquerade (SNAT) to the node's address
        N->>R: SYN 10.244.1.93 → Pod:8080 (the Pod never sees 172.18.0.5)
        R->>N: SYN-ACK back to 10.244.1.93
    else externalTrafficPolicy: Local
        Note over N: only local endpoints: DNAT to the Pod on this node<br>no SNAT
        N->>L: SYN 172.18.0.5 → Pod:8080 (the Pod sees the client)
        L->>N: SYN-ACK to 172.18.0.5, through its node
    end
    Note over N: conntrack reverses the NAT
    N->>V: SYN-ACK 172.18.0.2:30055 → 172.18.0.5
```

*Text description:* the client sends its SYN to the node's address and the
node port. With `Cluster`, the node may choose an endpoint on another node; to
get the reply back, it rewrites the source to its own address on the Pod
network (`10.244.1.93`) as well as the destination, so the Pod sees the node,
not the client. With `Local`, the node chooses only among its own Pods and
rewrites only the destination; the Pod sees `172.18.0.5`, and its reply goes
back through its own node, where conntrack reverses the translation. A node
with no local endpoint would drop the SYN.

## Guided walkthrough

The walkthrough runs in the namespace `demo` on the `cilium` cluster (`make
cluster PROFILE=cilium`, or any lab that uses it). Your Pod names and
addresses differ from the ones shown.

### Step 1: Endpoints and their conditions

[`manifests/web.yaml`](manifests/web.yaml) starts three test servers, one per
node (the control plane included), behind the Service `web`, and a netshoot
Pod `client` on `kbook-worker`:

```bash
kubectl apply -f chapters/55-endpoint-availability/manifests/web.yaml
kubectl -n demo rollout status deployment web
kubectl -n demo get pods -o wide
kubectl -n demo get endpointslices -l kubernetes.io/service-name=web
kubectl -n demo get endpointslices -l kubernetes.io/service-name=web -o yaml | sed -n '/^  endpoints:/,/^  kind:/p' | head -14
```

```text
NAME                   READY   STATUS    RESTARTS   AGE   IP             NODE                  NOMINATED NODE   READINESS GATES
client                 1/1     Running   0          3s    10.244.1.127   kbook-worker          <none>           <none>
web-796484868c-dfjdk   1/1     Running   0          3s    10.244.1.214   kbook-worker          <none>           <none>
web-796484868c-l7wxq   1/1     Running   0          3s    10.244.2.111   kbook-worker2         <none>           <none>
web-796484868c-q8hh7   1/1     Running   0          3s    10.244.0.106   kbook-control-plane   <none>           <none>

NAME        ADDRESSTYPE   PORTS   ENDPOINTS                                AGE
web-n4js4   IPv4          8080    10.244.2.111,10.244.0.106,10.244.1.214   3s

  endpoints:
  - addresses:
    - 10.244.2.111
    conditions:
      ready: true
      serving: true
      terminating: false
    nodeName: kbook-worker2
    targetRef:
      kind: Pod
      name: web-796484868c-l7wxq
      namespace: demo
      uid: 87081f91-5f99-4000-84c5-003d2f02a972
  - addresses:
```

The older API still answers, with a warning:

```bash
kubectl -n demo get endpoints web
```

```text
Warning: v1 Endpoints is deprecated in v1.33+; use discovery.k8s.io/v1 EndpointSlice
NAME   ENDPOINTS                                               AGE
web    10.244.0.106:8080,10.244.1.214:8080,10.244.2.111:8080   3s
```

### Step 2: A Pod that is not ready

[`manifests/not-ready.yaml`](manifests/not-ready.yaml) starts a Pod whose
readiness probe checks port 9999, where nothing listens, behind two headless
Services: `nr`, and `nr-pub` with `publishNotReadyAddresses: true`.

```bash
kubectl apply -f chapters/55-endpoint-availability/manifests/not-ready.yaml
kubectl -n demo get pod notready
kubectl -n demo get events --field-selector involvedObject.name=notready,reason=Unhealthy
```

```text
NAME       READY   STATUS    RESTARTS   AGE
notready   0/1     Running   0          11s
LAST SEEN   TYPE      REASON      OBJECT         MESSAGE
1s          Warning   Unhealthy   pod/notready   Readiness probe failed: Get "http://10.244.2.179:9999/": dial tcp 10.244.2.179:9999: connect: connection refused
```

Running, but `0/1` ready, and the event names the cause. Compare the two
Services' endpoints and DNS answers:

```bash
for s in nr nr-pub; do
  kubectl -n demo get endpointslices -l kubernetes.io/service-name=$s -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]} {.conditions}{"\n"}{end}'
done
kubectl -n demo exec client -- dig +short nr.demo.svc.cluster.local
kubectl -n demo exec client -- dig +short nr-pub.demo.svc.cluster.local
```

```text
10.244.2.179 {"ready":false,"serving":false,"terminating":false}
10.244.2.179 {"ready":true,"serving":false,"terminating":false}
10.244.2.179
```

The same Pod, twice: under `nr` it is not ready and DNS returns nothing; under
`nr-pub` it is marked ready, though not serving, and DNS returns it.

### Step 3: Graceful termination

[`manifests/slow.yaml`](manifests/slow.yaml) runs two servers with a 30-second
preStop sleep and a 60-second grace period. Delete one without waiting, and
look at once:

```bash
kubectl apply -f chapters/55-endpoint-availability/manifests/slow.yaml
kubectl -n demo rollout status deployment slow
kubectl -n demo delete pod slow-7d64c94cd4-4df56 --wait=false
kubectl -n demo get pods -l app=slow
kubectl -n demo get endpointslices -l kubernetes.io/service-name=slow -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name} {.conditions}{"\n"}{end}'
for i in 1 2 3 4 5 6; do kubectl -n demo exec client -- curl -s http://slow/hostname; echo; done | sort | uniq -c
```

```text
NAME                    READY   STATUS        RESTARTS   AGE
slow-7d64c94cd4-4df56   1/1     Terminating   0          7s
slow-7d64c94cd4-4j5bw   1/1     Running       0          4s
slow-7d64c94cd4-b4ltd   1/1     Running       0          7s
slow-7d64c94cd4-b4ltd {"ready":true,"serving":true,"terminating":false}
slow-7d64c94cd4-4df56 {"ready":false,"serving":true,"terminating":true}
slow-7d64c94cd4-4j5bw {"ready":true,"serving":true,"terminating":false}
      2 slow-7d64c94cd4-4j5bw
      4 slow-7d64c94cd4-b4ltd
```

The deleted Pod still runs and still serves (`serving: true`), but it is
`terminating`, so no new request goes to it; the Deployment's replacement has
already taken its place. For 30 seconds it can finish what it was doing,
while every node learns that it is leaving.

### Step 4: externalTrafficPolicy

[`manifests/web-np.yaml`](manifests/web-np.yaml) puts `web` on NodePort 30055.
A netshoot container on the kind network plays the outside client, and
agnhost's `/clientip` answers with the address it sees:

```bash
kubectl apply -f chapters/55-endpoint-availability/manifests/web-np.yaml
docker run -d --name ch55-visitor --network kind nicolaka/netshoot:v0.14 sleep infinity >/dev/null
docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' ch55-visitor
kubectl get nodes -o custom-columns=NAME:.metadata.name,IP:.status.addresses[0].address
for ip in 172.18.0.2 172.18.0.3 172.18.0.4; do docker exec ch55-visitor curl -s --max-time 3 http://$ip:30055/clientip; echo; done
```

```text
172.18.0.5
NAME                  IP
kbook-control-plane   172.18.0.3
kbook-worker          172.18.0.2
kbook-worker2         172.18.0.4
10.244.1.93:51160
10.244.0.177:27489
10.244.2.115:37892
```

The visitor is `172.18.0.5`, but `web` never sees that address: each node
masqueraded the connection to its own address on the Pod network. Switch to
`Local`, give kube-proxy a few seconds, and ask again:

```bash
kubectl -n demo patch service web-np -p '{"spec":{"externalTrafficPolicy":"Local"}}'
for ip in 172.18.0.2 172.18.0.3 172.18.0.4; do docker exec ch55-visitor curl -s --max-time 3 http://$ip:30055/clientip; echo; done
```

```text
172.18.0.5:45128
172.18.0.5:51578
172.18.0.5:53754
```

Every node has a `web` Pod, so every node answers, and `web` sees the real
client. Now leave a single Pod:

```bash
kubectl -n demo scale deployment web --replicas=1
kubectl -n demo get pods -l app=web -o wide
for ip in 172.18.0.2 172.18.0.3 172.18.0.4; do docker exec ch55-visitor curl -s --max-time 3 http://$ip:30055/clientip; echo " (exit $?)"; done
```

```text
NAME                   READY   STATUS    RESTARTS   AGE   IP             NODE                  NOMINATED NODE   READINESS GATES
web-796484868c-q8hh7   1/1     Running   0          31s   10.244.0.106   kbook-control-plane   <none>           <none>
 (exit 28)
172.18.0.5:56378 (exit 0)
 (exit 28)
```

Only the control plane node (`172.18.0.3`) answers; the others drop the SYN,
and curl times out (exit 28). A load balancer must know that. Make the
Service a LoadBalancer and ask each node's health check port:

```bash
kubectl -n demo patch service web-np -p '{"spec":{"type":"LoadBalancer"}}'
kubectl -n demo get service web-np -o jsonpath='{.spec.healthCheckNodePort}'; echo
for ip in 172.18.0.2 172.18.0.3 172.18.0.4; do docker exec ch55-visitor curl -s -o /dev/null -w "$ip %{http_code}\n" http://$ip:30977/; done
docker exec ch55-visitor curl -s http://172.18.0.3:30977/
```

```text
30977
172.18.0.2 503
172.18.0.3 200
172.18.0.4 503
{
	"service": {
		"namespace": "demo",
		"name": "web-np"
	},
	"localEndpoints": 1,
	"serviceProxyHealthy": true
}
```

Use your own health check port. Scale `web` back to three replicas before the
next step: `kubectl -n demo scale deployment web --replicas=3`.

### Step 5: internalTrafficPolicy

```bash
kubectl -n demo patch service web -p '{"spec":{"internalTrafficPolicy":"Local"}}'
for i in 1 2 3 4 5 6; do kubectl -n demo exec client -- curl -s http://web/hostname; echo; done | sort | uniq -c
kubectl -n demo patch service web -p '{"spec":{"internalTrafficPolicy":"Cluster"}}'
```

```text
      6 web-796484868c-mhs4v
```

All six requests from `client` went to the `web` Pod on its own node,
`kbook-worker`. Cilium translated them (Chapter 54), and it honors this
policy. Set it back to `Cluster` for the next step.

### Step 6: trafficDistribution

```bash
kubectl -n demo patch service web -p '{"spec":{"trafficDistribution":"PreferSameNode"}}'
kubectl -n demo get endpointslices -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name} {.nodeName} {.hints}{"\n"}{end}'
```

```text
web-796484868c-q8hh7 kbook-control-plane {"forNodes":[{"name":"kbook-control-plane"}]}
web-796484868c-svls4 kbook-worker2 {"forNodes":[{"name":"kbook-worker2"}]}
web-796484868c-mhs4v kbook-worker {"forNodes":[{"name":"kbook-worker"}]}
```

Each endpoint now carries a hint for its own node. Send six requests from the
node `kbook-worker` itself (kube-proxy's rules), then six from `client` on the
same node (Cilium):

```bash
kubectl -n demo get service web -o jsonpath='{.spec.clusterIP}'; echo
for i in 1 2 3 4 5 6; do docker exec kbook-worker curl -s http://10.96.86.113/hostname; echo; done | sort | uniq -c
for i in 1 2 3 4 5 6; do kubectl -n demo exec client -- curl -s http://web/hostname; echo; done | sort | uniq -c
kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.enable-service-topology}'; echo
```

```text
10.96.86.113
      6 web-796484868c-mhs4v
      1 web-796484868c-mhs4v
      4 web-796484868c-q8hh7
      1 web-796484868c-svls4
false
```

kube-proxy followed the hint every time; Cilium spread the Pod's requests over
all three, because service topology is off in its configuration. Zones work
the same way, once the nodes have zone labels:

```bash
kubectl label node kbook-control-plane kbook-worker topology.kubernetes.io/zone=zone-a
kubectl label node kbook-worker2 topology.kubernetes.io/zone=zone-b
kubectl -n demo patch service web -p '{"spec":{"trafficDistribution":"PreferSameZone"}}'
kubectl -n demo get endpointslices -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name} {.nodeName} {.zone} {.hints}{"\n"}{end}'
kubectl -n demo patch service web -p '{"spec":{"trafficDistribution":"PreferClose"}}'
```

```text
web-796484868c-q8hh7 kbook-control-plane zone-a {"forZones":[{"name":"zone-a"}]}
web-796484868c-svls4 kbook-worker2 zone-b {"forZones":[{"name":"zone-b"}]}
web-796484868c-mhs4v kbook-worker zone-a {"forZones":[{"name":"zone-a"}]}
Warning: spec.trafficDistribution: "PreferClose" is deprecated; use "PreferSameZone"
service/web patched
```

Clean up, labels included:

```bash
kubectl label node kbook-control-plane kbook-worker kbook-worker2 topology.kubernetes.io/zone-
docker rm -f ch55-visitor
kubectl delete namespace demo
```

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `kubectl get endpointslices -l kubernetes.io/service-name=<svc> -o yaml` | a Service's endpoints, with conditions, nodes, zones, and hints |
| `kubectl get endpointslices -l kubernetes.io/service-name=<svc> -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]} {.conditions}{"\n"}{end}'` | one line per endpoint with its conditions |
| `kubectl get events --field-selector involvedObject.name=<pod>,reason=Unhealthy` | why a probe fails |
| `kubectl patch service <svc> -p '{"spec":{"externalTrafficPolicy":"Local"}}'` | keep client addresses; only nodes with endpoints answer |
| `kubectl patch service <svc> -p '{"spec":{"internalTrafficPolicy":"Local"}}'` | in-cluster traffic only to endpoints on the client's node |
| `kubectl patch service <svc> -p '{"spec":{"trafficDistribution":"PreferSameZone"}}'` | prefer endpoints in the client's zone (or `PreferSameNode`) |
| `curl http://<node>:<healthCheckNodePort>/` | 200 if the node has a local endpoint, 503 if not |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=55
```

The namespace `ch55-endpoints` holds six workloads, each with an endpoint
problem. All of them run the agnhost test server on port 8080 (named `http`),
which answers `/hostname` with the Pod's name and `/clientip` with the address
it sees:

- the Deployment `api` (three Pods) and the Service `api`
- the StatefulSet `db` (three Pods) and the headless Service `db`
- the Deployment `web` (one Pod, on `kbook-worker2`) and the NodePort Service `web-np` (node port `30055`)
- the DaemonSets `agent` and `cache` (one Pod per node, the control plane included) and the Services `agent` and `cache`
- the Deployment `checkout` (two Pods) and the Service `checkout`
- the Pod `client` on `kbook-worker`, to test from with `kubectl -n ch55-endpoints exec client -- curl ...`

`ch55-outside` is a netshoot container on the kind network, outside the
cluster. Run commands on a node with `docker exec kbook-worker ...`. Type
`make check CH=55` after each task. Solutions:
`chapters/55-endpoint-availability/lab/solutions.md`.

### Task 1: Make api ready

The `api` Pods run, but none of them is ready, so the Service `api` has no
endpoint to send to. Fix the readiness probe; keep a probe.

- The `api` containers have an HTTP readiness probe on port `8080` (or the port name `http`)
- All three `api` Pods are ready endpoints of the Service `api`
- `client` gets an answer from an `api` Pod at `http://api/hostname`

### Task 2: Let db find its peers

The `db` Pods become ready only once they find each other through DNS, and
they never do. Make the headless Service `db` publish them anyway. Do not
change the StatefulSet. DNS answers can take up to 30 seconds to change.

- The Service `db` stays headless and publishes Pods that are not ready
- `db.ch55-endpoints.svc.cluster.local` resolves to the addresses of all three `db` Pods
- `db-0.db.ch55-endpoints.svc.cluster.local` resolves to the address of `db-0`
- The StatefulSet `db` keeps three replicas and its readiness probe (TCP port `5432`)

### Task 3: Keep the client's address

`web` logs every visitor as an address from the Pod network. Make it see the
real client.

- The Service `web-np` stays a NodePort Service on node port `30055`, with `externalTrafficPolicy: Local`
- From `ch55-outside`, `http://<address of the node that runs web>:30055/clientip` answers with `ch55-outside`'s own address

### Task 4: Talk to the local agent

Every Pod should reach the `agent` on its own node, never one elsewhere.

- The Service `agent` has `internalTrafficPolicy: Local`
- Eight requests in a row from `client` to `http://agent/hostname` are all answered by the `agent` Pod on `kbook-worker`

### Task 5: Prefer the local cache

Connections to `cache` should stay on the client's node when they can, and
use another node's `cache` Pod when they cannot.

- The Service `cache` has `trafficDistribution: PreferSameNode`
- Every endpoint of `cache` has a hint for its own node
- From each node's own network namespace (`docker exec <node> curl http://<ClusterIP of cache>/hostname`), four requests in a row are all answered by the `cache` Pod on that node

### Task 6: Shut checkout down gracefully

`checkout` drops requests during rollouts. Keep each Pod serving for 15
seconds after its deletion begins, inside a 45-second grace period.

- The `checkout` container has a preStop hook with the `sleep` action, `15` seconds
- The Pod template has `terminationGracePeriodSeconds: 45`
- Every running `checkout` Pod has both settings, and both Pods are ready endpoints of `checkout`

## Exam tips

> **Exam tip:** When a Service misbehaves, read its EndpointSlices before
> anything else, with the conditions:
> `kubectl get endpointslices -l kubernetes.io/service-name=<svc> -o yaml`.
> No endpoints is a selector problem; endpoints that are not ready are a
> probe problem; the events (`reason=Unhealthy`) say which probe and why.

> **Exam tip:** `externalTrafficPolicy` and `internalTrafficPolicy` are plain
> Service fields: `kubectl patch` or `kubectl edit` changes them in seconds.
> Remember which is which: external is node ports and load balancers, internal
> is the ClusterIP.

> **Exam tip:** `Local` is a rule (no local endpoint, no answer);
> `trafficDistribution` is a preference (fall back to others). Read the task
> for which one it describes: "always", "only", and "never" mean a policy;
> "prefer" and "when possible" mean traffic distribution.

> **Exam tip:** To change a Pod's shutdown, edit the Pod template of its
> Deployment or StatefulSet, then wait for the rollout: the running Pods keep
> their old settings until they are replaced.

## Common mistakes

- **Deleting a failing readiness probe.** The Pods become endpoints at once,
  ready or not. Fix the probe's port, path, or timing instead.
- **Setting `publishNotReadyAddresses` on a Service for clients.** Clients
  then reach Pods that cannot answer yet. Use a separate headless Service for
  peer discovery.
- **A grace period shorter than the preStop hook.** The kubelet kills the
  container when `terminationGracePeriodSeconds` runs out, hook or not.
- **`externalTrafficPolicy: Local` without a matching load balancer setup.**
  Nodes without an endpoint drop traffic; a load balancer that ignores the
  health check node port sends clients into a black hole.
- **Testing `externalTrafficPolicy: Local` on a node without a Pod.** The
  timeout is the policy working, not a broken Service.
- **Expecting topology hints to work everywhere.** Hints need nodes with zone
  labels for zones, and a Service implementation that honors them.
- **Using `PreferClose` in new manifests.** It still works, but it is
  deprecated in favor of `PreferSameZone`.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` A Pod of a Deployment fails its readiness probe. What happens to it?

- **A.** The kubelet restarts the container
- **B.** It stays running, and its endpoint is marked not ready, so Services stop sending it new connections
- **C.** The Deployment deletes it and creates a new one
- **D.** It keeps receiving traffic until the liveness probe also fails

**2.** `CKNE` `kubectl get endpoints web` prints a warning. Why?

- **A.** The Service has no endpoints
- **B.** The v1 Endpoints API is deprecated since v1.33; EndpointSlices (`discovery.k8s.io/v1`) are the current form
- **C.** kubectl cannot read Endpoints without the `--all-namespaces` flag
- **D.** The Endpoints object was deleted and only EndpointSlices remain

**3.** `CKNE` A Pod is being deleted and is in its preStop sleep, still answering requests. What are its endpoint's conditions?

- **A.** ready: true, serving: true, terminating: false
- **B.** ready: false, serving: true, terminating: true
- **C.** ready: false, serving: false, terminating: false
- **D.** The endpoint is removed from the EndpointSlice at once

**4.** `CKNE` Why do many Deployments add a short preStop sleep to their containers?

- **A.** To give the container time to download its image again
- **B.** Because the kubelet sends SIGTERM only after preStop finishes, a sleep keeps the app serving while every node's proxy removes the endpoint, so no new connection reaches an app that has already stopped
- **C.** Because a Pod without a preStop hook is never removed from its Service
- **D.** To delay the Pod's start until its Service exists

**5.** `CKNE` A StatefulSet's Pods become ready only after they have found their peers through DNS, and they never become ready. Which change breaks this circle?

- **A.** Delete the readiness probe
- **B.** Set `publishNotReadyAddresses: true` on the headless Service, so its DNS records include Pods that are not ready yet
- **C.** Change the Service to type NodePort
- **D.** Set `podManagementPolicy: Parallel`

**6.** `CKNE` A NodePort Service has `externalTrafficPolicy: Cluster`. The backend logs show every client as a node-side address instead of the real client. Which change keeps the client's address?

- **A.** `sessionAffinity: ClientIP`
- **B.** `externalTrafficPolicy: Local`: nodes forward only to Pods on themselves and do not masquerade, so the source address stays the client's
- **C.** `internalTrafficPolicy: Local`
- **D.** `trafficDistribution: PreferSameNode`

**7.** `CKNE` A LoadBalancer Service with `externalTrafficPolicy: Local` gets a `healthCheckNodePort`. What uses it?

- **A.** The kubelet, to restart unhealthy Pods
- **B.** The external load balancer, which asks each node on that port and sends traffic only to nodes that answer 200 (they have a local endpoint)
- **C.** CoreDNS, to decide which addresses to publish
- **D.** The readiness probes of the Service's Pods

**8.** `CKNE` A Service has `internalTrafficPolicy: Local`. A Pod on a node with no endpoint of the Service connects to it. What happens?

- **A.** The connection goes to an endpoint on another node
- **B.** The connection fails: there is no local endpoint, and Local does not fall back
- **C.** The connection goes to the endpoint in the same zone
- **D.** The API server rejects the Service

**9.** `CKNE` What does `trafficDistribution: PreferSameZone` change in the cluster?

- **A.** The scheduler places the Service's Pods in one zone
- **B.** The EndpointSlice controller writes zone hints on the endpoints, and proxies that support hints prefer endpoints in the client's zone, using others when the zone has none
- **C.** kube-proxy refuses connections from other zones
- **D.** CoreDNS answers with the closest Pod's address

**10.** `CKNE` On the lab cluster, a Service has `trafficDistribution: PreferSameNode`. Requests from a node's own network namespace always reach the Pod on that node, but requests from a Pod are spread over all endpoints. Why?

- **A.** Pods are never in the same zone as their node
- **B.** kube-proxy honors the hints for node traffic, but Pod traffic is load-balanced by Cilium, which ignores hints unless `loadBalancer.serviceTopology` is turned on
- **C.** The hints apply only to UDP
- **D.** The EndpointSlice has no hints

**11. (Task)** `CKNE` The Pods of Deployment `api` in namespace `shop` are Running but `0/1` ready, and the Service `api` has no ready endpoints. The container listens on port 8080. Find the cause and fix it.

**12. (Task)** `CKNE` Make the NodePort Service `ingress` in namespace `edge` keep the clients' source addresses, and show which nodes can now answer.

**13. (Task)** `CKNE` Pods of Deployment `pay` (one container, also named `pay`) in namespace `shop` drop requests during rollouts. Give them 10 seconds of serving after deletion begins, and 40 seconds in total to shut down.

<details>
<summary>Answers</summary>

**1. B.** Readiness decides whether a Pod receives traffic; liveness decides whether its container is restarted. A failing readiness probe sets the Pod's Ready condition to false, and the EndpointSlice controller marks its endpoint `ready: false` and `serving: false`. The Pod keeps running, and returns to rotation as soon as the probe passes again.

**2. B.** The control plane still writes Endpoints objects, but the API is deprecated and kubectl says so. EndpointSlices carry more: the `serving` and `terminating` conditions, the node and zone of each endpoint, and topology hints. kube-proxy and CNI plugins read EndpointSlices.

**3. B.** When a Pod gets a deletion timestamp, its endpoint becomes `terminating: true`, and `ready` (which means serving and not terminating) becomes false. `serving` keeps following the readiness probe. Proxies send new connections only to ready endpoints, unless every endpoint is terminating; then they may use terminating ones that are still serving.

**4. B.** Deleting a Pod starts two things in parallel: the kubelet stops the containers, and the endpoint change travels to every node's kube-proxy or CNI agent. Without a pause, the app may stop before every node has stopped sending it traffic. The preStop hook runs first; SIGTERM follows when it ends. The grace period (`terminationGracePeriodSeconds`) must cover the hook plus the app's own shutdown.

**5. B.** A headless Service normally publishes only ready Pods. With `publishNotReadyAddresses: true`, the EndpointSlice controller marks every endpoint ready, and CoreDNS answers with all of them, including the per-Pod names like `db-0.db`. Deleting the probe would also send client traffic to Pods that cannot serve it yet.

**6. B.** With Cluster, a node may forward the connection to a Pod on another node, so it masquerades it to get the reply back. With Local there is no second hop, so no SNAT is needed. The price: nodes without a local Pod do not answer, and load spreads by node, not by Pod.

**7. B.** kube-proxy answers on the health check port with the number of local endpoints: HTTP 200 if there is at least one, 503 if there is none. The cloud load balancer marks nodes that answer 503 unhealthy, so it never sends traffic to a node that would drop it.

**8. B.** Local is a strict rule: in-cluster traffic goes only to endpoints on the client's node. It suits node agents that run as DaemonSets. If a fallback is wanted, use `trafficDistribution: PreferSameNode`, which prefers the local endpoint but uses others when there is none.

**9. B.** The field is a preference. The controller sets `hints.forZones` from the zones of the endpoints' nodes (`topology.kubernetes.io/zone`); kube-proxy then filters by them. `PreferSameNode` adds `hints.forNodes`. `PreferClose` is the older name of `PreferSameZone` and is deprecated.

**10. B.** Hints only express a wish; each Service implementation decides whether to honor it. In the lab cluster, Cilium translates Pod-to-ClusterIP connections itself (Chapter 54) with `enable-service-topology: false`. Always check what implements Services before relying on topology features.

**11.**

```bash
kubectl -n shop get events --field-selector reason=Unhealthy | tail -3
kubectl -n shop get deployment api -o jsonpath='{.spec.template.spec.containers[0].readinessProbe}'; echo
```

The events say `Readiness probe failed: ... connect: connection refused` on another port. Point the probe at 8080 and wait for the rollout:

```bash
kubectl -n shop patch deployment api --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/port","value":8080}]'
kubectl -n shop rollout status deployment api
kubectl -n shop get endpointslices -l kubernetes.io/service-name=api
```

Do not delete the probe: without it, a Pod receives traffic as soon as its container starts, ready or not.

**12.**

```bash
kubectl -n edge patch service ingress -p '{"spec":{"externalTrafficPolicy":"Local"}}'
kubectl -n edge get endpointslices -l kubernetes.io/service-name=ingress \
  -o jsonpath='{range .items[*].endpoints[*]}{.nodeName}{"\n"}{end}'
```

Only the nodes listed there answer on the node port; the others drop the traffic. For a LoadBalancer Service, the cloud's health checks on `spec.healthCheckNodePort` steer traffic to those nodes.

**13.**

```bash
kubectl -n shop patch deployment pay --type=strategic -p '{"spec":{"template":{"spec":{
  "terminationGracePeriodSeconds":40,
  "containers":[{"name":"pay","lifecycle":{"preStop":{"sleep":{"seconds":10}}}}]}}}}'
kubectl -n shop rollout status deployment pay
```

The `sleep` action needs no shell in the image. During those 10 seconds the endpoint is `terminating`, and every node's proxy stops sending it new connections; then the container gets SIGTERM and has the rest of the 40 seconds to finish.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Kubernetes documentation: [EndpointSlices](https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/), including the endpoint conditions
- Kubernetes documentation: [Service](https://kubernetes.io/docs/concepts/services-networking/service/) (traffic policies and traffic distribution) and [Virtual IPs and Service Proxies](https://kubernetes.io/docs/reference/networking/virtual-ips/)
- Kubernetes documentation: [Topology Aware Routing](https://kubernetes.io/docs/concepts/services-networking/topology-aware-routing/)
- Kubernetes documentation: [Pod Lifecycle](https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/) (termination of Pods) and [Container Lifecycle Hooks](https://kubernetes.io/docs/concepts/containers/container-lifecycle-hooks/)
- Cilium documentation: [Kubernetes Without kube-proxy](https://docs.cilium.io/en/stable/network/kubernetes/kubeproxy-free/), the sections on traffic policies and topology aware hints
