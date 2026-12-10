# Mock exam: Part VIII simulator

> **Exams:** CKNE (performance-based style)
> **Covers:** Chapters 59 to 63 (Part VIII: Advanced Traffic Management), except Chapter 62, which needs two clusters
> **Time:** 60 minutes · **Questions:** 8 · **Pass mark:** 67%
> **Lab tier:** 1 (kind, profile `cilium-kpr`, with Istio installed by the setup)

This is a timed, scored simulator in the style of killer.sh: weighted
questions, scored all at once, harder and more hurried than the real exam. It
uses only what Chapters 59 to 63 teach. Do it after Chapter 63. Chapter 62's
cross-cluster load balancing needs a second cluster, so it is left out here;
practise it in Chapter 62's own lab.

## How it works

```bash
make mock EXAM=part8          # build the exam (about five minutes); the clock starts when it is ready
make mock-score EXAM=part8    # score your answers, as often as you like
make mock-reset EXAM=part8    # start over from scratch
make mock-teardown EXAM=part8 # remove the exam
```

The exam runs on the `cilium-kpr` cluster: Cilium replaces kube-proxy and
has its BGP control plane, LB-IPAM, L2 announcements, and the egress gateway
switched on. The setup installs Istio (sidecar mode, with the Gateway API
Inference Extension) and removes it at teardown. `make mock` builds the
cluster if the current one runs another profile.

- **Context.** The exam creates the context `p8-a`. Each question starts with
  the command to switch to it; run it every time, as in the real exam.
- **Outside the cluster.** Three containers on the kind network:
  `p8-router` (FRR, `docker exec p8-router vtysh -c 'show bgp summary'`),
  `p8-client` (netshoot; it sends traffic for `10.80.0.0/24` to the router:
  `docker exec p8-client curl ...`), and `p8-bank` at `172.18.80.100`, which
  answers `/clientip` on port 8080 with the address it sees.
- **Nodes and Cilium.** Use `docker exec -it <node> bash` for a node, and
  `kubectl -n kube-system exec <cilium Pod> -c cilium-agent -- ...` for
  `cilium-dbg`. The nodes are `kbook-control-plane`, `kbook-worker`, and
  `kbook-worker2`.
- **Answer files.** Answers that are files go under `/tmp/kbook/part8/<question>/`.
  The folders already exist.
- **Documentation.** Allowed: `kubectl explain`, `--help`, kubernetes.io/docs,
  docs.cilium.io, istio.io, gateway-api.sigs.k8s.io, and
  gateway-api-inference-extension.sigs.k8s.io. Not allowed: this book's
  chapters and the solutions file, until you have scored.
- **Weights.** A question counts only when everything it asks for is right.

When you are done, run `make mock-score EXAM=part8`, then read
[`lab/solutions.md`](lab/solutions.md) for every question you missed.

