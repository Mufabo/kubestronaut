# Chapter 58: Troubleshooting Service traffic

> **Exams:** CKNE · D2 Service Networking and DNS (Troubleshooting Service Network Traffic)
> **Difficulty:** Intermediate
> **Time:** ~45 min reading, ~45 min lab
> **Lab tier:** 1 (kind, profile `cilium-kpr`)
> **Prerequisites:** Chapter 47 (the troubleshooting method), Chapters 53 to 56 (Services, kube-proxy and Cilium, endpoints, CoreDNS)

## Learning objectives

After this chapter you can:

- Follow a Service request from name to Pod, and name what can break at each step
- Read a client's error (curl's exit code) as a clue to the layer
- Find selector mismatches, wrong `targetPort`s, wrong protocols, and missing endpoints with `kubectl` alone
- Compare what the API says with what the Service implementation programmed (`cilium-dbg service list`)
- Use Hubble to see flows, verdicts, and drops cluster-wide, and filter them to one Pod, Service, or port
- Reach a Service in another namespace through a local name

## Concepts

### The path of a Service request

Chapter 47's method starts with a precise symptom and splits the path. For a
Service, the path is always the same chain of steps, and each one has its own
way to fail:

1. **The name.** The client's resolver turns `catalog` into a ClusterIP
   (Chapter 56). It fails if the name is wrong, the Service is in another
   namespace, or DNS itself is broken.
2. **The Service.** The ClusterIP has the port and protocol the client uses.
   A Service on port 80/UDP does nothing for a TCP connection.
3. **The endpoints.** The selector matches ready Pods (Chapter 55). A typo in
   a label, or Pods that fail their readiness probe, leave no endpoints.
4. **The translation.** kube-proxy or the CNI plugin programmed the Service
   (Chapter 54). Usually it follows the API within a second; when it does not,
   its own view differs from `kubectl`'s.
5. **The policy.** A NetworkPolicy may drop the packets on the way in or out
   (Chapter 64 covers policies in depth).
6. **The Pod.** Something listens on the `targetPort`, and the application
   answers.

### Reading the client's error

The client's error is the first clue. curl's exit code says how far the
connection got:

| curl exit code | Meaning | Most likely step |
| --- | --- | --- |
| 6 | could not resolve the host | 1: the name (or DNS) |
| 7 | could not connect, at once | 3 (no endpoints) or 6 (nothing listens on the `targetPort`): something actively refused |
| 28 | timed out | 2 (wrong protocol) or 5 (a policy drops the packets): nothing answered at all |
| 52, 56 | connected, then an empty reply or a reset | 6: the application |
| 0 with HTTP 5xx | connected and answered with an error | 6, or a proxy in between (Chapter 57) |

A fast refusal and a slow timeout are very different failures. A refusal
means something on the path decided to say no: a TCP **RST** from a Pod port
where nothing listens, or, when a Service has no endpoints, the Service
implementation itself. Cilium refuses such connections at once
(`service-no-backend-response: reject`); kube-proxy answers them with an ICMP
reject. A timeout means the packets went somewhere and nothing came back:
dropped by a policy, or sent where nothing understands them.

### Asking the API

Most Service faults are visible with `kubectl` alone, by comparing three
objects:

- `kubectl get services -o wide`: the selector, the port, and the protocol
  (`80/TCP` or `80/UDP`).
- `kubectl get endpointslices`: which addresses and which port the Service
  really sends to. `<unset>` means no endpoints at all.
- `kubectl get pods --show-labels` and the Pods' `containerPort`s: what the
  selector and the `targetPort` must match.

A selector that matches nothing leaves `<unset>` endpoints. A `targetPort`
that does not match the container shows up as the wrong port in the
EndpointSlice: `9090` where the Pods listen on `8080`. Using the container
port's name (`targetPort: http`) avoids the second mistake for good.

### Asking the Service implementation

The API is what should happen; the Service implementation's tables are what
does happen. With Cilium, `cilium-dbg service list` in the agent shows every
frontend (ClusterIP and port) and its backends on that node. A Service whose
frontend has no backends refuses connections; a frontend that is missing
entirely means the agent has not programmed it. On a cluster with kube-proxy,
the same question goes to the node's iptables or nftables rules (Chapter 54).

### Asking the network: Hubble

