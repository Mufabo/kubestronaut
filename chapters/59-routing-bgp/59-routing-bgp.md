# Chapter 59: Routing to expose networks: BGP and L2 announcements

> **Exams:** CKNE · D3 Advanced Traffic Management (Implementing Routing to Expose Networks)
> **Difficulty:** Advanced
> **Time:** ~60 min reading, ~45 min lab
> **Lab tier:** 1 (kind, profile `cilium-kpr`, plus an FRR router container)
> **Prerequisites:** Chapter 39 (ARP), Chapter 41 (routing), Chapter 53 (LoadBalancer Services and LB-IPAM)

## Learning objectives

After this chapter you can:

- Explain why the networks around a cluster do not know its Pod and Service addresses, and the two ways to tell them
- Explain BGP from scratch: autonomous systems, peers and sessions, advertisements, AS paths, and multipath
- Peer every node with a router using Cilium's BGP control plane, and advertise Pod CIDRs and LoadBalancer addresses
- Read BGP state on both ends: Cilium's node configs and the router's tables
- Announce LoadBalancer addresses on the local network with L2 announcements, and find the node that answers
- Choose between L2 announcements and BGP for a given network

## Concepts

### The problem: addresses nobody else knows

Chapter 53 gave LoadBalancer Services addresses from a pool, and Chapter 57's
Gateways used them. Inside the cluster those addresses work at once, because
Cilium's eBPF programs know them. Outside, a router sees a packet for
`10.59.0.0` and looks in its routing table (Chapter 41): nothing matches but
the default route, and the packet goes the wrong way. The same is true for Pod
addresses: each node's Pod CIDR exists only inside the cluster.

Somebody has to tell the network where those addresses live. There are two
ways:

- Answer ARP for them. If the address belongs to the network the nodes
  are on, a node can simply reply to ARP requests for it (Chapter 39), so
  hosts on that network send its packets to that node. Cilium calls this an
  **L2 announcement**.
- Tell the routers. For addresses outside the local network, the nodes
  can tell the routers, with a routing protocol, which node to send each
  prefix to. In data centers and at cloud providers, that protocol is BGP.

### BGP from scratch

Static routes (Chapter 41) are typed in by hand and never change by
themselves. A **routing protocol** lets routers tell each other which
addresses they can reach, so routes appear, move, and disappear as the network
changes. The **Border Gateway Protocol** (**BGP**) is the routing protocol of
the internet, and the most common way for a Kubernetes cluster to talk to the
routers around it.

BGP thinks in **autonomous systems**: networks run by one organization with
one routing policy, each identified by an **AS number** (**ASN**). The
internet's big networks have public ASNs; numbers from 64512 to 65534 are
private, free for use inside an organization, much like private IP addresses.
In this chapter the router is AS 65000 and the cluster is AS 65010.

Two BGP routers that talk to each other are **peers** (or neighbors). They
open a **BGP session**: a TCP connection to port 179, over which they send:

