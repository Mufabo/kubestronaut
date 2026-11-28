# Chapter 60: Egress gateways

> **Exams:** CKNE · D3 Advanced Traffic Management (Configuring Egress Gateways for Cluster Exit Traffic)
> **Difficulty:** Intermediate
> **Time:** ~40 min reading, ~40 min lab
> **Lab tier:** 1 (kind, profile `cilium-kpr`)
> **Prerequisites:** Chapter 41 (SNAT and masquerading), Chapter 49 (Cilium), Chapter 54 (Cilium's kube-proxy replacement)

## Learning objectives

After this chapter you can:

- Explain which source address Pod traffic has when it leaves the cluster, and why that is a problem for firewalls and partners
- Send chosen Pods' traffic to chosen destinations out through one gateway node, with a fixed egress address
- Exclude destinations from an egress policy, and pick the gateway's address by IP or by interface
- Read the egress state on each node, and recognize what happens when no gateway is available
- Explain where a service mesh's egress gateway differs

## Concepts

### Who is calling? The source address of Pod traffic

A Pod's address comes from its node's Pod CIDR, which the networks outside the
cluster do not know (Chapter 59). So when a Pod calls a server outside the
cluster, its node masquerades the connection (Chapter 41): the server sees the
node's address, and replies to the node, which translates them back. In the
lab cluster, Cilium does this masquerading in eBPF (`enable-bpf-masquerade`).

That is fine until someone outside cares who is calling. A payment provider
allows only a list of known addresses, a database behind a firewall accepts
one subnet, an audit wants to know which application connected. With
masquerading, the answer is "whichever node the Pod happened to run on": every
node's address must be allowed, every new node must be added, and any Pod on
any node looks the same.

### Egress gateways

An **egress gateway** fixes the exit. For chosen Pods and chosen
destinations, the traffic leaves the cluster through one gateway node, and
that node masquerades it to one chosen **egress IP**. Outside, the partner
sees one stable address, however many Pods there are and wherever they run.

In Cilium, a `CiliumEgressGatewayPolicy` (cluster-scoped, `cilium.io/v2`)
says:

- `selectors`: which Pods, by `podSelector` (with the special label
  `io.kubernetes.pod.namespace` for the namespace) or `namespaceSelector`
- `destinationCIDRs`: for which destinations; other traffic keeps the normal
  path
- `excludedCIDRs`: exceptions inside those destinations
- `egressGateway`: the gateway node, by `nodeSelector` (if several nodes
  match, the first by name), and the address: `egressIP` (an address that must
  already be configured on that node), or `interface` (the first IPv4 address
  of that interface), or neither (the address of the interface with the
  default route)

The egress IP is not created by Cilium: it must be assigned to the gateway
node's interface already, by whoever runs the node or its cloud. The feature
needs Cilium's kube-proxy replacement and its eBPF masquerading
(`egressGateway.enabled=true`, `bpf.masquerade=true`), which the `cilium-kpr`
profile has.

Two properties matter in practice:

- **It fails closed.** If no node matches the gateway selector, the selected
  traffic is dropped, not sent out the normal way with the wrong address.
- **It is not highly available by itself.** One node carries the traffic; if
  it goes down, the selected traffic stops until another node matches. The
  newer `egressGateways` field takes a list of gateway entries instead of one,
  for setups that need more than one gateway.

A service mesh (proxies next to every Pod, Chapter 61) can have an egress gateway too: Istio's is an Envoy
Deployment at the edge of the mesh that outbound traffic is routed through,
where it can apply layer 7 policy (which host names, which paths) and
originate TLS. It decides by HTTP host and is an application proxy; Cilium's
works at layer 3 on any protocol and only changes addresses.

> **Why this matters for Kubernetes:** "allow our cluster" is not an answer a
> firewall team can implement when every node is a possible source. An egress
> gateway turns a cluster's outbound traffic back into a short, stable list of
> addresses.

### Packet walk: a billing Pod calls a partner through the gateway

A billing Pod on `kbook-worker` (`10.244.2.107`) calls `172.18.60.110:8080`.
A policy sends the billing Pods' traffic to `172.18.60.0/24` through
`kbook-worker2` (`172.18.0.3`) as `172.18.60.60`.

```mermaid
sequenceDiagram
    participant P as billing Pod on kbook-worker (10.244.2.107)
    participant W as Cilium on kbook-worker
    participant G as Cilium on kbook-worker2 (gateway, 172.18.60.60)
    participant S as partner (172.18.60.110)
    P->>W: SYN 10.244.2.107 → 172.18.60.110:8080
    Note over W: egress map: source 10.244.2.107, destination in 172.18.60.0/24<br>gateway 172.18.0.3
    W->>G: through the VXLAN tunnel (still 10.244.2.107 → 172.18.60.110)
    Note over G: SNAT to the egress IP 172.18.60.60
    G->>S: SYN 172.18.60.60 → 172.18.60.110:8080
    S->>G: SYN-ACK to 172.18.60.60 (the gateway owns the address)
    Note over G: reverse the SNAT
    G->>W: through the tunnel, to 10.244.2.107
    W->>P: SYN-ACK
```

*Text description:* the Pod's packet would normally be masqueraded on its own
node. Instead, Cilium on that node finds a match in its egress map (this Pod,
this destination) and sends the packet unchanged through the tunnel to the
gateway node. The gateway masquerades it to the egress IP and sends it out.
The partner replies to the egress IP, which belongs to the gateway node's
interface, so the reply arrives there; the gateway reverses the translation
and tunnels it back to the Pod's node.

## Guided walkthrough

The walkthrough needs the `cilium-kpr` cluster (`make cluster PROFILE=cilium-kpr`).
Two test servers outside the cluster, on the kind network, answer `/clientip`
with the address they see: `ch60-shop-api` (`172.18.60.110`) and `ch60-metrics`
(`172.18.60.111`).

### Step 1: Without a policy

[`manifests/apps.yaml`](manifests/apps.yaml) starts two billing Pods (kept off
`kbook-worker2`, one on each other node) and a Pod `web`:

```bash
docker run -d --name ch60-shop-api --network kind --ip 172.18.60.110 registry.k8s.io/e2e-test-images/agnhost:2.66.1 netexec --http-port=8080 >/dev/null
docker run -d --name ch60-metrics --network kind --ip 172.18.60.111 registry.k8s.io/e2e-test-images/agnhost:2.66.1 netexec --http-port=8080 >/dev/null
kubectl apply -f chapters/60-egress-gateways/manifests/apps.yaml
kubectl get nodes -o custom-columns=NAME:.metadata.name,ADDRESS:.status.addresses[0].address
kubectl -n demo get pods -o wide
for p in $(kubectl -n demo get pods -o name); do echo "$p: $(kubectl -n demo exec $p -- curl -s -m 3 http://172.18.60.110:8080/clientip)"; done
```

```text
NAME                  ADDRESS
kbook-control-plane   172.18.0.2
kbook-worker          172.18.0.4
kbook-worker2         172.18.0.3
NAME                       READY   STATUS    RESTARTS   AGE   IP             NODE                  NOMINATED NODE   READINESS GATES
billing-67898c4689-dlrfz   1/1     Running   0          2s    10.244.0.140   kbook-control-plane   <none>           <none>
billing-67898c4689-tcswf   1/1     Running   0          2s    10.244.2.107   kbook-worker          <none>           <none>
web                        1/1     Running   0          2s    10.244.2.8     kbook-worker          <none>           <none>
pod/billing-67898c4689-dlrfz: 172.18.0.2:44496
pod/billing-67898c4689-tcswf: 172.18.0.4:46102
pod/web: 172.18.0.4:43442
```

Each Pod appears as its node: the two billing Pods with two different
addresses, and `web` the same as the billing Pod on its node.

### Step 2: A gateway node and its address

Choose `kbook-worker2` as the gateway, and give it the address the partner
will allow. On a real network this address comes from the network team; here,
add it to the node's interface by hand:

```bash
kubectl label node kbook-worker2 egress-gateway=true
docker exec kbook-worker2 ip address add 172.18.60.60/16 dev eth0
docker exec kbook-worker2 ip -br address show eth0
```

```text
node/kbook-worker2 labeled
eth0@if254       UP             172.18.0.3/16 172.18.60.60/16 fc00:f853:ccd:e793::3/64 fe80::6cd1:7bff:feac:76eb/64
```

### Step 3: The policy

[`manifests/egress.yaml`](manifests/egress.yaml) sends the billing Pods'
traffic to `172.18.60.0/24` through the labelled node as `172.18.60.60`, except
for the metrics server:

```bash
kubectl apply -f chapters/60-egress-gateways/manifests/egress.yaml
for p in $(kubectl -n demo get pods -o name); do echo "$p: $(kubectl -n demo exec $p -- curl -s -m 3 http://172.18.60.110:8080/clientip)  metrics: $(kubectl -n demo exec $p -- curl -s -m 3 http://172.18.60.111:8080/clientip)"; done
```

```text
ciliumegressgatewaypolicy.cilium.io/demo-billing created
pod/billing-67898c4689-dlrfz: 172.18.60.60:44508  metrics: 172.18.0.2:39544
pod/billing-67898c4689-tcswf: 172.18.60.60:58442  metrics: 172.18.0.4:54408
pod/web: 172.18.0.4:47682  metrics: 172.18.0.4:60888
```

Both billing Pods now reach the shop API as `172.18.60.60`, from two different
nodes. The metrics server, excluded, still sees each node; `web`, not
selected, is unchanged.

### Step 4: The egress map

The policy has no `status`; each agent's eBPF egress map shows what it does:

```bash
kubectl -n kube-system get pods -l k8s-app=cilium -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
kubectl -n kube-system exec pod/cilium-kwlwx -c cilium-agent -- cilium-dbg bpf egress list
kubectl -n kube-system exec pod/cilium-582lf -c cilium-agent -- cilium-dbg bpf egress list
```

```text
NAME           NODE
cilium-582lf   kbook-worker2
cilium-9g5c4   kbook-control-plane
cilium-kwlwx   kbook-worker
Source IP      Destination CIDR   Egress IP   Gateway IP      Egress Ifindex
10.244.0.140   172.18.60.111/32   0.0.0.0     Excluded CIDR   0
10.244.0.140   172.18.60.0/24     0.0.0.0     172.18.0.3      0
10.244.2.107   172.18.60.111/32   0.0.0.0     Excluded CIDR   0
10.244.2.107   172.18.60.0/24     0.0.0.0     172.18.0.3      0
Source IP      Destination CIDR   Egress IP      Gateway IP      Egress Ifindex
10.244.0.140   172.18.60.111/32   172.18.60.60   Excluded CIDR   0
10.244.0.140   172.18.60.0/24     172.18.60.60   172.18.0.3      0
10.244.2.107   172.18.60.111/32   172.18.60.60   Excluded CIDR   0
10.244.2.107   172.18.60.0/24     172.18.60.60   172.18.0.3      0
```

One line per selected Pod and destination. On `kbook-worker`, the map only
says where to send the packets: to the gateway `172.18.0.3`. On the gateway
itself, it also holds the egress IP to translate to.

### Step 5: No gateway

Take the label off the gateway, and try again:

```bash
kubectl label node kbook-worker2 egress-gateway-
kubectl -n demo exec billing-67898c4689-dlrfz -- curl -s -m 3 http://172.18.60.110:8080/clientip; echo "exit $?"
kubectl -n kube-system exec pod/cilium-kwlwx -c cilium-agent -- cilium-dbg bpf egress list
```

```text
node/kbook-worker2 unlabeled
exit 28
Source IP      Destination CIDR   Egress IP   Gateway IP      Egress Ifindex
10.244.0.140   172.18.60.111/32   0.0.0.0     Excluded CIDR   0
10.244.0.140   172.18.60.0/24     0.0.0.0     Not Found       0
10.244.2.107   172.18.60.111/32   0.0.0.0     Excluded CIDR   0
10.244.2.107   172.18.60.0/24     0.0.0.0     Not Found       0
```

`Not Found`: the policy still selects the traffic, but no node can be its
gateway, so the traffic is dropped and curl times out. Label the node again
(`kubectl label node kbook-worker2 egress-gateway=true`), and the Pod reaches
the shop API as `172.18.60.60` once more. Clean up:

```bash
kubectl delete -f chapters/60-egress-gateways/manifests/egress.yaml
kubectl label node kbook-worker2 egress-gateway-
docker exec kbook-worker2 ip address del 172.18.60.60/16 dev eth0
docker rm -f ch60-shop-api ch60-metrics
kubectl delete namespace demo
```

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `kubectl exec <pod> -- curl -s <server>/clientip` | the source address a server outside sees (with agnhost or any echo service) |
| `kubectl get ciliumegressgatewaypolicies` | the egress policies (cluster-scoped) |
| `kubectl label node <node> egress-gateway=true` | make a node match a policy's gateway selector |
| `cilium-dbg bpf egress list` (in an agent) | that node's egress map: source, destination, egress IP, gateway |
| `ip -br address show eth0` (on the gateway node) | is the egress IP really configured there |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=60
```

The lab runs on the `cilium-kpr` profile. Outside the cluster, on the kind
network, two test servers answer `/clientip` with the address they see:
`ch60-partner` at `172.18.60.100` (port 8080) and `ch60-monitor` at
`172.18.60.101` (port 8080). The node `kbook-worker2` already has the address
`172.18.60.50` on its `eth0`: the address the partner has agreed to allow.

In the namespace `ch60-egress`, the Deployment `billing` runs two netshoot
Pods (on `kbook-control-plane` and `kbook-worker`), and `reports` one (on
`kbook-worker`). Test with, for example:

```bash
kubectl -n ch60-egress exec deploy/reports -- curl -s http://172.18.60.100:8080/clientip
```

Type `make check CH=60` after each task. Solutions:
`chapters/60-egress-gateways/lab/solutions.md`.

### Task 1: The address today

- `/tmp/kbook/ch60/before` contains the source address (without the port) that the partner sees today for requests from the `billing` Pod on `kbook-worker`

### Task 2: Billing through the gateway

- Only the node `kbook-worker2` is labelled `egress-gateway=true`
- A CiliumEgressGatewayPolicy `billing-egress` selects the `billing` Pods in `ch60-egress`, for the destinations `172.18.60.0/24`
- Its gateway is the node labelled `egress-gateway=true`, with the egress IP `172.18.60.50`
- The partner sees `172.18.60.50` for requests from both `billing` Pods

### Task 3: Leave the monitor alone

- The policy `billing-egress` excludes `172.18.60.101/32`
- The monitor sees each `billing` Pod's own node address

### Task 4: Reports, by interface

- A CiliumEgressGatewayPolicy `reports-egress` selects the `reports` Pods in `ch60-egress`, for the destination `172.18.60.100/32` only
- Its gateway is the node labelled `egress-gateway=true`, using the address of its interface `eth0` (no `egressIP`)
- The partner sees the address of `kbook-worker2`'s `eth0` for requests from the `reports` Pod

## Exam tips

> **Exam tip:** Test egress from the outside's point of view: ask a server
> what source address it sees. `curl` to any echo service (`/clientip` on
> agnhost, or a server's access log) settles the question faster than any
> config.

> **Exam tip:** An `egressIP` must already exist on the gateway node.
> `ip address show` on that node is the first check when traffic with a
> policy goes nowhere.

> **Exam tip:** `cilium-dbg bpf egress list` in the agents shows, per Pod and
> destination, which gateway the policy chose; `Not Found` means no node
> matches the gateway selector.

> **Exam tip:** The namespace goes into the `podSelector` as the label
> `io.kubernetes.pod.namespace`, or into a `namespaceSelector`. A podSelector
> without either selects matching Pods in every namespace.

## Common mistakes

- **An egress IP the gateway node does not have.** Cilium does not add the
  address; replies to it would go nowhere.
- **Labelling several nodes as gateways and expecting load sharing.** A
  gateway selector that matches several nodes uses the first one by name.
- **Forgetting that the policy fails closed.** Removing the gateway label, or
  losing the gateway node, drops the selected traffic.
- **`excludedCIDRs` outside `destinationCIDRs`.** Exclusions only carve holes
  in the destinations; outside them they do nothing.
- **Expecting an egress policy to filter traffic.** It only chooses the exit
  and the source address; allowing or blocking destinations is the job of
  network policies (Chapter 64).

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` Without an egress policy, which source address does a server outside the cluster see for a connection from a Pod?

- **A.** The Pod's own address
- **B.** The address of the node the Pod runs on, because the node masquerades traffic leaving the Pod network
- **C.** The ClusterIP of the Pod's Service
- **D.** The address of the control plane node

**2.** `CKNE` A payment provider accepts connections only from two fixed addresses. Your Pods run on twenty nodes that come and go. What solves this?

- **A.** A LoadBalancer Service for the Pods
- **B.** An egress gateway policy that sends the Pods' traffic to the provider through a gateway node with a fixed egress IP
- **C.** A NetworkPolicy that allows the provider
- **D.** `externalTrafficPolicy: Local`

**3.** `CKNE` A CiliumEgressGatewayPolicy sets `egressIP: 192.0.2.10`. What must be true for it to work?

- **A.** Cilium creates the address on the gateway node
- **B.** The address is already configured on an interface of the gateway node
- **C.** The address is in the cluster's Pod CIDR
- **D.** A LoadBalancer Service uses the same address

**4.** `CKNE` An egress policy's `nodeSelector` matches no node. What happens to the traffic it selects?

- **A.** It leaves through the Pod's own node, as without the policy
- **B.** It is dropped: the policy fails closed, and the egress map shows the gateway as Not Found
- **C.** It goes through the control plane node
- **D.** The policy is rejected by the API server

**5.** `CKNE` What does `excludedCIDRs` do in a CiliumEgressGatewayPolicy?

- **A.** It blocks traffic to those destinations
- **B.** It keeps traffic to those destinations (inside `destinationCIDRs`) on the normal path, masqueraded by the Pod's own node
- **C.** It lists the nodes that must not be gateways
- **D.** It lists Pods the policy ignores

**6.** `CKNE` A billing Pod runs on node A, and the egress gateway is node B. How does its traffic to the selected destination travel?

- **A.** Node A translates it to the egress IP and sends it out
- **B.** Node A sends it unchanged through the tunnel to node B, which translates it to the egress IP and sends it out; replies come back to B, which tunnels them to A
- **C.** The Pod is moved to node B
- **D.** The traffic goes through the API server

**7.** `CKNE` Where do you see what an egress gateway policy is doing on a node?

- **A.** In the policy's `status`
- **B.** In `cilium-dbg bpf egress list` in that node's Cilium agent: source, destination, egress IP, and gateway
- **C.** In the node's iptables rules
- **D.** In the kube-proxy logs

**8.** `CKNE` How does an Istio egress gateway differ from a Cilium egress gateway?

- **A.** They are the same thing with different names
- **B.** Istio's is an Envoy proxy that mesh traffic is routed through, working with HTTP host names and able to apply layer 7 policy and originate TLS; Cilium's works at layer 3 for any protocol and only changes the exit and the source address
- **C.** Istio's only works for UDP
- **D.** Cilium's needs a service mesh

**9. (Task)** `CKNE` Send the traffic of the Pods labelled `app=sync` in namespace `etl` to `203.0.113.0/24` through the node labelled `role=egress`, with the source address `198.51.100.7` (already configured on that node).

**10. (Task)** `CKNE` Pods labelled `app=sync` lose all access to `203.0.113.0/24` after the gateway node was replaced. Find the cause and fix it.

**11. (Task)** `CKNE` Exclude the internal monitoring server `203.0.113.250` from the policy `etl-sync`, so it sees each Pod's own node address.

<details>
<summary>Answers</summary>

**1. B.** Pod addresses are unknown outside the cluster, so the node masquerades (SNATs) outbound connections to its own address. Pods on different nodes therefore appear as different addresses, and Pods on the same node look alike.

**2. B.** An egress gateway gives selected outbound traffic one stable source address, whatever node the Pod runs on. LoadBalancer Services and traffic policies are about inbound traffic; network policies allow or deny, they do not change addresses.

**3. B.** Cilium translates to the egress IP, but replies must come back to the gateway node, which needs the address on its interface (assigned by the network team, the cloud, or by hand). With `interface` instead, Cilium uses the first IPv4 address of that interface.

**4. B.** Sending the traffic out with the wrong source address would defeat the purpose, so Cilium drops it. `cilium-dbg bpf egress list` shows `Not Found` as the gateway. Label a node, or fix the selector, and traffic flows again.

**5. B.** Exclusions carve holes into the destinations; outside `destinationCIDRs` they have no effect. Nothing is blocked: the excluded traffic simply leaves the way it would without the policy.

**6. B.** Only the gateway owns the egress IP, so only it can translate and receive replies. The Pod's node uses its egress map to forward the packets to the gateway, as the walkthrough's maps show.

**7. B.** The policy carries no status. Every agent programs an eBPF egress map with one entry per selected Pod and destination; the gateway node's entries also hold the egress IP.

**8. B.** A mesh egress gateway terminates connections and opens new ones, so it can decide per HTTP host or path. Cilium's egress gateway forwards and translates packets without looking at the application protocol.

**9.**

```yaml
apiVersion: cilium.io/v2
kind: CiliumEgressGatewayPolicy
metadata:
  name: etl-sync
spec:
  selectors:
    - podSelector:
        matchLabels:
          app: sync
          io.kubernetes.pod.namespace: etl
  destinationCIDRs: ["203.0.113.0/24"]
  egressGateway:
    nodeSelector:
      matchLabels:
        role: egress
    egressIP: 198.51.100.7
```

Check from the outside (a server's view of the source address) and with `cilium-dbg bpf egress list` on the gateway node.

**10.**

```bash
kubectl get ciliumegressgatewaypolicy etl-sync -o jsonpath='{.spec.egressGateway}'; echo
kubectl get nodes -l role=egress
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf egress list
```

No node carries the gateway label any more, so the map shows `Not Found` and the traffic is dropped. Label the new node, and make sure it has the egress IP:

```bash
kubectl label node <new node> role=egress
ip -br address show <interface>     # on the new node: the egress IP must be there
```

**11.**

```bash
kubectl patch ciliumegressgatewaypolicy etl-sync --type=merge -p '{"spec":{"excludedCIDRs":["203.0.113.250/32"]}}'
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf egress list
```

The map gets an `Excluded CIDR` entry for each selected Pod.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Cilium documentation: [Egress Gateway](https://docs.cilium.io/en/stable/network/egress-gateway/egress-gateway/)
- Istio documentation: [Egress Gateways](https://istio.io/latest/docs/tasks/traffic-management/egress/egress-gateway/)