The last question is what the packets actually did. **Hubble** is Cilium's
observability layer: the agent on every node records a **flow** for each
packet event its eBPF programs see (forwarded, dropped, translated, sent
through the overlay) with the Pods, labels, ports, and a **verdict**:
`FORWARDED`, `DROPPED` (with a reason, such as `Policy denied`), or others. The
Hubble Relay (`hubble-relay` in `kube-system`) collects the flows of every
node, so one query covers the whole cluster.

The `hubble` command line tool asks a Hubble server for flows. It is also
inside every Cilium agent container, so on the lab cluster you run it with
`kubectl exec`:

- `hubble observe` alone asks that agent: the flows of its own node.
- `hubble observe --server <relay ClusterIP>:80` asks the Relay: every node.
  The agent runs in the node's network namespace and resolves names with the
  node's resolver, so give the Relay's address, not its name.

On your own machine, the same tool works with `kubectl -n kube-system
port-forward service/hubble-relay 4245:80` and `hubble observe --server
localhost:4245`. Filters narrow the stream: `--namespace`, `--pod`,
`--from-pod`, `--to-pod`, `--to-service`, `--port`, `--to-port`,
`--protocol`, `--verdict DROPPED`, `--last N`, and `--follow` to watch live.
Each Pod also has a numeric **security identity** (`ID:32361`), which Cilium's
policies are enforced on (Chapter 65).

> **Why this matters for Kubernetes:** Pods come and go too fast for packet
> captures on the right interface at the right time. Hubble records every
> flow with the Pod names attached, so "was the request dropped, and by what?"
> becomes a query instead of a hunt.

### Packet walk: a request dropped by a policy

`client` (on `kbook-worker`) connects to the Service `blocked`. Cilium's socket
load balancing picks the only endpoint, a Pod on `kbook-worker2` that a
NetworkPolicy isolates for ingress.

```mermaid
sequenceDiagram
    participant C as client (kbook-worker)
    participant W as Cilium on kbook-worker
    participant W2 as Cilium on kbook-worker2
    participant B as blocked Pod (port 8080)
    C->>W: connect() to blocked:80
    Note over W: socket LB: backend blocked Pod:8080
    W->>W2: SYN through the VXLAN tunnel (flow: to-overlay FORWARDED)
    Note over W2: ingress policy for the blocked Pod:<br>no rule allows client<br>flow: policy-verdict:none INGRESS DENIED<br>flow: Policy denied DROPPED
    Note over C: no answer: TCP retransmits the SYN after 1 s, 2 s, ...
    C->>W: SYN again (dropped again)
    Note over C: curl gives up after 3 s: exit code 28
```

*Text description:* the client's SYN leaves its node through the tunnel, and
Hubble records it there as forwarded. On the destination node, Cilium checks
the Pod's ingress policy before delivering the packet, finds no rule that
allows the client, and drops it; Hubble records the denied policy verdict and
the drop. The client hears nothing, retransmits the SYN about a second later,
and the same happens again, until curl's 3-second limit ends the attempt with
exit code 28.

## Guided walkthrough

The walkthrough needs the `cilium-kpr` cluster (`make cluster PROFILE=cilium-kpr`).
[`manifests/demo.yaml`](manifests/demo.yaml) creates the namespace `demo`: one
app, `catalog` (two Pods on port 8080, named `http`), behind five Services, four
of them broken; a second app `blocked`, isolated by a NetworkPolicy; and a
netshoot Pod `client`.

### Step 1: The symptoms

```bash
kubectl apply -f chapters/58-troubleshooting-services/manifests/demo.yaml
for s in good nosel badport udp blocked nothere; do kubectl -n demo exec client -- curl -s -m 3 -o /dev/null http://$s/hostname; echo "$s: exit $?"; done
```

```text
good: exit 0
nosel: exit 7
badport: exit 7
udp: exit 28
blocked: exit 28
nothere: exit 6
```

Two refusals, two timeouts, and one name that does not resolve. (`kubectl`
also prints `command terminated with exit code ...` for each failure.)

### Step 2: The name

```bash
kubectl -n demo exec client -- dig +noall +comments nothere.demo.svc.cluster.local | grep status
kubectl -n demo exec client -- dig +short good.demo.svc.cluster.local
```

```text
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 3409
10.96.112.35
```

`nothere` does not exist in `demo`, so the `kubernetes` plugin answers
NXDOMAIN. Every other name resolves; the remaining faults are further along.