- an OPEN message, with their ASN and settings, once;
- UPDATE messages, which **advertise** prefixes ("I can reach `10.244.1.0/24`,
  send it to me") or **withdraw** them;
- KEEPALIVE messages every 30 seconds by default. If nothing arrives for the
  **hold time** (90 seconds by default), the session is declared dead, and
  every route learned over it is removed.

Each advertised prefix carries attributes. Two matter most:

- the next hop (Chapter 41): the address to send packets for the prefix to;
- the **AS path**: the list of autonomous systems the advertisement has
  passed through. A router that sees its own ASN in the path drops the route,
  which prevents loops, and shorter paths are preferred.

A session between different autonomous systems is **eBGP**; one inside the
same AS is **iBGP**, with slightly different rules. A router keeps everything
it learned in its BGP table (its **RIB**, routing information base), picks the
best path per prefix, and installs it in its routing table. If several paths
are equally good and the router allows it, it installs all of them and spreads
traffic over them: **ECMP**, equal-cost multipath.

In a data center, each rack usually has a **top-of-rack** (ToR) switch that
also routes, and every server in the rack peers with it. A Kubernetes node is
then just another BGP speaker on that switch.

### Cilium's BGP control plane

With `bgpControlPlane.enabled=true` (the lab profile turns it on), the Cilium
agent on each selected node runs a BGP speaker. Four resources, all
`cilium.io/v2`, configure it:

- `CiliumBGPClusterConfig`: which nodes (a `nodeSelector`, or all), their
  local ASN, and their peers: each peer's address, ASN, and peer config.
- `CiliumBGPPeerConfig`: how to talk to a peer: timers, the address
  families (IPv4 unicast, IPv6 unicast), and which advertisements to send, by
  label.
- `CiliumBGPAdvertisement`: what to advertise. `PodCIDR` advertises each
  node's own Pod CIDR, with the node as next hop. `Service` advertises Service
  addresses (`LoadBalancerIP`, `ClusterIP`, `ExternalIP`), for Services that
  match a label selector.
- `CiliumBGPNodeConfig`: created by the operator for each selected node, with
  the result in its `status`: every peer's session state, timers, and route
  counts. (`CiliumBGPNodeConfigOverride` sets per-node values such as the
  router ID.)

A LoadBalancer address is advertised as a `/32` by every node, so the router
gets one path per node and, with multipath, spreads clients over all of them;
Cilium on whichever node receives a connection forwards it to an endpoint, as
for any LoadBalancer traffic. With `externalTrafficPolicy: Local` (Chapter
55), only the nodes with a local endpoint advertise the address.

Cilium only advertises. It does not install the routes it learns from its
peers, so the nodes' own routing tables do not change. The replies from a
Pod go out through the node's normal default route.

### L2 announcements

When the LoadBalancer addresses come from the nodes' own network, no router is
needed: one node answers ARP for each address. A
`CiliumL2AnnouncementPolicy` (`cilium.io/v2alpha1`) chooses which Services
(`serviceSelector`), which nodes (`nodeSelector`), which interfaces, and which
kinds of address (`loadBalancerIPs`, `externalIPs`).

For each address, the nodes elect one answerer with a Kubernetes **Lease**, an
object that one holder renews every few seconds; the lease
`cilium-l2announce-<namespace>.<service>` in `kube-system` names the node that
answers ARP. If that node fails, its lease expires and another node takes over
and announces itself. That is also the limit: all traffic for the address
enters the cluster through one node at a time, and L2 announcements work only
on the network the nodes share. The feature needs Cilium's kube-proxy
replacement.

| | L2 announcements | BGP |
| --- | --- | --- |
| Works across | one shared network (one broadcast domain) | routed networks |
| Needs | nothing from the network | routers that peer with the nodes |
| Traffic enters through | one node per address, chosen by a lease | every advertising node (ECMP) |
| Failover | the lease moves (seconds) | the route is withdrawn, or the hold time runs out |
| Pod CIDRs | no | yes |

> **Why this matters for Kubernetes:** a LoadBalancer address is only useful
> where the network knows how to reach it. On a cloud, the cloud's load
> balancer does that; on bare metal, BGP or L2 announcements are what make
> `EXTERNAL-IP` mean anything outside the cluster.

### Packet walk: a client reaches a LoadBalancer address over BGP

`visitor` (`172.18.59.250`) has a route for `10.59.0.0/24` via the router
`edge` (`172.18.59.253`). The three nodes advertised `10.59.0.0/32`, the
address of `web-bgp`.

```mermaid
sequenceDiagram
    participant V as visitor (172.18.59.250)
    participant R as router edge (AS 65000)
    participant N as kbook-worker2 (172.18.0.3, AS 65010)
    participant P as web Pod
    Note over R,N: earlier: BGP UPDATE from every node:<br>10.59.0.0/32, next hop = the node, AS path 65010
    V->>R: SYN 172.18.59.250 → 10.59.0.0:80 (route via 172.18.59.253)
    Note over R: routing table: 10.59.0.0 has three next hops (ECMP)<br>this connection hashes to 172.18.0.3
    R->>N: same packet, sent to kbook-worker2's MAC address
    Note over N: Cilium: a LoadBalancer address, pick an endpoint
    N->>P: SYN to a web Pod (through the tunnel if it runs elsewhere)
    P->>N: SYN-ACK
    N->>V: SYN-ACK 10.59.0.0:80 → 172.18.59.250, sent directly (same network)
```

*Text description:* the visitor sends its packet to its router, as its route
says. The router learned the address from all three nodes over BGP, installed
all three paths, and picks one per connection by hashing its addresses and
ports. The chosen node's Cilium translates the address to a web Pod, as for
any LoadBalancer traffic. The reply does not need the router: the node and the
visitor share the kind network, so the node sends it straight back. Routes
that differ in each direction are normal, as long as nothing in between keeps
state.

## Guided walkthrough

The walkthrough needs the `cilium-kpr` cluster (`make cluster PROFILE=cilium-kpr`),
whose Cilium has the BGP control plane turned on. It starts an FRR router,
`ch59-edge`, and a client, `ch59-visitor`, on the kind network, at fixed
addresses: `172.18.59.253` and `172.18.59.250`.

### Step 1: The cluster's addresses

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,ADDRESS:.status.addresses[0].address,PODCIDR:.spec.podCIDR
kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.enable-bgp-control-plane}'; echo
kubectl api-resources --api-group=cilium.io | grep -i bgp
```

```text
NAME                  ADDRESS      PODCIDR
kbook-control-plane   172.18.0.2   10.244.0.0/24
kbook-worker          172.18.0.4   10.244.2.0/24
kbook-worker2         172.18.0.3   10.244.1.0/24
true
ciliumbgpadvertisements            cbgpadvert                          cilium.io/v2         false        CiliumBGPAdvertisement
ciliumbgpclusterconfigs            cbgpcluster                         cilium.io/v2         false        CiliumBGPClusterConfig
ciliumbgpnodeconfigoverrides       cbgpnodeoverride                    cilium.io/v2         false        CiliumBGPNodeConfigOverride
ciliumbgpnodeconfigs               cbgpnode                            cilium.io/v2         false        CiliumBGPNodeConfig
ciliumbgppeerconfigs               cbgppeer                            cilium.io/v2         false        CiliumBGPPeerConfig
```

### Step 2: A router

FRRouting (FRR) is an open-source routing suite that runs BGP and other
protocols on Linux; network vendors' switches speak the same protocol.
[`manifests/frr/frr.conf`](manifests/frr/frr.conf) makes the router AS 65000
and lets any address on the kind network in AS 65010 open a session (`bgp
listen range`), with up to eight equal paths per prefix (`maximum-paths 8`):

```bash
docker create --name ch59-edge --network kind --ip 172.18.59.253 --privileged \
  --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.conf.all.send_redirects=0 \
  quay.io/frrouting/frr:10.5.1 >/dev/null
