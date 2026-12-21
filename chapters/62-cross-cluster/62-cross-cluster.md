# Chapter 62: Cross-cluster service discovery and load balancing

> **Exams:** CKNE · D3 Advanced Traffic Management (Implementing Cross Cluster Service Discovery and Load Balancing)
> **Difficulty:** Advanced
> **Time:** ~60 min reading, ~50 min lab
> **Lab tier:** 1 (kind, profile `multi`: two clusters)
> **Prerequisites:** Chapter 49 (Cilium), Chapter 53 (Services), Chapter 54 (Cilium's kube-proxy replacement), Chapter 56 (CoreDNS); Chapter 61 for the Istio section

## Learning objectives

After this chapter you can:

- Explain why platforms run several clusters, and what must be true of their networks before Services can span them
- Connect two Cilium clusters with ClusterMesh, and check the connection from both sides
- Make a Service global, and decide which cluster serves it with sharing and affinity
- Keep a namespace out of the mesh, and recognize when that is why a Service stays local
- Export a Service with the Multi-Cluster Services API and reach it under `clusterset.local`
- Describe how Istio spans clusters with a shared root of trust and east-west gateways

## Concepts

### Why more than one cluster

A cluster is a failure domain. Its control plane can fail or be upgraded
badly, its region can go down, and its size has limits. So platforms run
several: one per region (close to users, and able to take over for each
other), per environment, per team, or a new one next to the old during a
migration.

A Service, though, lives in one cluster. Its ClusterIP, its EndpointSlices, and
its DNS name `web.shop.svc.cluster.local` mean nothing in the cluster next
door. **Multi-cluster networking** closes that gap: a client in one cluster
reaches a service in another by a stable name, and load is spread (or failed
over) between the clusters' backends.

### What the clusters must agree on

The simplest design makes the clusters' Pod networks one flat network: a Pod
in one cluster sends packets straight to a Pod address in the other. That
needs:

- **Unique Pod CIDRs.** A Pod address must mean one Pod in the whole set of
  clusters. Overlapping ranges cannot be meshed this way.
- **A unique name and ID per cluster.** Cilium needs a **cluster ID** from 1
  to 255 per cluster, and puts it into the security identities it gives
  Pods, so identities from different clusters never collide.
- **Reachable nodes.** Each cluster's nodes must reach the other's nodes on
  their InternalIP (for the tunnel, and for the mesh's control traffic).
- **Shared trust.** The clusters authenticate each other with mTLS, so their
  certificates must come from a common certificate authority.
- **Namespace sameness.** A namespace called `shop` means the same thing, and
  belongs to the same team, in every cluster. A Service `cart` in `shop`
  in one cluster and `cart` in `shop` in another are treated as one service.

The two clusters of the lab profile:

| | `kbook` | `kbook2` |
| --- | --- | --- |
| kubectl context | `kind-kbook` | `kind-kbook2` |
| Cilium cluster ID | 1 | 2 |
| Pod CIDR | 10.244.0.0/16 | 10.245.0.0/16 |
| Service CIDR | 10.96.0.0/16 | 10.97.0.0/16 |
| Nodes | `kbook-control-plane`, `kbook-worker` | `kbook2-control-plane`, `kbook2-worker` |

Both run on the same Docker network, so their nodes reach each other.

### Cilium ClusterMesh

**ClusterMesh** is Cilium's way of connecting clusters. Each cluster runs a
**ClusterMesh API server** (the Deployment `clustermesh-apiserver`): an etcd
that holds this cluster's nodes, Pod addresses and identities, and Services,
kept up to date from the Kubernetes API, and served to the other clusters with
mTLS on port 2379 (a NodePort, 32379, in the lab). In each cluster,
**KVStoreMesh** (a container of the same Deployment) reads the remote
clusters' API servers and caches their state locally, where the Cilium agents
read it.

Once connected, every agent knows every Pod in both clusters: its address,
its node, and its identity. Pod-to-Pod traffic needs no gateway: the agent
sends a packet for a remote Pod through the VXLAN tunnel to the remote node,
just as it does for a Pod on another node of its own cluster. Network
policies can then match Pods of the other cluster too, but only when they
name it: by default a policy's selectors match Pods of its own cluster only,
even when a Pod of the other cluster carries the same labels. Chapter 65
shows the label that names a cluster.

`cilium clustermesh connect` does the joining: it reads each cluster's API
server address and certificates and adds them to the other cluster's Cilium
configuration. Connecting in one direction connects both.

### Global services

A **global service** is a Service with the same name and namespace in several
clusters, annotated `service.cilium.io/global: "true"` in each. Cilium then
load-balances its ClusterIP (in each cluster, its own ClusterIP) over the
backends of all clusters. Clients keep using the ordinary name
`web.demo.svc.cluster.local`; nothing changes for them.

Two more annotations decide which backends a cluster uses:

- `service.cilium.io/shared: "false"`: this cluster uses the other clusters'
  backends but does not offer its own to them. Useful for a cluster that only
  consumes, or whose backends are a test instance.
- `service.cilium.io/affinity` sets **service affinity**: `local` prefers this
  cluster's backends and uses remote ones only when no local backend is
  healthy (failover); `remote` prefers the other clusters; `none` (the default)
  treats all alike.

A global service must also use the same port names in every cluster:
Cilium matches the clusters' ports by name.

All of this works only in **global namespaces**. By default every namespace
is global; the annotation `clustermesh.cilium.io/global: "false"` on a
namespace keeps its Services out of the mesh (a global service in it stays
local), which also saves state in large meshes. It is not a firewall: Pods in
a local namespace stay reachable by address from other clusters, as Step 6
shows. Blocking traffic is the job of network policies (Chapters 64 and 65).

### The Multi-Cluster Services API

The annotations above are Cilium's own. The **Multi-Cluster Services API**
(MCS API, from Kubernetes SIG Multicluster, group `multicluster.x-k8s.io`) is
the portable form, implemented by Cilium, GKE, Submariner, and others. It
calls a group of clusters with namespace sameness a **cluster set**, and has
two resources:

- A **ServiceExport**, named like a Service and in its namespace, says "share
  this Service with the cluster set."
- A **ServiceImport** is created by the implementation in every cluster of the
  set that has the namespace, with the merged ports and backends of every
  cluster that exports the Service. Clients reach it by the name
  `<service>.<namespace>.svc.clusterset.local`, which CoreDNS answers with
  its `multicluster` plugin.

So the importing cluster needs no Service of its own: the namespace is
enough. Cilium implements a ServiceImport with a derived Service of its own
and the global service machinery underneath.

### Packet walk: a global service answered by the other cluster

`client` in `kbook` calls `http://web/hostname`. `web` is global, and Cilium
picks the backend in `kbook2`.

```mermaid
sequenceDiagram
    participant C as client Pod (kbook)
    participant A as Cilium on kbook-worker
    participant B as Cilium on kbook2-worker
    participant W as web Pod (kbook2)
    C->>A: connect to web's ClusterIP 10.96.x.x:80
    Note over A: socket LB: web is global,<br>backends in kbook and kbook2; pick 10.245.1.x:8080
    A->>B: VXLAN to kbook2-worker's node address, inner packet client → 10.245.1.x:8080
    Note over B: decapsulate; the source identity<br>is a Pod of cluster 1
    B->>W: deliver to the web Pod
    W->>B: reply
    B->>A: VXLAN back to kbook-worker
    A->>C: reply, translated back to the ClusterIP
```

*Text description:* the client connects to `web`'s ClusterIP in its own
cluster. Cilium's socket load balancer translates the address to a backend
chosen from both clusters, here a Pod address in `kbook2`'s Pod CIDR. Because
the agent knows (through ClusterMesh) which node that Pod runs on, it sends
the packet through the VXLAN tunnel to that node, as it would inside one
cluster. The receiving agent delivers it, and the reply takes the same path
back.

> **Why this matters for Kubernetes:** with global services, failover between
> clusters needs no DNS changes and no client changes: the same Service name
> keeps working when one cluster's backends are gone.

### Istio across clusters

Istio (Chapter 61) builds one mesh over several clusters differently. The
clusters share a root certificate authority, so workload identities are
trusted everywhere; each cluster's `istiod` also watches the other clusters'
API servers (the **multi-primary** model) to learn their endpoints. When the
Pod networks are not flat, traffic between networks goes through an
**east-west gateway**: a gateway at the edge of each network that accepts
mTLS traffic for the mesh's services from the other networks (port 15443, or
HBONE on 15008 in ambient mode). Locality settings in a DestinationRule then
prefer nearby endpoints and fail over to other regions.

## Guided walkthrough

The walkthrough runs on the `multi` profile. Build it (about six minutes the
first time) and check that both contexts exist:

```bash
make cluster PROFILE=multi
```

The manifests are in `chapters/62-cross-cluster/manifests/`. Every command
names its cluster with `--context`.

### Step 1: Two clusters, not yet connected

```bash
kubectl config get-contexts kind-kbook kind-kbook2
for c in kind-kbook kind-kbook2; do kubectl --context $c get nodes -o custom-columns=NAME:.metadata.name,INTERNAL-IP:.status.addresses[0].address,POD-CIDR:.spec.podCIDR; done
```

```text
CURRENT   NAME          CLUSTER       AUTHINFO      NAMESPACE
*         kind-kbook    kind-kbook    kind-kbook
          kind-kbook2   kind-kbook2   kind-kbook2
NAME                  INTERNAL-IP   POD-CIDR
kbook-control-plane   172.18.0.3    10.244.0.0/24
kbook-worker          172.18.0.2    10.244.1.0/24
NAME                   INTERNAL-IP   POD-CIDR
kbook2-control-plane   172.18.0.5    10.245.0.0/24
kbook2-worker          172.18.0.4    10.245.1.0/24
```

The Pod ranges do not overlap, and all four nodes share the kind network. Each
Cilium has its own cluster name and ID:

```bash
for c in kind-kbook kind-kbook2; do cilium config view --context $c | grep -E '^cluster-(name|id) '; done
```

```text
cluster-id                                        1
cluster-name                                      kbook
cluster-id                                        2
cluster-name                                      kbook2
```

Each cluster already runs a ClusterMesh API server:

```bash
kubectl --context kind-kbook -n kube-system get service,deployment clustermesh-apiserver
cilium clustermesh status --context kind-kbook
```

```text
NAME                            TYPE       CLUSTER-IP     EXTERNAL-IP   PORT(S)          AGE
service/clustermesh-apiserver   NodePort   10.96.49.154   <none>        2379:32379/TCP   9m28s

NAME                                    READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/clustermesh-apiserver   1/1     1            1           9m28s
⚠️  Service type NodePort detected! Service may fail when nodes are removed from the cluster!
✅ Service "clustermesh-apiserver" of type "NodePort" found
✅ Cluster access information is available:
  - 172.18.0.3:32379
✅ Deployment clustermesh-apiserver is ready
ℹ️  KVStoreMesh is enabled


🔌 No cluster connected
```

The warning is about the NodePort: other clusters reach the API server at one
node's address, which breaks if that node goes away. Production clusters use a
LoadBalancer Service instead.

### Step 2: Connect them

```bash
cilium clustermesh connect --context kind-kbook --destination-context kind-kbook2
```

```text
✨ Extracting access information of cluster kbook...
🔑 Extracting secrets from cluster kbook...
⚠️  Service type NodePort detected! Service may fail when nodes are removed from the cluster!
ℹ️  Found ClusterMesh service IPs: [172.18.0.3]
✨ Extracting access information of cluster kbook2...
🔑 Extracting secrets from cluster kbook2...
⚠️  Service type NodePort detected! Service may fail when nodes are removed from the cluster!
ℹ️  Found ClusterMesh service IPs: [172.18.0.5]
ℹ️ Configuring Cilium in cluster kind-kbook to connect to cluster kind-kbook2
ℹ️ Configuring Cilium in cluster kind-kbook2 to connect to cluster kind-kbook
✅ Connected cluster kind-kbook <=> kind-kbook2!
```

One command configured both directions (it takes about a minute). Wait for the
agents to connect, then look from inside one:

```bash
cilium clustermesh status --context kind-kbook --wait
kubectl --context kind-kbook -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --all-clusters
kubectl --context kind-kbook -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg node list
```

```text
✅ All 2 nodes are connected to all clusters [min:1 / avg:1.0 / max:1]
✅ All 1 KVStoreMesh replicas are connected to all clusters [min:1 / avg:1.0 / max:1]

🔌 Cluster Connections:
  - kbook2: 2/2 configured, 2/2 connected - KVStoreMesh: 1/1 configured, 1/1 connected
```

```text
ClusterMesh:            1/1 remote clusters ready
   kbook2: ready, 2 nodes, 4 endpoints, 4 identities, 0 services, 0 endpoint slices, 0 MCS-API service exports, 0 reconnections (last: never)
```

```text
Name                          IPv4 Address   Endpoint CIDR   IPv6 Address   Endpoint CIDR   Source
kbook/kbook-control-plane     172.18.0.3     10.244.0.0/24                                  local
kbook/kbook-worker            172.18.0.2     10.244.1.0/24                                  custom-resource
kbook2/kbook2-control-plane   172.18.0.5     10.245.0.0/24                                  clustermesh
kbook2/kbook2-worker          172.18.0.4     10.245.1.0/24                                  clustermesh
```

(Outputs trimmed to the ClusterMesh lines.) The agent in `kbook` now
knows `kbook2`'s nodes and their Pod ranges; the source `clustermesh` says
where it learned them. `kubectl get nodes` in `kbook` still lists only
`kbook`'s nodes: the remote state lives in Cilium, not in the Kubernetes API.

### Step 3: Pod to Pod across clusters

Deploy the demo in both clusters: a Deployment `web-<cluster>` (labels
`app: web`) behind a Service `web`, and a `client`. `kbook2` also gets an
`inventory` Service, used in Step 7.

```bash
kubectl --context kind-kbook apply -f chapters/62-cross-cluster/manifests/demo-kbook.yaml
kubectl --context kind-kbook2 apply -f chapters/62-cross-cluster/manifests/demo-kbook2.yaml
kubectl --context kind-kbook2 -n demo get pods -l app=web -o wide
```

```text
NAME                          READY   STATUS    RESTARTS   AGE   IP            NODE            NOMINATED NODE   READINESS GATES
web-kbook2-6bc44974c7-wpsdq   1/1     Running   0          2s    10.245.1.27   kbook2-worker   <none>           <none>
```

Call that Pod's address from `kbook`'s client:

```bash
kubectl --context kind-kbook -n demo exec deploy/client -- curl -s http://10.245.1.27:8080/clientip
kubectl --context kind-kbook -n demo get pod -l app=client -o wide
```

```text
10.244.1.22:56708
NAME                    READY   STATUS    RESTARTS   AGE   IP            NODE           NOMINATED NODE   READINESS GATES
client-b7ddfbd5-qpj48   1/1     Running   0          22s   10.244.1.22   kbook-worker   <none>           <none>
```

The server in `kbook2` sees the client's own Pod address: no NAT, no gateway,
one flat network through the VXLAN tunnel.

### Step 4: A global service

Without annotations, `web` in `kbook` has only `kbook`'s backend:

```bash
for i in $(seq 20); do kubectl --context kind-kbook -n demo exec deploy/client -- curl -s http://web/hostname; echo; done | sort | uniq -c
```

```text
     20 web-kbook-6bc44974c7-tklz8
```

Make it global, on both sides:

```bash
kubectl --context kind-kbook -n demo annotate service web service.cilium.io/global=true
kubectl --context kind-kbook2 -n demo annotate service web service.cilium.io/global=true
for i in $(seq 20); do kubectl --context kind-kbook -n demo exec deploy/client -- curl -s http://web/hostname; echo; done | sort | uniq -c
```

```text
     12 web-kbook-6bc44974c7-tklz8
      8 web-kbook2-6bc44974c7-wpsdq
```

The same name and the same ClusterIP now reach both clusters. Cilium's service
table in a `kbook` agent shows the remote backend next to the local one:

```bash
kubectl --context kind-kbook -n demo get service web
kubectl --context kind-kbook -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list
```

```text
NAME   TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)   AGE
web    ClusterIP   10.96.22.180   <none>        80/TCP    37s
```

```text
11   10.96.22.180:80/TCP     ClusterIP      1 => 10.244.1.100:8080/TCP (active)
                                            2 => 10.245.1.27:8080/TCP (active)
```

(Trimmed to `web`'s entry.) The remote backend lives in Cilium's own tables:
`kubectl get endpointslices` lists only local Pods unless EndpointSlice
synchronization is turned on (`clustermesh.enableEndpointSliceSynchronization`,
beta, plus the annotation `service.cilium.io/global-sync-endpoint-slices`).

### Step 5: Affinity and sharing

Prefer local backends in `kbook`, then take them away:

```bash
kubectl --context kind-kbook -n demo annotate service web service.cilium.io/affinity=local
for i in $(seq 10); do kubectl --context kind-kbook -n demo exec deploy/client -- curl -s http://web/hostname; echo; done | sort | uniq -c
kubectl --context kind-kbook -n demo scale deployment web-kbook --replicas=0
for i in $(seq 10); do kubectl --context kind-kbook -n demo exec deploy/client -- curl -s http://web/hostname; echo; done | sort | uniq -c
```

```text
     10 web-kbook-6bc44974c7-tklz8
```

```text
     10 web-kbook2-6bc44974c7-wpsdq
```

While a local backend exists, every request stays in `kbook`; without one,
`kbook2` takes over, with no change for the client. Scale `web-kbook` back to
1 and remove the affinity:

```bash
kubectl --context kind-kbook -n demo scale deployment web-kbook --replicas=1
kubectl --context kind-kbook -n demo annotate service web service.cilium.io/affinity-
```

Now let `kbook2` keep its backend to itself:

```bash
kubectl --context kind-kbook2 -n demo annotate service web service.cilium.io/shared=false
for i in $(seq 20); do kubectl --context kind-kbook -n demo exec deploy/client -- curl -s http://web/hostname; echo; done | sort | uniq -c
for i in $(seq 20); do kubectl --context kind-kbook2 -n demo exec deploy/client -- curl -s http://web/hostname; echo; done | sort | uniq -c
```

```text
     20 web-kbook-6bc44974c7-p97dd
```

```text
      8 web-kbook-6bc44974c7-p97dd
     12 web-kbook2-6bc44974c7-wpsdq
```

`kbook` no longer reaches `kbook2`'s backend, but `kbook2` still uses
`kbook`'s: `shared: "false"` works in one direction only. Remove it again:

```bash
kubectl --context kind-kbook2 -n demo annotate service web service.cilium.io/shared-
```

### Step 6: A namespace that stays local

```bash
kubectl --context kind-kbook2 annotate namespace demo clustermesh.cilium.io/global=false
for i in $(seq 20); do kubectl --context kind-kbook -n demo exec deploy/client -- curl -s http://web/hostname; echo; done | sort | uniq -c
kubectl --context kind-kbook -n demo exec deploy/client -- curl -s http://10.245.1.27:8080/hostname
```

```text
     20 web-kbook-6bc44974c7-p97dd
web-kbook2-6bc44974c7-wpsdq
```

The Services were not touched, but `kbook2`'s `demo` is no longer a global
namespace, so its `web` is no longer shared: the global service is back to one
cluster. The Pod itself is still reachable by its address: a local namespace
keeps its Services out of the mesh; it is not a firewall (that is the job of
network policies, Chapter 64). Remove the annotation, and `kbook2`'s backend
is back within seconds:

```bash
kubectl --context kind-kbook2 annotate namespace demo clustermesh.cilium.io/global-
for i in $(seq 20); do kubectl --context kind-kbook -n demo exec deploy/client -- curl -s http://web/hostname; echo; done | sort | uniq -c
```

```text
      8 web-kbook-6bc44974c7-p97dd
     12 web-kbook2-6bc44974c7-wpsdq
```

### Step 7: The Multi-Cluster Services API

The profile installed the MCS API's CRDs and told CoreDNS about
`clusterset.local`:

```bash
kubectl --context kind-kbook -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' | grep -n clusterset
```

```text
7:    kubernetes cluster.local clusterset.local in-addr.arpa ip6.arpa {
8:       multicluster clusterset.local
18:       disable success cluster.local clusterset.local
19:       disable denial cluster.local clusterset.local
```

`inventory` exists only in `kbook2`:

```bash
kubectl --context kind-kbook -n demo get service inventory
```

```text
Error from server (NotFound): services "inventory" not found
```

Export it from `kbook2`:

```yaml
apiVersion: multicluster.x-k8s.io/v1beta1
kind: ServiceExport
metadata:
  name: inventory
  namespace: demo
```

```bash
kubectl --context kind-kbook2 apply -f chapters/62-cross-cluster/manifests/inventory-export.yaml
kubectl --context kind-kbook2 -n demo get serviceexport inventory -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}'; echo
kubectl --context kind-kbook -n demo get serviceimports
kubectl --context kind-kbook -n demo get services
```

```text
Valid=True Ready=True Conflict=False
NAME        TYPE           IP                  AGE
inventory   ClusterSetIP   ["10.96.139.110"]   10s
NAME                 TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)   AGE
derived-4q6up5qqs5   ClusterIP   10.96.139.110   <none>        80/TCP    10s
web                  ClusterIP   10.96.22.180    <none>        80/TCP    112s
```

Cilium created the ServiceImport in `kbook`, because `kbook` has the namespace
`demo`, and backs it with a derived Service whose ClusterIP the import
carries. Clients use the cluster set name:

```bash
kubectl --context kind-kbook -n demo exec deploy/client -- dig +short inventory.demo.svc.clusterset.local
kubectl --context kind-kbook -n demo exec deploy/client -- curl -s http://inventory.demo.svc.clusterset.local/hostname
```

```text
10.96.139.110
inventory-797cbdddd9-2rmzt
```

Clean up, and disconnect the clusters again:

```bash
kubectl --context kind-kbook delete namespace demo
kubectl --context kind-kbook2 delete namespace demo
cilium clustermesh disconnect --context kind-kbook --destination-context kind-kbook2
```

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `cilium clustermesh connect --context <a> --destination-context <b>` | connect two clusters (both directions) |
| `cilium clustermesh status --context <a> --wait` | wait for every agent and KVStoreMesh to reach every remote cluster |
| `cilium-dbg status --all-clusters` (in an agent) | per remote cluster: ready or not, nodes, endpoints, services |
| `cilium-dbg node list` (in an agent) | all nodes the agent knows, with the source `clustermesh` for remote ones |
| `cilium-dbg service list` (in an agent) | every Service's backends, remote ones included |
| `cilium-dbg troubleshoot clustermesh` (in an agent) | checks DNS, reachability, TLS, and etcd access to each remote cluster |
| `kubectl annotate service <svc> service.cilium.io/global=true` | make a Service global (in every cluster) |
| `kubectl get serviceexports,serviceimports` | the MCS API resources of a namespace |
| `cilium clustermesh disconnect --context <a> --destination-context <b>` | undo the connection |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=62
```

The lab runs on the `multi` profile: the clusters `kbook` (context
`kind-kbook`) and `kbook2` (context `kind-kbook2`), both with Cilium and a
ClusterMesh API server, and not connected. Setup builds the same two
namespaces in both, so pass `--context` to every command:

- `ch62-shop`: a netshoot Deployment `client`, and per cluster the
  Deployments `echo-<cluster>`, `cart-<cluster>`, and `ledger-<cluster>`
  behind the Services `echo`, `cart`, and `ledger` (port 80, named `http`). In
  `kbook2` only, the Deployment `inventory` behind the Service `inventory`.
- `ch62-ops`: a `client`, and `reports-<cluster>` behind the Service
  `reports`.

Every server answers `/hostname` with its Pod name, so the Deployment name
shows which cluster answered. Test with, for example:

```bash
kubectl --context kind-kbook -n ch62-shop exec deploy/client -- curl -s http://echo/hostname
```

The `cilium` CLI is needed (`versions.env` pins it). Type `make check CH=62`
after each task. Solutions: `chapters/62-cross-cluster/lab/solutions.md`.

### Task 1: Connect the clusters

- `kbook` and `kbook2` are connected with Cilium ClusterMesh
- Every Cilium agent in both clusters reports `1/1 remote clusters ready`

### Task 2: One echo for both clusters

- The Service `echo` in `ch62-shop` is global in both clusters
- Clients in each cluster get answers from both `echo-kbook` and `echo-kbook2`

### Task 3: Keep cart local

- The Service `cart` in `ch62-shop` is global and prefers local backends, in both clusters
- With the clusters connected, `kbook`'s client reaches only `cart-kbook`, and `kbook2`'s only `cart-kbook2`

### Task 4: A ledger that is not shared

- The Service `ledger` in `ch62-shop` stays global in both clusters
- `kbook2` does not share its ledger backends: `kbook`'s client reaches only `ledger-kbook`, while `kbook2`'s client reaches both

### Task 5: Export inventory

- The Service `inventory` (only in `kbook2`) is exported with a ServiceExport named `inventory` in `ch62-shop`
- `kbook`'s client gets an answer from `inventory` at `inventory.ch62-shop.svc.clusterset.local`

### Task 6: Why do reports stay local?

The Service `reports` in `ch62-ops` is global in both clusters, yet `kbook`'s
client only ever reaches `reports-kbook`. Find out why and fix it.

- `kbook`'s client in `ch62-ops` gets answers from both `reports-kbook` and `reports-kbook2`
- The Services `reports` stay global in both clusters, with their selector `app: reports`

## Exam tips

> **Exam tip:** With two clusters, put `--context` on every command, or check
> `kubectl config current-context` before each one. Annotating the right
> Service in the wrong cluster is the easiest way to lose a task.

> **Exam tip:** A global service needs the annotation in every cluster that
> takes part. To see what a cluster really load-balances to, read
> `cilium-dbg service list` in one of its agents: remote backends appear there,
> not in `kubectl get endpointslices`.

> **Exam tip:** When clusters do not connect, start with
> `cilium clustermesh status --wait` and `cilium-dbg status --all-clusters`,
> then `cilium-dbg troubleshoot clustermesh` in an agent. The usual causes are
> overlapping Pod CIDRs, a repeated cluster ID, a missing shared CA, or nodes
> that cannot reach the remote ClusterMesh API server.

> **Exam tip:** For the MCS API, the ServiceExport goes in the cluster that has
> the Service; the importing cluster only needs the namespace. If
> `clusterset.local` names do not resolve, look for the `multicluster` line in
> the CoreDNS Corefile.

## Common mistakes

- **Overlapping Pod CIDRs or a repeated cluster ID.** Both must be unique in
  the mesh; they are set when Cilium is installed, so fixing them later means
  reinstalling.
- **Annotating only one cluster.** A Service global on one side only stays
  local on both.
- **Different port names.** Cilium matches a global service's ports by name;
  in this chapter's tests, `http` in one cluster and `web` in the other kept
  each cluster local, while different port numbers with the same name still
  worked.
- **Expecting `shared: "false"` to work both ways.** It stops a cluster from
  offering its backends; that cluster still uses everyone else's.
- **Forgetting the namespace.** A namespace annotated
  `clustermesh.cilium.io/global: "false"` keeps every Service in it local,
  whatever the Services say.
- **Treating a local namespace as isolation.** Pods in it are still reachable
  by address from other clusters; only network policies block traffic.
- **Creating the ServiceExport in the importing cluster.** It belongs next to
  the Service that is shared.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` Two clusters are to be connected with a flat Pod network (Cilium ClusterMesh). Which plan works?

- **A.** Both clusters use the Pod CIDR 10.244.0.0/16, as kind and kubeadm suggest
- **B.** Different Pod CIDRs (10.244.0.0/16 and 10.245.0.0/16), and a unique cluster name and cluster ID in each
- **C.** The same cluster name in both, so Services match
- **D.** Different Service CIDRs; the Pod CIDRs do not matter

**2.** `CKNE` What does the `clustermesh-apiserver` Deployment do in each cluster of a Cilium ClusterMesh?

- **A.** It replaces the Kubernetes API server for Pods of the other cluster
- **B.** It forwards Pod traffic between the clusters
- **C.** It holds this cluster's nodes, endpoints, identities, and Services in its own etcd and serves them to the other clusters with mTLS on port 2379
- **D.** It copies Deployments from one cluster to the other

**3.** `CKNE` After `cilium clustermesh connect --context kind-a --destination-context kind-b`, which output shows that an agent in cluster `a` sees cluster `b`?

- **A.** `kubectl get nodes` in cluster `a` lists the nodes of `b`
- **B.** `kubectl get endpointslices -A` lists Pods of `b`
- **C.** `cilium status` shows `Cluster Pods: 2/2 managed`
- **D.** `cilium-dbg status` in the agent shows `ClusterMesh: 1/1 remote clusters ready`, and `cilium-dbg node list` lists `b`'s nodes with the source `clustermesh`

**4.** `CKNE` Both clusters have a Service `web` in namespace `shop`. You annotate it `service.cilium.io/global: "true"` in cluster `a` only. What do clients in `a` reach?

- **A.** Only `a`'s backends: a global service needs the annotation in every cluster that takes part
- **B.** Backends in both clusters
- **C.** Only `b`'s backends
- **D.** Nothing; the Service stops working until both sides agree

**5.** `CKNE` A global Service `api` should keep working when every `api` Pod in cluster `a` fails, but should otherwise never cross clusters. Which annotation, in each cluster?

- **A.** `service.cilium.io/shared: "false"`
- **B.** `service.cilium.io/affinity: "remote"`
- **C.** `service.cilium.io/affinity: "local"`
- **D.** `service.cilium.io/global: "false"`

**6.** `CKNE` Cluster `b` annotates its global Service `ledger` with `service.cilium.io/shared: "false"`. Which clients can reach `b`'s ledger Pods through the Service?

- **A.** Clients in every cluster
- **B.** Only clients in `b`, which still reach the other clusters' ledger Pods as well
- **C.** No clients at all
- **D.** Only clients in the other clusters

**7.** `CKNE` A Service `web` is global in both clusters, but each cluster's clients only reach their own backends. One cluster's Service names its port `http`, the other's `web`. What is the fix?

- **A.** Give both the same port number
- **B.** Recreate the Services with the same ClusterIP
- **C.** Add `service.cilium.io/affinity: none`
- **D.** Give the ports the same name in both clusters

**8.** `CKNE` Every check of a global service looks right (annotations in both clusters, same port names, clusters connected), but one cluster never sees the other's backends. What else can keep them out?

- **A.** The namespace in the other cluster is annotated `clustermesh.cilium.io/global: "false"`, which keeps its Pods and Services out of the mesh
- **B.** The Services have different ClusterIPs
- **C.** The Deployments have different names in the two clusters
- **D.** The clusters use different Service CIDRs

**9.** `CKNE` With the Multi-Cluster Services API, cluster `b` creates a ServiceExport for the Service `inventory` in namespace `shop`. What does cluster `a` need so its Pods can reach it?

- **A.** A Service `inventory` of its own in `shop`
- **B.** The namespace `shop`; the implementation then creates a ServiceImport there, reachable as `inventory.shop.svc.clusterset.local`
- **C.** A ServiceExport of its own
- **D.** An ExternalName Service pointing to `b`'s ClusterIP

**10.** `CKNE` What is the difference between Cilium's global service annotations and the Multi-Cluster Services API?

- **A.** Global services work only with kube-proxy; the MCS API only without
- **B.** The MCS API needs a gateway between clusters; global services do not
- **C.** Global services are Cilium-specific annotations on ordinary Services; the MCS API is a portable Kubernetes API (ServiceExport, ServiceImport, `clusterset.local`) that several implementations offer
- **D.** There is none; they are two names for the same resource

**11.** `CKNE` In an Istio mesh across two clusters whose Pod networks cannot reach each other, how does a request get from one cluster to a service in the other?

- **A.** Through an east-west gateway at the edge of the destination network, with mTLS
- **B.** Pods' sidecars connect to the remote Pod addresses directly
- **C.** Through the Kubernetes API server of the remote cluster
- **D.** It cannot; Istio requires a flat network

**12. (Task)** `CKNE` Clusters `east` and `west` (contexts `east` and `west`) run Cilium with the ClusterMesh API server. Connect them and confirm from both sides.

**13. (Task)** `CKNE` Make the Service `checkout` in namespace `shop` load-balance across clusters `east` and `west`, but prefer local backends in each, falling back to the other cluster when none are healthy.

**14. (Task)** `CKNE` Export the Service `search` in namespace `catalog` from cluster `west` with the Multi-Cluster Services API, and test it from a Pod in `east`.

<details>
<summary>Answers</summary>

**1. B.** A Pod address must identify one Pod across all connected clusters, so Pod CIDRs must not overlap. Cilium also needs a unique cluster name and an ID from 1 to 255 in each cluster; the ID is part of every security identity. Different Service CIDRs are allowed but not required.

**2. C.** The ClusterMesh API server exports state, not traffic: the other clusters (through KVStoreMesh, which caches it) learn every remote Pod's address, node, and identity. Pod traffic then goes directly between nodes, through the tunnel or native routing.

**3. D.** Remote state lives in Cilium, not in the Kubernetes API: `kubectl` in one cluster never lists the other's nodes. `cilium clustermesh status --wait` shows the same from outside, per cluster connection.

**4. A.** Cilium merges backends only between Services that are global on both sides. With the annotation in one cluster, each cluster keeps using its own backends.

**5. C.** With `affinity: local`, Cilium uses only local backends while any is healthy, and fails over to the other clusters' backends when none is. `remote` prefers the other clusters; `shared: false` stops offering this cluster's backends; `global: false` ends cross-cluster load balancing altogether.

**6. B.** `shared: false` stops a cluster from offering its own backends to the others; it still uses theirs. In the lab, `kbook` then reaches only its own ledger, while `kbook2` reaches both.

**7. D.** Cilium matches the backends of a global service by port name. In tests for this chapter, different port numbers with the same name still load-balanced across clusters, while different names kept each cluster local.

**8. A.** By default every namespace is global (`clustermesh.defaultGlobalNamespace`). A namespace annotated `clustermesh.cilium.io/global: "false"` stays local: its Services are not shared, so a global service in it serves only its own cluster (its Pods are still reachable by address). ClusterIPs, Deployment names, and Service CIDRs may differ between clusters.

**9. B.** Exports reach every cluster of the cluster set that has the namespace (namespace sameness). The ServiceImport carries the merged ports and backends, and CoreDNS's `multicluster` plugin answers for `clusterset.local`.

**10. C.** Both spread a service over clusters, and Cilium implements ServiceImports on top of its global service machinery. Global services keep the ordinary `cluster.local` name; the MCS API adds a separate `clusterset.local` name and works the same with Cilium, GKE, Submariner, and others.

**11. A.** Istio's multi-network setups put an east-west gateway in each network; it accepts the mesh's mTLS traffic from other networks (port 15443, or HBONE on 15008 in ambient mode) and forwards it to local endpoints. Each cluster's `istiod` learns the remote endpoints, and a shared root CA makes identities trusted everywhere.

**12.**

```bash
cilium clustermesh connect --context east --destination-context west
cilium clustermesh status --context east --wait
cilium clustermesh status --context west --wait
kubectl --context west -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep ClusterMesh
```

Connecting once joins both directions. If the connection fails, run `cilium-dbg troubleshoot clustermesh` in an agent: it checks DNS, reachability, TLS, and etcd access to each remote cluster.

**13.**

```bash
for c in east west; do
  kubectl --context "$c" -n shop annotate service checkout \
    service.cilium.io/global=true service.cilium.io/affinity=local --overwrite
done
kubectl --context east -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list
```

Both clusters need both annotations. Test the failover by scaling `east`'s Deployment to zero: `east`'s clients then reach `west`.

**14.**

```bash
kubectl --context west -n catalog apply -f - <<'EOF'
apiVersion: multicluster.x-k8s.io/v1beta1
kind: ServiceExport
metadata:
  name: search
EOF
kubectl --context east -n catalog get serviceimports
kubectl --context east -n catalog run t --rm -it --image=nicolaka/netshoot:v0.14 --restart=Never -- \
  curl -s http://search.catalog.svc.clusterset.local
```

The namespace `catalog` must exist in `east`. If the name does not resolve, check that CoreDNS has the `multicluster clusterset.local` plugin (Cilium's `clustermesh.mcsapi.corednsAutoConfigure` adds it).

</details>

<!-- QUESTIONS:END -->

## Further reading

- Cilium documentation: [Setting up Cluster Mesh](https://docs.cilium.io/en/stable/network/clustermesh/clustermesh/)
- Cilium documentation: [Load-balancing & Service Discovery](https://docs.cilium.io/en/stable/network/clustermesh/services/)
- Cilium documentation: [Multi-Cluster Services API](https://docs.cilium.io/en/stable/network/clustermesh/mcsapi/)
- Kubernetes enhancement proposal: [KEP-1645, Multi-Cluster Services API](https://github.com/kubernetes/enhancements/tree/master/keps/sig-multicluster/1645-multi-cluster-services-api)
- Istio documentation: [Install Multicluster](https://istio.io/latest/docs/setup/install/multicluster/)