### Step 3: Services, endpoints, and labels

```bash
kubectl -n demo get services -o wide
kubectl -n demo get endpointslices
kubectl -n demo get pods --show-labels
```

```text
NAME      TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)   AGE   SELECTOR
badport   ClusterIP   10.96.127.32    <none>        80/TCP    10s   app=catalog
blocked   ClusterIP   10.96.33.156    <none>        80/TCP    10s   app=blocked
good      ClusterIP   10.96.112.35    <none>        80/TCP    10s   app=catalog
nosel     ClusterIP   10.96.139.84    <none>        80/TCP    10s   app=catalogue
udp       ClusterIP   10.96.223.240   <none>        80/UDP    10s   app=catalog
NAME            ADDRESSTYPE   PORTS     ENDPOINTS                 AGE
badport-whpbf   IPv4          9090      10.244.2.12,10.244.1.45   11s
blocked-k9bz8   IPv4          8080      10.244.2.48               11s
good-vb59f      IPv4          8080      10.244.2.12,10.244.1.45   11s
nosel-xcpzs     IPv4          <unset>   <unset>                   11s
udp-6bn9d       IPv4          8080      10.244.2.12,10.244.1.45   11s
NAME                       READY   STATUS    RESTARTS   AGE   LABELS
blocked-6f9df7bbbd-xmc4s   1/1     Running   0          11s   app=blocked,pod-template-hash=6f9df7bbbd
catalog-74c4ccbdd9-tqdqq   1/1     Running   0          11s   app=catalog,pod-template-hash=74c4ccbdd9
catalog-74c4ccbdd9-xxdqm   1/1     Running   0          11s   app=catalog,pod-template-hash=74c4ccbdd9
client                     1/1     Running   0          11s   app=client
```

Three faults are visible here already:

- `nosel` selects `app=catalogue`, which no Pod has: no endpoints.
- `badport` sends to port 9090, but the Pods listen on 8080 (`kubectl -n demo
  get pod -l app=catalog -o jsonpath='{.items[0].spec.containers[0].ports}'`
  shows `[{"containerPort":8080,"name":"http","protocol":"TCP"}]`).
- `udp` is `80/UDP`; curl speaks HTTP over TCP.

`blocked` looks perfect from the API: right selector, one endpoint, right
port. Its fault is further along.

### Step 4: Cilium's view

Ask the agent on `client`'s node (`kbook-worker`) for the two refused Services:

```bash
kubectl -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName=kbook-worker -o name
kubectl -n kube-system exec pod/cilium-gkk5g -c cilium-agent -- cilium-dbg service list | grep -A1 -E '10.96.139.84|10.96.127.32'
```

```text
pod/cilium-gkk5g
45   10.96.139.84:80/TCP     ClusterIP
46   10.96.127.32:80/TCP     ClusterIP      1 => 10.244.1.45:9090/TCP (active)
                                            2 => 10.244.2.12:9090/TCP (active)
```

`nosel`'s frontend has no backends, so Cilium refuses connections to it, at
the socket, before a packet exists. `badport`'s backends are the Pods, on the
wrong port.

### Step 5: Hubble

Find the Relay's address, and ask it through any agent:

```bash
kubectl -n kube-system get service hubble-relay
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble status --server 10.96.34.38:80
```

```text
NAME           TYPE        CLUSTER-IP    EXTERNAL-IP   PORT(S)   AGE
hubble-relay   ClusterIP   10.96.34.38   <none>        80/TCP    27m
Healthcheck (via 10.96.34.38:80): Ok
Current/Max Flows: 10,599/12,285 (86.28%)
Flows/s: 18.97
Connected Nodes: 3/3
```