docker cp chapters/59-routing-bgp/manifests/frr/. ch59-edge:/etc/frr/
docker start ch59-edge
docker exec ch59-edge vtysh -c 'show bgp summary'
```

```text
ch59-edge
% No BGP neighbors found in VRF default
```

`vtysh` is FRR's shell, with commands much like a hardware router's.

### Step 3: Peering

[`manifests/peering.yaml`](manifests/peering.yaml) is a CiliumBGPClusterConfig
(every node, AS 65010, one peer: the router) and a CiliumBGPPeerConfig (IPv4
unicast, advertisements labelled `advertise: demo`):

```bash
kubectl apply -f chapters/59-routing-bgp/manifests/peering.yaml
kubectl get ciliumbgpnodeconfigs
kubectl get ciliumbgpnodeconfig kbook-worker -o jsonpath='{range .status.bgpInstances[*].peers[*]}{.name} {.peerAddress} {.peeringState} {.routeCount}{"\n"}{end}'
docker exec ch59-edge vtysh -c 'show bgp summary'
```

```text
NAME                  AGE
kbook-control-plane   15s
kbook-worker          15s
kbook-worker2         15s
edge 172.18.59.253 established [{"advertised":0,"afi":"ipv4","received":0,"safi":"unicast"}]

Neighbor        V         AS   MsgRcvd   MsgSent   TblVer  InQ OutQ  Up/Down State/PfxRcd   PfxSnt Desc
*172.18.0.2     4      65010         2         3        0    0    0 00:00:14            0        0 N/A
*172.18.0.3     4      65010         2         3        0    0    0 00:00:14            0        0 N/A
*172.18.0.4     4      65010         2         3        0    0    0 00:00:14            0        0 N/A