> **Exam tip:** Questions 3, 4, and 8 are faults in things that already
> exist: read what is there (`kubectl get ... -o yaml`, the Gateway's log)
> before you create anything. They are worth 34% together.

---

## Question 1 | The edge router

Task weight: 16%

Use context: `kubectl config use-context p8-a`

The router `p8-router` (FRR, AS 65000, at `172.18.80.254`) accepts BGP
sessions from AS 65080. Only the two worker nodes may peer with it. Make the
`shop` Pods in `p8-edge` (port 8080) reachable from `p8-client` through an
address the router learns over BGP.

- The nodes `kbook-worker` and `kbook-worker2`, and no other node, are labelled `p8-bgp=peer`
- A CiliumBGPClusterConfig `p8` for the nodes labelled `p8-bgp=peer`: local ASN `65080`, one peer at `172.18.80.254` with ASN `65000`, using the peer config `p8`
- A CiliumBGPPeerConfig `p8`: family IPv4 unicast, sending the advertisements labelled `advertise: p8`
- A CiliumLoadBalancerIPPool `p8-bgp-pool` with the block `10.80.0.0/24`, for Services labelled `exposure: bgp`
- A Service `shop-lb` in `p8-edge`, labelled `exposure: bgp`: type `LoadBalancer`, port `80`, to the `shop` Pods on port 8080
- The router has exactly two established sessions (the workers), and a route for `shop-lb`'s address via both workers
- `p8-client` gets an answer from `shop` at `http://<that address>/hostname`, and `/tmp/kbook/part8/1/ip` contains the address

## Question 2 | The kiosk on the LAN

Task weight: 10%

Use context: `kubectl config use-context p8-a`

The `kiosk` Pods in `p8-lan` (port 8080) need an address on the kind network
itself, answered with ARP, with no router involved.

- A CiliumLoadBalancerIPPool `p8-l2-pool` with the block `172.18.80.0/28`, for the Services in namespace `p8-lan` (select them by the label `io.kubernetes.service.namespace`)
- A CiliumL2AnnouncementPolicy `p8-l2` that announces LoadBalancer addresses
- A Service `kiosk` in `p8-lan`: type `LoadBalancer`, port `80`, to the `kiosk` Pods on port 8080, with an address from `p8-l2-pool`
- `p8-client` gets an answer from `kiosk` at `http://<that address>/hostname`
- `/tmp/kbook/part8/2/node` contains the name of the node that answers ARP for that address

## Question 3 | Payments need a fixed address

Task weight: 14%

Use context: `kubectl config use-context p8-a`

The bank at `172.18.80.100` allows only the source address `172.18.80.50`,
which the node `kbook-worker2` already carries on `eth0`. The
CiliumEgressGatewayPolicy `payments-egress` should send the `payments` Pods'
traffic to the bank through `kbook-worker2` with that address, but the bank
still sees the nodes' own addresses. Test with
`kubectl -n p8-pay exec deploy/payments -- curl -s http://172.18.80.100:8080/clientip`.

- `kbook-worker2`, and no other node, is labelled `egress-gateway=true`
- The policy `payments-egress` keeps its destination `172.18.80.100/32` and its egress IP `172.18.80.50`
- The bank sees `172.18.80.50` for requests from both `payments` Pods

## Question 4 | One Pod outside the mesh

Task weight: 8%

Use context: `kubectl config use-context p8-a`

The namespace `p8-mesh` has Istio's sidecar injection switched on, but one of
its Pods runs without a sidecar.

- Every Pod in `p8-mesh` runs with an `istio-proxy` sidecar and is ready
- `client` in `p8-mesh` gets an answer from `http://orders/hostname`

## Question 5 | A canary with a deadline

Task weight: 14%

Use context: `kubectl config use-context p8-a`

In `p8-mesh`, the Service `web` selects the Deployments `web-v1` and `web-v2`
(label `version: v1` and `v2`). Test from `client`, for example
`kubectl -n p8-mesh exec deploy/client -c main -- curl -s http://web/hostname`.

- A DestinationRule `web` for the host `web`, with the subsets `v1` and `v2`, selected by the label `version`
- A VirtualService `web` for the host `web` with one HTTP route that sends 75% of requests to `v1` and 25% to `v2`
- Requests to `web` end after 1 second: from `client`, a 3-second request (`http://web/shell?cmd=sleep%203`) gets `504` within 2.5 seconds

## Question 6 | A flaky backend

Task weight: 10%

Use context: `kubectl config use-context p8-a`

In `p8-mesh`, the Service `flaky` has two endpoints, and one of them answers
every request with `503`.

- A VirtualService `flaky` for the host `flaky` retries a request up to 3 times on 5xx errors
- `client` gets `200` from `http://flaky/hostname`, every time

## Question 7 | Serve the chat model

Task weight: 16%

Use context: `kubectl config use-context p8-a`

In `p8-llm`, the Deployment `chat` runs two simulated model servers (label
`app: chat`, port 8000, model `kbook/chat-8b`), and `chat-epp` is an endpoint
picker configured for an InferencePool named `chat`. The Gateway `llm-gw`
(class `istio`) has no route for them yet. Test from `client`:

```bash
kubectl -n p8-llm exec deploy/client -- curl -s -i http://llm-gw-istio/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Hello", "max_tokens": 5}'
```

A 100-token answer (`"max_tokens": 100, "ignore_eos": true`) takes more than
five seconds. A response that the picker handled has the header
`x-went-into-resp-headers`.

- An InferencePool `chat` in `p8-llm` for the Pods labelled `app: chat` on port 8000, with the endpoint picker `chat-epp` on port 9002
- An HTTPRoute `chat` attached to `llm-gw` with one rule: requests whose path starts with `/v1` go to the InferencePool `chat`, with a request timeout of 120 seconds
- The route is accepted with its references resolved
- A 100-token completion through `llm-gw` is answered by a `chat` Pod, chosen by the picker

## Question 8 | Version 2 goes through its picker

Task weight: 12%

Use context: `kubectl config use-context p8-a`

In `p8-llm`, the HTTPRoute `chat-v2` sends `/v1` requests with the header
`x-model-version: v2` to the InferencePool `chat-v2` (Pods labelled
`app: chat-v2`, endpoint picker `chat-v2-epp`). Every such request gets `500`.

- Requests through `llm-gw` with the header `x-model-version: v2` are answered by a `chat-v2` Pod, chosen by its picker
- The pool `chat-v2` keeps `failureMode: FailClose`