Use your own address in the commands below. Send one request each to `badport`,
`udp`, and `blocked` again, then look at their flows. First `badport`: the SYN
to port 9090, and what came back:

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server 10.96.34.38:80 --from-pod demo/client --to-port 9090 --last 1 -o compact
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server 10.96.34.38:80 --to-pod demo/client --from-port 80 --last 1 -o compact
```

```text
Nov 28 18:57:14.291: demo/client:41734 (ID:32361) -> demo/catalog-74c4ccbdd9-xxdqm:9090 (ID:6222) to-overlay FORWARDED (TCP Flags: SYN)
Nov 28 18:57:14.291: demo/client:41734 (ID:32361) -> demo/catalog-74c4ccbdd9-xxdqm:9090 (ID:6222) to-endpoint FORWARDED (TCP Flags: SYN)
Nov 28 18:57:14.291: demo/client:41734 (ID:32361) <- demo/catalog-74c4ccbdd9-xxdqm:80 (ID:6222) to-endpoint FORWARDED (TCP Flags: ACK, RST)
```

One SYN, seen twice: leaving `kbook-worker` into the tunnel (`to-overlay`) and
arriving at the Pod on the other node (`to-endpoint`); `--last 1` returns the
last flow of each node. The Pod answered with RST: nothing listens on 9090.
Hubble reports the reply with the Service's port, 80, as the client sees the
connection. Now `udp`:

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server 10.96.34.38:80 --from-pod demo/client --to-service demo/udp --last 1 -o compact
```

```text
Nov 28 18:57:14.548: demo/client:34314 (ID:32361) -> demo/udp:80 (world) to-network FORWARDED (TCP Flags: SYN)
```

The Service has no TCP frontend, so nothing translated the SYN: it left the
node for the ClusterIP itself, as if to a host in the outside world (`world`),
and never came back. Finally, everything Hubble dropped in `demo`:

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server 10.96.34.38:80 --namespace demo --verdict DROPPED --last 6 -o compact
```

```text
Nov 28 18:57:08.871: demo/client:45300 (ID:32361) <> demo/blocked-6f9df7bbbd-xmc4s:8080 (ID:36109) Policy denied DROPPED (TCP Flags: SYN)
Nov 28 18:57:17.826: demo/client:45360 (ID:32361) <> demo/blocked-6f9df7bbbd-xmc4s:8080 (ID:36109) policy-verdict:none INGRESS DENIED (TCP Flags: SYN)
Nov 28 18:57:17.826: demo/client:45360 (ID:32361) <> demo/blocked-6f9df7bbbd-xmc4s:8080 (ID:36109) Policy denied DROPPED (TCP Flags: SYN)
Nov 28 18:57:18.852: demo/client:45360 (ID:32361) <> demo/blocked-6f9df7bbbd-xmc4s:8080 (ID:36109) policy-verdict:none INGRESS DENIED (TCP Flags: SYN)
Nov 28 18:57:18.852: demo/client:45360 (ID:32361) <> demo/blocked-6f9df7bbbd-xmc4s:8080 (ID:36109) Policy denied DROPPED (TCP Flags: SYN)
Nov 28 18:57:19.876: demo/client:45360 (ID:32361) <> demo/blocked-6f9df7bbbd-xmc4s:8080 (ID:36109) policy-verdict:none INGRESS DENIED (TCP Flags: SYN)
```

The packet walk, line by line: an ingress policy verdict of `none` (no rule
allows the client) and a drop, repeated as TCP retransmits the same SYN
(source port 45360) one second later each time. `-o json` gives the same flow
with every field, for scripts:

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server 10.96.34.38:80 --namespace demo --verdict DROPPED --last 1 -o json \
  | python3 -c 'import json,sys; f=json.loads(sys.stdin.readline())["flow"]; print(f["verdict"], f["drop_reason_desc"], f["source"]["pod_name"], "->", f["destination"]["pod_name"], f["traffic_direction"])'
```

```text
DROPPED POLICY_DENIED client -> blocked-6f9df7bbbd-xmc4s INGRESS
```

### Step 6: Fix and check again

One change per fault, then the original symptom again:

```bash
kubectl -n demo patch service nosel -p '{"spec":{"selector":{"app":"catalog"}}}'
kubectl -n demo patch service badport --type=json -p '[{"op":"replace","path":"/spec/ports/0/targetPort","value":"http"}]'
kubectl -n demo patch service udp --type=json -p '[{"op":"replace","path":"/spec/ports/0/protocol","value":"TCP"}]'
kubectl -n demo delete networkpolicy isolate-blocked
for s in good nosel badport udp blocked; do kubectl -n demo exec client -- curl -s -m 3 -o /dev/null http://$s/hostname; echo "$s: exit $?"; done
```

```text
good: exit 0
nosel: exit 0
badport: exit 0
udp: exit 0
blocked: exit 0
```