Total number of neighbors 3
* - dynamic neighbor
```

Three sessions, established, but nothing advertised yet (`PfxRcd 0`): the
peer config asks for advertisements labelled `advertise: demo`, and none
exists. The agent's own view:

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg shell -- bgp/peers
```

```text
Instance   Peer   Session State   Uptime   Family         Received   Accepted   Advertised
demo       edge   established     14s      ipv4-unicast   0          0          0
```

### Step 4: Advertise Pod CIDRs

[`manifests/advertise.yaml`](manifests/advertise.yaml) advertises each node's
Pod CIDR, and the LoadBalancer addresses of Services labelled `bgp: announce`:

```bash
kubectl apply -f chapters/59-routing-bgp/manifests/advertise.yaml
docker exec ch59-edge vtysh -c 'show ip bgp'
docker exec ch59-edge ip route
```

```text
     Network          Next Hop            Metric LocPrf Weight Path
 *>  10.244.0.0/24    172.18.0.2                             0 65010 i
 *>  10.244.1.0/24    172.18.0.3                             0 65010 i
 *>  10.244.2.0/24    172.18.0.4                             0 65010 i

Displayed 3 routes and 3 total paths
default via 172.18.0.1 dev eth0
10.244.0.0/24 nhid 13 via 172.18.0.2 dev eth0 proto bgp metric 20
10.244.1.0/24 nhid 14 via 172.18.0.3 dev eth0 proto bgp metric 20
10.244.2.0/24 nhid 15 via 172.18.0.4 dev eth0 proto bgp metric 20
172.18.0.0/16 dev eth0 proto kernel scope link src 172.18.59.253
```

The BGP table lists each Pod CIDR with its node as next hop and AS path
`65010`; FRR installed them into the router's routing table (`proto bgp`).
Now start the app and a client whose routes for Pods and Services point at the
router:

```bash
kubectl apply -f chapters/59-routing-bgp/manifests/web.yaml
kubectl -n demo get pods -o wide
docker run -d --name ch59-visitor --network kind --ip 172.18.59.250 --cap-add NET_ADMIN nicolaka/netshoot:v0.14 sleep infinity >/dev/null
docker exec ch59-visitor ip route add 10.244.0.0/16 via 172.18.59.253
docker exec ch59-visitor ip route add 10.59.0.0/24 via 172.18.59.253
docker exec ch59-visitor curl -s http://10.244.1.140:8080/hostname; echo
docker exec ch59-visitor curl -s http://10.244.1.140:8080/clientip; echo
```

```text
NAME                   READY   STATUS    RESTARTS   AGE   IP             NODE            NOMINATED NODE   READINESS GATES
web-5b466c4c44-b7x4l   1/1     Running   0          11s   10.244.1.140   kbook-worker2   <none>           <none>
web-5b466c4c44-vzq9h   1/1     Running   0          11s   10.244.2.15    kbook-worker    <none>           <none>
web-5b466c4c44-b7x4l
172.18.59.250:49244
```

A machine outside the cluster reached a Pod by its own address, and the Pod
saw the real client: no NAT on the way in.

### Step 5: A LoadBalancer address over BGP

[`manifests/web.yaml`](manifests/web.yaml) also created `web-bgp`, labelled
`bgp: announce`, with an address from the pool `demo-bgp` (`10.59.0.0/24`):

```bash
kubectl -n demo get services
docker exec ch59-edge vtysh -c 'show ip bgp 10.59.0.0/32'
docker exec ch59-edge ip route show 10.59.0.0
```

```text
NAME      TYPE           CLUSTER-IP      EXTERNAL-IP   PORT(S)        AGE
web-bgp   LoadBalancer   10.96.209.195   10.59.0.0     80:31676/TCP   19s
web-l2    LoadBalancer   10.96.241.7     172.18.59.0   80:32520/TCP   19s
BGP routing table entry for 10.59.0.0/32, version 5
Paths: (3 available, best #1, table default)
  Advertised to peers:
  172.18.0.2 172.18.0.3 172.18.0.4
  65010
    172.18.0.3 from 172.18.0.3 (172.18.0.3)
      Origin IGP, valid, external, multipath, best (Older Path)
      Last update: Sat Nov 28 19:36:41 2026
  65010
    172.18.0.2 from 172.18.0.2 (172.18.0.2)
      Origin IGP, valid, external, multipath
      Last update: Sat Nov 28 19:36:41 2026
  65010
    172.18.0.4 from 172.18.0.4 (172.18.0.4)
      Origin IGP, valid, external, multipath
      Last update: Sat Nov 28 19:36:41 2026
10.59.0.0 nhid 24 proto bgp metric 20
	nexthop via 172.18.0.2 dev eth0 weight 1
	nexthop via 172.18.0.3 dev eth0 weight 1
	nexthop via 172.18.0.4 dev eth0 weight 1
```

