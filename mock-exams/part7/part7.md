# Mock exam: Part VII simulator

> **Exams:** CKNE (performance-based style)
> **Covers:** Chapters 53 to 58 (all of Part VII: Service Networking and DNS)
> **Time:** 60 minutes · **Questions:** 8 · **Pass mark:** 67%
> **Lab tier:** 1 (kind, profile `cilium-kpr`)

This is a timed, scored simulator in the style of killer.sh: weighted
questions, scored all at once, harder and more hurried than the real exam. It
uses only what Chapters 53 to 58 teach. Do it after Chapter 58.

## How it works

```bash
make mock EXAM=part7          # build the exam (a few minutes); the clock starts when it is ready
make mock-score EXAM=part7    # score your answers, as often as you like
make mock-reset EXAM=part7    # start over from scratch
make mock-teardown EXAM=part7 # remove the exam
```

The exam runs on the `cilium-kpr` cluster: Cilium replaces kube-proxy, and
the Gateway API is installed. `make mock` builds that cluster if the current
one runs another profile. Question 6 changes the cluster's CoreDNS; `make
mock-reset` and `make mock-teardown` put the original Corefile back.

- **Context.** The exam creates the context `p7-a`. Each question starts with
  the command to switch to it; run it every time, as in the real exam.
- **Outside the cluster.** `p7-outside` is a netshoot container on the kind
  network: `docker exec p7-outside curl ...`.
- **Nodes and Cilium.** Use `docker exec -it <node> bash` for a node, and
  `kubectl -n kube-system exec <cilium Pod> -c cilium-agent -- ...` for
  `cilium-dbg` and `hubble`. The nodes are `kbook-control-plane`,
  `kbook-worker`, and `kbook-worker2`.
- **Answer files.** Answers that are files go under `/tmp/kbook/part7/<question>/`.
  The folders already exist.
- **Documentation.** Allowed: `kubectl explain`, `--help`, kubernetes.io/docs,
  gateway-api.sigs.k8s.io, coredns.io, and docs.cilium.io. Not allowed: this
  book's chapters and the solutions file, until you have scored.
- **Weights.** A question counts only when everything it asks for is right.

When you are done, run `make mock-score EXAM=part7`, then read
[`lab/solutions.md`](lab/solutions.md) for every question you missed.

> **Exam tip:** Questions 1 to 6 are worth 62% together, so passing needs at
> least one of the two long questions as well. Do the short ones first, but
> leave time for 7 and 8.

---

## Question 1 | A NodePort for the store

Task weight: 10%

Use context: `kubectl config use-context p7-a`

In namespace `p7-store`, the Deployment `store` runs a web server on port
8080. Make it reachable from outside the cluster on a fixed port of every node.

- A Service `store-np` of type `NodePort`, port `80`, node port `30070`, in front of the `store` Pods
- From `p7-outside`, `http://<node address>:30070/hostname` answers on every node

## Question 2 | An address from a pool

Task weight: 10%

Use context: `kubectl config use-context p7-a`

Give `store` a LoadBalancer address. The existing pool `p7-gw-pool` serves only
Gateways in `p7-gw`.

- A `CiliumLoadBalancerIPPool` named `p7-pool` with the block `172.18.70.0/29`
- A Service `store-lb` in `p7-store` of type `LoadBalancer`, port `80`, in front of the `store` Pods, with an address from that pool
- `/tmp/kbook/part7/2/ip` contains that address
- The Pod `client` in `p7-store` gets an answer at `http://<that address>/hostname`

## Question 3 | Who handles Services

Task weight: 8%

Use context: `kubectl config use-context p7-a`

Find out what implements Services in this cluster, and read its table.

- `/tmp/kbook/part7/3/kube-proxy` contains the number of kube-proxy Pods in the cluster
- `/tmp/kbook/part7/3/backends` contains the backends (`address:port`, one per line, any order) that the Service table on node `kbook-worker` holds for the ClusterIP of the Service `inventory` in `p7-store`

## Question 4 | The api never gets ready

Task weight: 12%

Use context: `kubectl config use-context p7-a`

In namespace `p7-api`, the Pods of the Deployment `api` run, but none becomes
ready, so the Service `api` has no endpoint. The server listens on port 8080.

- The `api` containers have an HTTP readiness probe on port `8080` (or the port name `http`)
- All three `api` Pods are ready endpoints of the Service `api`
- `client` in `p7-store` gets an answer from an `api` Pod at `http://api.p7-api/hostname`

## Question 5 | The local agent

Task weight: 8%

Use context: `kubectl config use-context p7-a`

In namespace `p7-node`, the DaemonSet `node-agent` runs one Pod per node,
behind the Service `node-agent`. Every Pod must reach the agent on its own
node, and never one elsewhere.

- The Service `node-agent` keeps in-cluster traffic on the client's node
- The Pod `client` in `p7-node` (on `kbook-worker2`) is always answered by the `node-agent` Pod on `kbook-worker2`

## Question 6 | The partner's DNS

Task weight: 14%

Use context: `kubectl config use-context p7-a`

A partner runs the DNS zone `partner.example`; its server runs in the cluster
as the Service `partner-dns` in `p7-dns`. Configure the cluster's CoreDNS.

- Every CoreDNS replica answers names in the zone `partner.example` through `partner-dns` (`api.partner.example` is `192.0.2.70`, `www.partner.example` is `192.0.2.71`)
- Every replica answers `legacy.p7.internal` with `10.70.0.10`
- Every replica still answers cluster names, such as `kubernetes.default.svc.cluster.local`

## Question 7 | The edge Gateway

Task weight: 18%

Use context: `kubectl config use-context p7-a`

Put the shop behind one Gateway. Test from `p7-outside` with
`curl -H 'Host: shop.p7.example' http://<Gateway address>/...`.

- A Gateway `edge` in `p7-gw`, class `cilium`, with one listener: protocol `HTTP`, port `80`, Routes from all namespaces; it is `Programmed`
- An HTTPRoute `shop` in `p7-gw`, attached to `edge`, for the host name `shop.p7.example`
- Requests whose path starts with `/search` go to the Service `search` in `p7-api` (port 80), with `/search` removed from the path
- All other requests go to the Service `store` in `p7-store` (port 80)
- Both of the Route's references resolve

## Question 8 | Checkout is down

Task weight: 20%

Use context: `kubectl config use-context p7-a`

In namespace `p7-shop`, the Pod `client` gets no answer from
`http://checkout/hostname`. Make it work. Change Services and policies only.

- `client` gets an answer from a `checkout` Pod at `http://checkout/hostname`
- `stranger` in `p7-shop` still gets no answer from `checkout`
- The NetworkPolicy `checkout-ingress` still exists and still selects the `checkout` Pods
- The `checkout` Deployment is unchanged