Deleting the policy is the quick fix for a walkthrough; the lab asks for the
right one, a rule that allows exactly the client. Clean up with
`kubectl delete namespace demo`.

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `kubectl exec <pod> -- curl -s -m 3 -o /dev/null <url>; echo $?` | the symptom, as an exit code |
| `kubectl get services -o wide`, `kubectl get endpointslices` | selector, port, protocol; the real endpoints and port |
| `kubectl get pods --show-labels` | what a selector must match |
| `kubectl exec <pod> -- dig +short <name>` | does the name resolve |
| `cilium-dbg service list` (in the agent) | the Service table Cilium programmed on that node |
| `hubble observe --server <relay IP>:80 --namespace <ns> --verdict DROPPED` (in an agent) | every drop in a namespace, cluster-wide |
| `hubble observe ... --from-pod <ns>/<pod> --to-port <port> -o compact` | one conversation |
| `hubble observe ... --follow` | watch flows live while you test |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=58
```

The lab runs on the `cilium-kpr` profile. In `ch58-shop`, the Deployments
`catalog` (two Pods), `cart`, `orders`, and `payments` run the agnhost test
server on port 8080 (named `http`); each has a Service on port 80, and each
Service fails in its own way. The Service `reviews` runs in another namespace,
`ch58-reviews`. Three background jobs (`job-a`, `job-b`, `job-c`) call the
Service `ledger` every three seconds. Test from the netshoot Pods `client` and
`stranger`:

```bash
kubectl -n ch58-shop exec client -- curl -s -m 3 http://catalog/hostname
```

For Hubble, find the Relay's address with `kubectl -n kube-system get service
hubble-relay`, and run `hubble observe --server <address>:80 ...` in any Cilium
agent (`kubectl -n kube-system exec ds/cilium -c cilium-agent -- ...`). Fix
Services and policies; leave the Deployments alone. Type `make check CH=58`
after each task. Solutions:
`chapters/58-troubleshooting-services/lab/solutions.md`.

### Task 1: Catalog

- `client` gets an answer from a `catalog` Pod at `http://catalog/hostname`
- Both `catalog` Pods are ready endpoints of the Service `catalog`
- The `catalog` Deployment is unchanged

### Task 2: Cart

- `client` gets an answer from the `cart` Pod at `http://cart/hostname`
- The Service `cart` still listens on port 80
- The `cart` Deployment is unchanged

### Task 3: Orders

- `client` gets an answer from the `orders` Pod at `http://orders/hostname`
- The Service `orders` listens on port 80, TCP
- The `orders` Deployment is unchanged

### Task 4: Payments

A NetworkPolicy protects `payments`. Let `client` through, and nobody else.

- `client` gets an answer from the `payments` Pod at `http://payments/hostname`
- `stranger` still gets no answer from `payments`
- The NetworkPolicy `payments-ingress` still exists and still selects the `payments` Pods

### Task 5: Reviews

The shop's code calls `http://reviews/`, but the reviews team runs their
Service in `ch58-reviews`, and it stays there.

- `client` gets an answer from the `reviews` Pod at `http://reviews/hostname`
- No `reviews` Pods run in `ch58-shop`; the `reviews` Deployment in `ch58-reviews` is unchanged

### Task 6: Which job is dropped

One of the three jobs never reaches `ledger`. Find out which with Hubble.

- `/tmp/kbook/ch58/dropped` contains the name of the job Pod whose calls to `ledger` are dropped

## Exam tips

> **Exam tip:** Start every Service problem with one test from a Pod and its
> exit code. 6, 7, and 28 point at three different layers before you have read
> a single object.

> **Exam tip:** `kubectl get endpointslices` answers half of all Service
> questions: `<unset>` endpoints is a selector or readiness problem, and the
> PORTS column shows the `targetPort` the Service really uses.

> **Exam tip:** `hubble observe --verdict DROPPED` is the fastest way to find
> a policy that blocks traffic. Add `--namespace`, then `--from-pod` or
> `--to-pod`, and the flow names both Pods and the direction.

> **Exam tip:** Fix one thing, then repeat the original test. When the
> symptom changes (from a timeout to a refusal, say), you have found one fault
> and revealed the next.

## Common mistakes

- **Fixing the Deployment's labels to match a Service's typo.** It works, but
  every other selector and tool that uses the right label breaks. Fix the
  Service.
- **Changing `port` when `targetPort` is wrong.** Clients use `port`; the Pods
  need `targetPort` to match their `containerPort`.
- **Reading a timeout as "the Pod is slow".** A timeout on connect means no
  answer at all: look for drops (policy, wrong protocol) before the
  application.