Three paths, all `external` (eBGP) and `multipath`, so the routing table has
one route with three next hops: ECMP. (The pool's first address, `10.59.0.0`,
is a valid host address for a `/32`.) The client reaches `web` through it:

```bash
for i in 1 2 3 4 5 6; do docker exec ch59-visitor curl -s http://10.59.0.0/hostname; echo; done | sort | uniq -c
```

```text
      1 web-5b466c4c44-b7x4l
      5 web-5b466c4c44-vzq9h
```

### Step 6: An address with L2 announcements

`web-l2` has an address from the pool `demo-l2`, `172.18.59.0/28`, which is
part of the kind network; the policy `demo` announces it on `eth0`. Find the
lease, and ask the network who has the address:

```bash
kubectl -n kube-system get leases | grep l2announce
docker exec ch59-visitor ip route get 172.18.59.0
docker exec ch59-visitor arping -c 1 -I eth0 172.18.59.0
for n in kbook-control-plane kbook-worker kbook-worker2; do echo $n $(docker inspect -f '{{.NetworkSettings.Networks.kind.MacAddress}}' $n); done
docker exec ch59-visitor curl -s http://172.18.59.0/hostname; echo
docker exec ch59-edge vtysh -c 'show ip bgp 172.18.59.0/32'
```

```text
cilium-l2announce-demo.web-l2          kbook-worker                                                                22s
172.18.59.0 dev eth0 src 172.18.59.250 uid 0
    cache
ARPING 172.18.59.0 from 172.18.59.250 eth0
Unicast reply from 172.18.59.0 [CA:F6:DB:0C:A2:9B]  0.596ms
Sent 1 probes (1 broadcast(s))
Received 1 response(s)
kbook-control-plane 22:51:09:ef:59:62
kbook-worker ca:f6:db:0c:a2:9b
kbook-worker2 6e:d1:7b:ac:76:eb
web-5b466c4c44-vzq9h
% Network not in table
```

The address is on the client's own network (no gateway in `ip route get`), so
the client asks by ARP, and the answer carries `kbook-worker`'s MAC address:
the lease holder. The router never heard of this address; it needs no
routing at all.

Clean up:

```bash
kubectl delete namespace demo
kubectl delete -f chapters/59-routing-bgp/manifests/web.yaml -f chapters/59-routing-bgp/manifests/advertise.yaml -f chapters/59-routing-bgp/manifests/peering.yaml --ignore-not-found
docker rm -f ch59-edge ch59-visitor
```

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `kubectl get ciliumbgpnodeconfigs -o yaml` | each node's BGP sessions: state, timers, route counts |
| `kubectl get ciliumbgpclusterconfig <name> -o yaml` | the status conditions (`NoMatchingNode`, `MissingPeerConfigs`) |
| `cilium-dbg shell -- bgp/peers` (in an agent) | that node's sessions |
| `vtysh -c 'show bgp summary'` (FRR) | the router's neighbors, state, and prefixes received |
| `vtysh -c 'show ip bgp'`, `vtysh -c 'show ip bgp <prefix>'` | the router's BGP table, and every path for one prefix |
| `ip route show <prefix>` (on the router) | what was installed, with ECMP next hops |
| `kubectl -n kube-system get leases \| grep l2announce` | which node answers ARP for each L2-announced Service |
| `arping -I eth0 <address>` | who answers ARP for an address, by MAC |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=59
```

The lab runs on the `cilium-kpr` profile. Outside the cluster, on the kind
network:

- `ch59-router`: an FRR router at `172.18.59.254`, AS 65000. It accepts BGP sessions from AS 65010 on the kind network, and installs up to eight equal paths per prefix. Ask it with `docker exec ch59-router vtysh -c '<command>'`.
- `ch59-client`: a netshoot container at `172.18.59.251`, whose routes for `10.244.0.0/16` (Pods) and `10.59.0.0/24` (Services) point at the router. Test with `docker exec ch59-client curl ...`.

In the namespace `ch59-bgp`, the Deployment `web` runs two test servers on
port 8080. Type `make check CH=59` after each task. Solutions:
`chapters/59-routing-bgp/lab/solutions.md`.

### Task 1: Peer with the router

- A CiliumBGPClusterConfig `ch59` for every node: local ASN `65010`, one peer at `172.18.59.254` with ASN `65000`, which uses the peer config `ch59`
- A CiliumBGPPeerConfig `ch59`: family IPv4 unicast, sending the advertisements labelled `advertise: ch59`
- Every node's session to the router is established, and the router has three established sessions

### Task 2: Advertise the Pod CIDRs

- A CiliumBGPAdvertisement labelled `advertise: ch59` advertises each node's Pod CIDR
- The router has a route for each node's Pod CIDR, via that node
- `ch59-client` gets an answer from a `web` Pod at the Pod's own address, port 8080

### Task 3: A LoadBalancer address over BGP

- A CiliumLoadBalancerIPPool `ch59-bgp-pool` with the block `10.59.0.0/24`, for Services labelled `bgp: announce`
- A Service `web-bgp` in `ch59-bgp`, labelled `bgp: announce`: type `LoadBalancer`, port 80, to the `web` Pods on 8080
- Its address is advertised to the router (the router has a route for it), and `ch59-client` gets an answer from `web` through it

### Task 4: A LoadBalancer address with ARP

- A CiliumLoadBalancerIPPool `ch59-l2-pool` with the block `172.18.59.0/28`, for Services labelled `l2: announce`
- A CiliumL2AnnouncementPolicy `ch59-l2` that announces the LoadBalancer addresses of Services labelled `l2: announce`
- A Service `web-l2` in `ch59-bgp`, labelled `l2: announce`: type `LoadBalancer`, port 80, to the `web` Pods on 8080
- `ch59-client` gets an answer from `web` through its address

### Task 5: Who answers

- `/tmp/kbook/ch59/l2-node` contains the name of the node that answers ARP for `web-l2`'s address

## Exam tips

> **Exam tip:** Check BGP from both ends. On the cluster,
> `kubectl get ciliumbgpnodeconfigs -o yaml` shows each node's session state;
> on the router, `show bgp summary` and `show ip bgp`. A session that is up
> but sends nothing usually means the peer config's advertisement selector
> matches no CiliumBGPAdvertisement.

> **Exam tip:** Three labels must line up for a Service to be advertised: the
> peer config selects advertisements by label, the advertisement selects
> Services by label, and a pool's `serviceSelector` decides whether the
> Service gets an address at all.

> **Exam tip:** The Cilium documentation's BGP pages have complete examples of
> all four resources. Copy them and change ASNs, addresses, and labels.

> **Exam tip:** For L2 announcements, the lease name is
> `cilium-l2announce-<namespace>.<service>`; its holder is the node to look
> at (or capture on) when the address does not answer.

## Common mistakes

- **Swapping the ASNs.** `localASN` is the cluster's, `peerASN` the
  router's; the router must expect the cluster's ASN from the nodes' addresses.
- **An advertisement without the peer config's label.** The session comes up
  and advertises nothing.
- **A pool without a matching Service selector, or two pools overlapping.**
  The Service stays `<pending>`; the second of two overlapping pools is marked
  as conflicting.
- **Expecting the nodes to learn routes over BGP.** Cilium only advertises; it
  does not install the routes its peers send.
- **L2 announcements for addresses outside the nodes' network.** Nobody sends
  ARP for an address their routing table puts behind a router; use BGP.
- **Expecting load spreading from L2 announcements.** One node answers for
  each address; BGP with ECMP spreads traffic over nodes.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` A LoadBalancer Service has the address `10.59.0.4`, and Pods in the cluster reach it. A server in another rack cannot. Why?

- **A.** The Service has no endpoints
- **B.** The routers outside the cluster have no route for `10.59.0.4`, so the server's packets follow the default route elsewhere
- **C.** LoadBalancer addresses only work for UDP
- **D.** kube-proxy is missing

**2.** `CKNE` What is an autonomous system in BGP?

- **A.** A router that needs no configuration
- **B.** A network under one organization's control with one routing policy, identified by an AS number
- **C.** A Kubernetes cluster with its own control plane
- **D.** A group of IP addresses on one switch

**3.** `CKNE` A router stops receiving KEEPALIVE messages from a BGP peer. What happens, and when?

- **A.** Nothing; routes stay until someone removes them
- **B.** When the hold time (90 seconds by default) runs out, the session is declared down and every route learned over it is removed
- **C.** The router retries the TCP connection forever, keeping the routes
- **D.** The routes move to the peer with the shortest AS path

**4.** `CKNE` What does the AS path of a BGP route do?

- **A.** It lists the routers' IP addresses hop by hop
- **B.** It lists the autonomous systems the advertisement passed through; routers reject routes that contain their own ASN, which prevents loops, and prefer shorter paths
- **C.** It encrypts the route
- **D.** It sets the route's next hop

**5.** `CKNE` Which Cilium resource says which nodes run BGP, with which local ASN, and which peers they connect to?

- **A.** CiliumBGPAdvertisement
- **B.** CiliumBGPPeerConfig
- **C.** CiliumBGPClusterConfig
- **D.** CiliumBGPNodeConfig

**6.** `CKNE` Every node's BGP session to the router is established, but the router receives no prefixes. What is the most likely cause?

- **A.** The router's ASN is wrong
- **B.** No CiliumBGPAdvertisement carries the labels that the CiliumBGPPeerConfig's `advertisements` selector asks for
- **C.** The nodes have no Pod CIDRs
- **D.** TCP port 179 is blocked

**7.** `CKNE` The router shows the LoadBalancer address `10.59.0.0/32` with three paths, one per node, all marked multipath. What happens to client traffic?

- **A.** It all goes to the first node
- **B.** The router spreads connections over the three nodes (ECMP), and each node's Cilium forwards them to an endpoint
- **C.** It is sent to all three nodes at once
- **D.** It is dropped because the routes conflict

**8.** `CKNE` How does Cilium decide which node answers ARP for an L2-announced LoadBalancer address?

- **A.** Every node answers
- **B.** The node with the lowest IP address
- **C.** The nodes compete for a Kubernetes Lease (`cilium-l2announce-<namespace>.<service>`); the holder answers, and another node takes over when the lease expires
- **D.** The node that runs the most endpoints

**9.** `CKNE` Your nodes and clients share one network, and you have no routers that speak BGP. Which option exposes LoadBalancer addresses?

- **A.** BGP with `PodCIDR` advertisements
- **B.** L2 announcements with a pool from the shared network's address range
- **C.** Static routes on every node
- **D.** A NodePort Service only

**10.** `CKNE` Which statement about Cilium's BGP control plane is true?

- **A.** It installs every route its peers send into the nodes' routing tables
- **B.** It advertises routes (Pod CIDRs, Service addresses) to its peers, and does not install routes it learns from them
- **C.** It replaces the cluster's CNI routing between nodes
- **D.** It only works with IPv6

**11. (Task)** `CKNE` Peer every node labelled `rack=r1` (AS 64600) with the top-of-rack router `10.1.1.1` (AS 64500), advertising the nodes' Pod CIDRs.

**12. (Task)** `CKNE` Give LoadBalancer Services labelled `expose: bgp` addresses from `198.51.100.0/27`, and advertise those addresses to the existing peers, whose peer config selects advertisements labelled `advertise: tor`.

**13. (Task)** `CKNE` Announce the LoadBalancer addresses of Services labelled `l2=yes` with ARP on the nodes' interface `eth0`, from the pool `192.168.10.200/29` on that network, and find which node answers for the Service `web` in namespace `shop`.

<details>
<summary>Answers</summary>

**1. B.** Inside the cluster, Cilium knows the address. Outside, only routes make it reachable: the nodes must tell the network, with BGP, or answer ARP for it if it lies on their own network (L2 announcements).

**2. B.** BGP exchanges routes between autonomous systems. ASNs 64512 to 65534 are private, for use inside an organization, like the cluster (65010) and the router (65000) in this chapter.