- **Deleting a NetworkPolicy to make traffic work.** It removes the protection
  for every other source too. Add the rule that allows exactly the client.
- **Running `hubble observe` without `--server` and missing the flow.** The
  agent only knows its own node; the Relay knows every node.
- **Asking for a Service in another namespace by its short name.** `reviews`
  resolves only in its own namespace; use `reviews.ch58-reviews`, or give it a
  local name with an ExternalName Service.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` From a Pod, `curl -m 3 http://cart/` fails at once with exit code 7. Which causes fit?

- **A.** A NetworkPolicy drops the packets
- **B.** The Service has no endpoints, or nothing listens on its `targetPort` in the Pods
- **C.** The name `cart` does not resolve
- **D.** The Service's protocol is UDP

**2.** `CKNE` `kubectl get endpointslices -l kubernetes.io/service-name=catalog` shows `<unset>` under ENDPOINTS. What do you compare next?

- **A.** The Service's port with the client's URL
- **B.** The Service's selector with the Pods' labels (`kubectl get pods --show-labels`), and whether the matching Pods are ready
- **C.** The CoreDNS logs
- **D.** The kube-proxy mode

**3.** `CKNE` A Service's EndpointSlice lists the right Pods, with port `9090` under PORTS. The containers listen on 8080. What is the fix?

- **A.** Change the Service's `port` to 8080
- **B.** Change the Service's `targetPort` to 8080, or to the container port's name
- **C.** Restart the Pods
- **D.** Add `containerPort: 9090` to the Deployment

**4.** `CKNE` `curl http://orders/` times out (exit code 28). `kubectl get service orders` shows `80/UDP`. What happened to the connection?

- **A.** The Service translated it to a Pod, which ignored it
- **B.** The Service has no TCP port, so nothing translated the TCP SYN; it went towards the ClusterIP itself and never got an answer
- **C.** CoreDNS refused the name
- **D.** The client used UDP

**5.** `CKNE` What does `hubble observe --verdict DROPPED --namespace shop` show?

- **A.** Every Pod that crashed in `shop`
- **B.** Recent flows from or to Pods in `shop` that Cilium dropped, with the reason (such as `Policy denied`)
- **C.** Every NetworkPolicy in `shop`
- **D.** Packets dropped by the network outside the cluster

**6.** `CKNE` You run `kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --to-pod shop/api`, and see nothing, although requests to `api` fail. Why might that be?

- **A.** Hubble only records successful flows
- **B.** Without `--server`, the command asks only that agent, which sees only its own node's flows; `api` may run elsewhere. Ask the Hubble Relay to see every node.
- **C.** The `--to-pod` filter needs the Pod's IP
- **D.** Hubble needs kube-proxy

**7.** `CKNE` Hubble shows `policy-verdict:none INGRESS DENIED` and `Policy denied DROPPED` for SYNs from `client` to a Pod, three times one second apart. What does that tell you?

- **A.** The client sent three different requests
- **B.** An ingress NetworkPolicy selects the destination Pod and no rule allows the client; the repeats are TCP retransmitting the same SYN
- **C.** The destination Pod is not ready
- **D.** The client's egress is blocked

**8.** `CKNE` A Pod in namespace `shop` calls `http://reviews/`, but the Service `reviews` is in namespace `catalog`. Which change makes the short name work in `shop` without moving anything?

- **A.** Add `catalog` to the Service's selector
- **B.** Create a Service `reviews` of type ExternalName in `shop`, pointing at `reviews.catalog.svc.cluster.local`
- **C.** Add a NetworkPolicy
- **D.** Change the Pod's `dnsPolicy` to `Default`

**9.** `CKNE` `kubectl get endpointslices` shows two ready endpoints for `cart`, but Cilium's `cilium-dbg service list` on the client's node shows the frontend with no backends. What does that point to?

- **A.** A selector typo
- **B.** The Service implementation on that node has not caught up with the API (an agent problem), so check the Cilium agent's health and logs on that node
- **C.** A wrong `targetPort`
- **D.** A missing ReferenceGrant

**10. (Task)** `CKNE` In namespace `shop`, the Service `api` does not answer. Diagnose it with three commands, and fix a `targetPort` of 9000 for Pods that listen on port 8080 (named `http`).

**11. (Task)** `CKNE` Find every connection that Cilium dropped in namespace `shop` in the last five minutes, across all nodes, and show which Pods were involved.