**3. B.** KEEPALIVEs are sent every 30 seconds by default; the hold time is how long a router waits before treating the peer as dead. Then its routes are withdrawn, and traffic moves to other paths, such as the other nodes advertising the same address.

**4. B.** Each AS prepends its number when it passes an advertisement on. A route that comes back to an AS it already visited is dropped. The next hop is a separate attribute: the address to send packets to.

**5. C.** The cluster config selects nodes and lists peers with their addresses, ASNs, and peer config. The peer config sets timers, families, and which advertisements to send; the advertisement says what to advertise; the node config is created by the operator per node and carries the resulting status.

**6. B.** A wrong ASN or a blocked port prevents the session itself. An established session that sends nothing means the peer config selects no advertisement: compare its `advertisements.matchLabels` with the advertisements' labels.

**7. B.** Equal-cost paths are installed together; the router picks one per connection, usually by hashing addresses and ports, so a connection stays on one node. With `externalTrafficPolicy: Local`, only nodes with a local endpoint advertise the address.

**8. C.** Only one node may answer, or clients would see the address move between MAC addresses. The lease elects it and moves on failure. All traffic for that address therefore enters through one node at a time.

**9. B.** L2 announcements need nothing from the network, only that clients and nodes share a broadcast domain and the pool's addresses come from it. BGP needs a router to peer with.

**10. B.** Cilium uses BGP to tell the network about the cluster. Routing between nodes stays as configured (tunnel or native routing), and replies leave through each node's normal routes.

**11.**

```yaml
apiVersion: cilium.io/v2
kind: CiliumBGPClusterConfig
metadata:
  name: rack-r1
spec:
  nodeSelector:
    matchLabels:
      rack: r1
  bgpInstances:
    - name: r1
      localASN: 64600
      peers:
        - name: tor
          peerASN: 64500
          peerAddress: 10.1.1.1
          peerConfigRef:
            name: tor
---
apiVersion: cilium.io/v2
kind: CiliumBGPPeerConfig
metadata:
  name: tor
spec:
  families:
    - afi: ipv4
      safi: unicast
      advertisements:
        matchLabels:
          advertise: tor
---
apiVersion: cilium.io/v2
kind: CiliumBGPAdvertisement
metadata:
  name: tor
  labels:
    advertise: tor
spec:
  advertisements:
    - advertisementType: PodCIDR
```

Check with `kubectl get ciliumbgpnodeconfigs -o yaml` (`peeringState: established`) and on the router.

**12.**

```yaml
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: public
spec:
  blocks:
    - cidr: 198.51.100.0/27
  serviceSelector:
    matchLabels:
      expose: bgp
---
apiVersion: cilium.io/v2
kind: CiliumBGPAdvertisement
metadata:
  name: public-services
  labels:
    advertise: tor
spec:
  advertisements:
    - advertisementType: Service
      service:
        addresses: [LoadBalancerIP]
      selector:
        matchLabels:
          expose: bgp
```

The new advertisement carries the label the peer config already selects, so it is sent on the existing sessions.

**13.**

```yaml
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: lan
spec:
  blocks:
    - cidr: 192.168.10.200/29
  serviceSelector:
    matchLabels:
      l2: "yes"
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: lan
spec:
  serviceSelector:
    matchLabels:
      l2: "yes"
  interfaces: ["^eth0$"]
  loadBalancerIPs: true
```

```bash
kubectl -n kube-system get lease cilium-l2announce-shop.web -o jsonpath='{.spec.holderIdentity}'; echo
```

`"yes"` is quoted: an unquoted `yes` is a boolean in YAML, and labels must be strings.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Cilium documentation: [BGP Control Plane](https://docs.cilium.io/en/stable/network/bgp-control-plane/bgp-control-plane/), its configuration and operation pages
- Cilium documentation: [L2 Announcements / L2 Aware LB](https://docs.cilium.io/en/stable/network/l2-announcements/) and [LoadBalancer IP Address Management](https://docs.cilium.io/en/stable/network/lb-ipam/)
- FRRouting documentation: [BGP](https://docs.frrouting.org/en/latest/bgp.html)
- RFC 4271: [A Border Gateway Protocol 4 (BGP-4)](https://datatracker.ietf.org/doc/html/rfc4271)