**12. (Task)** `CKNE` The NetworkPolicy `db-ingress` in namespace `shop` selects the Pods `app=db` and allows ingress only from `app=api` on TCP 5432. Allow the Pods `app=migrate` too, on the same port, without removing anything.

<details>
<summary>Answers</summary>

**1. B.** Exit code 7 is an active refusal: the Service implementation refuses a Service without endpoints, and a Pod port without a listener answers with RST. A policy drop or a protocol mismatch gives no answer at all (exit code 28), and a name that does not resolve gives exit code 6.

**2. B.** No endpoints means no ready Pod matches the selector: a typo in a label, a selector on a label only the Deployment has, or Pods that fail their readiness probe (Chapter 55). DNS and the Service implementation are fine in that case.

**3. B.** The EndpointSlice shows the port the Service really sends to, which is the `targetPort`. `port` is what clients use and can stay as it is. Naming the container port (`http`) and using the name as `targetPort` keeps the two in step if the port ever changes.

**4. B.** Service ports are per protocol. A UDP-only Service creates no TCP frontend, so the SYN to the ClusterIP is not translated; Hubble showed it leaving to `world`. Set the port's `protocol` to TCP (or add a second port for TCP).

**5. B.** Hubble records a flow for each packet event Cilium's eBPF programs see; `--verdict DROPPED` keeps only drops, and the line names both Pods, the port, and the reason. Drops outside the cluster's nodes are invisible to it.

**6. B.** `kubectl exec ds/cilium` picks one agent. Each agent keeps a ring buffer of its own node's flows; the Relay collects them from every node (`--server <relay address>:80`, or a port-forward to `hubble-relay`).

**7. B.** `INGRESS` names the direction checked (the destination's ingress), and `none` means no rule matched. The same source port in all three lines shows TCP's retransmits of one connection attempt, roughly one second apart, until the client gives up.

**8. B.** An ExternalName Service makes CoreDNS answer `reviews.shop...` with a CNAME to the other namespace's Service name (Chapter 53), which then resolves to its ClusterIP. Alternatively, the client could use `reviews.catalog`, or a search domain for `catalog.svc.cluster.local` in its `dnsConfig`.

**9. B.** The API and the data plane disagree, which no Service field can cause. `cilium-dbg status` and the agent's logs on that node are the next step; restarting the agent Pod resynchronizes it.

**10.**

```bash
kubectl -n shop run t --rm -it --image=nicolaka/netshoot:v0.14 --restart=Never -- curl -s -m 3 -o /dev/null http://api/; echo $?
kubectl -n shop get service api -o wide
kubectl -n shop get endpointslices -l kubernetes.io/service-name=api
```

Exit code 7 and endpoints on port 9000 point at the `targetPort`:

```bash
kubectl -n shop patch service api --type=json -p '[{"op":"replace","path":"/spec/ports/0/targetPort","value":"http"}]'
```

**11.**

```bash
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
kubectl -n kube-system exec ds/cilium -c cilium-agent -- \
  hubble observe --server $relay:80 --namespace shop --verdict DROPPED --since 5m -o compact
```

Each line names the source and destination Pods, the port, the direction, and the reason. On a machine with the `hubble` CLI: `kubectl -n kube-system port-forward service/hubble-relay 4245:80` and `hubble observe --server localhost:4245 ...`.

**12.**

```bash
kubectl -n shop patch networkpolicy db-ingress --type=json -p '[{"op":"add","path":"/spec/ingress/-","value":
  {"from":[{"podSelector":{"matchLabels":{"app":"migrate"}}}],"ports":[{"protocol":"TCP","port":5432}]}}]'
kubectl -n shop describe networkpolicy db-ingress
```

A second ingress rule is added to the list; rules are combined with OR, so `api` keeps its access. Chapter 64 covers NetworkPolicies in depth.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Kubernetes documentation: [Debug Services](https://kubernetes.io/docs/tasks/debug/debug-application/debug-service/)
- Cilium documentation: [Network Observability with Hubble](https://docs.cilium.io/en/stable/observability/hubble/) and [Inspecting Network Flows with the CLI](https://docs.cilium.io/en/stable/observability/hubble/hubble-cli/)
- Cilium documentation: [Troubleshooting](https://docs.cilium.io/en/stable/operations/troubleshooting/)
