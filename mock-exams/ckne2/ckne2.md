# Mock exam: CKNE simulator, set 2

> **Exams:** CKNE (performance-based style)
> **Covers:** all five CKNE domains, weighted as in the curriculum: Core Infrastructure and CNI 15%, Service Networking and DNS 25%, Advanced Traffic Management 20%, Network Security and Policy 25%, Observability 15%
> **Time:** 120 minutes · **Questions:** 17 · **Pass mark:** 67%
> **Lab tier:** 1 (kind, profile `multi`: two clusters), with Docker, Helm, the `cilium` CLI, and `istioctl` on your path

This is the second full CKNE simulator, in the style of killer.sh: weighted
questions, scored all at once, and **harder and more hurried than the real
exam**. No question repeats one of the first simulator (`ckne`) or of the
Part mocks. Take it after `ckne`; Chapter 74's CKNE plan puts it in the last
week.

Where `ckne` is one cluster and Cilium only, this one is two clusters and a
service mesh. It asks about 17 of the curriculum's 22 competencies, among them
the eight that `ckne` leaves out: IPAM, Pods with several interfaces,
kube-proxy and its replacement, endpoint availability, traffic for LLMs,
services across clusters, authentication and authorization between Pods, and
tracing.

## How it works

```bash
make mock EXAM=ckne2           # build the exam (15 to 30 minutes); the clock starts when it is ready
make mock-score EXAM=ckne2     # score your answers, as often as you like
make mock-reset EXAM=ckne2     # start over from scratch
make mock-teardown EXAM=ckne2  # remove the exam and both clusters
```

The exam runs on the two clusters of the `multi` profile, `kbook` and
`kbook2`; `make mock` builds them if the current cluster runs another profile.
The setup then connects them with Cilium ClusterMesh, and gives `kbook`
Multus, Istio, and other Cilium settings than the profile's. That is why
teardown deletes both clusters: `make cluster` builds the default one again.
Four nodes and a mesh need about 8 GB of memory for Docker.

- **Contexts.** The exam creates two contexts: `ckne2-a` for `kbook` and
  `ckne2-b` for `kbook2`. Each question names the context to use. Run that
  command first, every time. Neither context has a default namespace.
- **The clusters.** Both run Cilium without kube-proxy and are connected with
  ClusterMesh (`cilium clustermesh status --context ckne2-a`). Only `kbook`
  has Istio (sidecars in some Namespaces, the GatewayClass `istio`, and the
  Gateway API Inference Extension) and Multus. In `kbook2`, the namespaces
  `c2-core`, `c2-shop`, and `c2-vault` exist too, with other workloads.
- **Shells.** Clients are Deployments with a container named `shell` that has
  `curl`, `dig`, `nc`, `tcpdump`, and `jq`. `probe` in `c2-core` of each
  cluster is the client for everything that names no other one; it has no
  sidecar:
  `kubectl -n c2-core exec deploy/probe -c shell -- curl -s -m 3 http://stock.c2-shop/hostname`.
  Every server answers `/hostname` with its Pod's name and
  `/echo?msg=<text>` with the text.
- **Gateways.** Both Gateways have no address outside the cluster. Reach
  them from `probe` in `kbook`. `front` (in `c2-edge`):
  `kubectl -n c2-core exec deploy/probe -c shell -- curl -s -m 3 -H 'Host: shop.c2.test' http://front-istio.c2-edge/hostname`.
  `llm-gw` (in `c2-llm`), with the same `kubectl exec`:
  `curl -s -m 10 -i http://llm-gw-istio.c2-llm/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Hello", "max_tokens": 2}'`.
  The response header `x-inference-pod` names the model server that answered.
- **Nodes.** `kbook-control-plane`, `kbook-worker`, `kbook2-control-plane`,
  and `kbook2-worker` (`docker exec <node> ...`).
- **Cilium and Hubble.** `cilium-dbg` and `hubble` are in every agent
  (container `cilium-agent` of the DaemonSet `cilium` in `kube-system`). There
  is no Hubble Relay: an agent shows the flows of its own node only, so ask
  the agent on the node of the Pod you are interested in.
- **Metrics and traces.** There is no Prometheus. A sidecar serves its metrics
  on port 15020 of its Pod, path `/stats/prometheus`. Jaeger runs in `c2-obs`
  (`http://jaeger.c2-obs:16686`, the UI and the API; ask it from `probe`), and
  Istio's mesh configuration knows it as the tracing provider `c2-jaeger`.
- **What the clients do** is in plain sight in their configuration. Answer
  from captures, metrics, traces, and flows instead: that is the exam.
- **Answer files.** Answers that are files go under
  `/tmp/kbook/ckne2/<question>/`. The folders already exist. An answer is one
  line with the value and nothing else.
- **Documentation.** Allowed: `kubectl explain`, `--help`, kubernetes.io/docs,
  kubernetes.io/blog, docs.cilium.io, and istio.io/latest/docs. Not allowed:
  this book's chapters and the solutions file, until you have scored.
- **Weights.** Every question has a task weight. A question counts only when
  everything it asks for is right; then you earn its whole weight.
- **Time.** `make mock-score` shows the time used. It never stops you.

When you are done, run `make mock-score EXAM=ckne2`, then read
[`lab/solutions.md`](lab/solutions.md) for every question you missed.

> **Exam tip:** Seven minutes per question, and every question names its
> cluster: more points are lost here to a command in the wrong context than to
> a wrong idea. Changes to CoreDNS and new traces need a minute to show; read
> the next question while you wait.

---

## Question 1 | Whose address is it?

Task weight: 5%

Use context: `kubectl config use-context ckne2-a`

A firewall outside the clusters logged an address it could not place. The
ConfigMap `ticket` in `c2-core` has it under the key `address`. It belongs to
a Pod in one of the two clusters.

- `/tmp/kbook/ckne2/1/node` contains the name of the node that Pod runs on
- `/tmp/kbook/ckne2/1/pod` contains the Pod, as `<namespace>/<name>`
- `/tmp/kbook/ckne2/1/room` contains the number of nodes that Pod's cluster can give a Pod range to at most, with its cluster CIDR and the size of its nodes' ranges as they are

## Question 2 | Three meters, two addresses

Task weight: 5%

Use context: `kubectl config use-context ckne2-a`

In `c2-plant`, the Deployment `meter` wants three Pods on `kbook-worker`,
each with a second interface `net1` on the network `meters`. One of the three
never starts.

- The NetworkAttachmentDefinition `meters` hands out the addresses `192.168.80.10` to `192.168.80.19` of `192.168.80.0/24`; it stays a `macvlan` network on `eth0` with `host-local` IPAM
- All three `meter` Pods are ready, each with an address of its own from that range on `net1`
- The Deployment `meter` is not changed

## Question 3 | An upload that is refused

Task weight: 5%

Use context: `kubectl config use-context ckne2-b`

In `c2-store`, the Deployment `uploader` cannot connect to
`http://store/hostname`: the request fails at once, not after a timeout, while
`probe` in `c2-core` gets an answer from `http://store.c2-store/hostname`. The team that owns `uploader` insists
on one thing: it must never reach `store`'s admin port, 9090.

- From `uploader`, `http://store/hostname` answers with the name of the `store` Pod
- From `uploader`, a request to `http://store:9090/hostname` still fails
- `uploader` keeps `harden` as its only init container; what `harden` runs may change
- `c2-store` has no NetworkPolicy and no CiliumNetworkPolicy
- The Deployment `store` is not changed, and `probe` still gets an answer from `http://store.c2-store:9090/hostname`

## Question 4 | One request, two different packets

Task weight: 6%

Use context: `kubectl config use-context ckne2-a` (and `ckne2-b` for the second cluster)

Both clusters have the same Service `echo` in `c2-core` (port 80, target port
8080, one Pod) and the same client `probe` next to it. When `probe` asks
`http://echo/hostname`, the packets that leave its `eth0` are not addressed
the same way in the two clusters. Capture them, and find the setting of
Cilium that explains the difference.

- `/tmp/kbook/ckne2/4/wire-a` contains the destination of those packets in `kbook`, as `address:port`
- `/tmp/kbook/ckne2/4/wire-b` contains the same for `kbook2`
- `/tmp/kbook/ckne2/4/coverage-a` contains the value that `cilium-dbg status --verbose` shows as `Socket LB Coverage` in `kbook`
- `/tmp/kbook/ckne2/4/coverage-b` contains the same for `kbook2`

## Question 5 | Members that wait for each other

Task weight: 5%

Use context: `kubectl config use-context ckne2-b`

In `c2-quorum`, the three Pods of the StatefulSet `quorum` have been running
for a while, and none of them ever becomes ready. The StatefulSet is right as
it is: a member opens its port when it has found all three members.

- All three Pods of `quorum` are ready
- The Service `quorum` stays headless, with the selector `app: quorum`
- The StatefulSet `quorum` is not changed

## Question 6 | A shop behind the Gateway

Task weight: 7%

Use context: `kubectl config use-context ckne2-a`

The Gateway `front` in `c2-edge` accepts Routes from every Namespace. Publish
the shop of `c2-web` behind it, under the host name `shop.c2.test`, with one
HTTPRoute.

- An HTTPRoute `shop` in `c2-web`, attached to `front`, with `shop.c2.test` as its only host name; `front` accepts it
- Paths that start with `/api` go to the Service `api` without that prefix: `/api/hostname` reaches `api` as `/hostname`
- Exactly `/old` is answered with a redirect to `/new`, status 301
- Everything else goes to the Service `site`
- Other host names still get a 404 from `front`

## Question 7 | Old names for new Services

Task weight: 7%

Use context: `kubectl config use-context ckne2-b`

Applications that moved into `kbook2` still call their neighbours by names
from the old data centre: `db.legacy.corp`, `cache.legacy.corp`, and more to
come. Make the cluster's DNS answer every such name with the Service of the
same name in `c2-legacy`, without a list of names.

- On every CoreDNS replica, `<name>.legacy.corp` answers with an A record for exactly that name, carrying the ClusterIP of the Service `<name>` in `c2-legacy` (`db` and `cache` exist today)
- A name without such a Service, like `nosuch.legacy.corp`, answers `NXDOMAIN`
- Cluster names still resolve, and the Corefile keeps its `multicluster clusterset.local` line
- From `probe` in `c2-core`, `http://db.legacy.corp/hostname` answers with the name of the `db` Pod

## Question 8 | Half of the stock is missing

Task weight: 7%

Use context: `kubectl config use-context ckne2-a` (and `ckne2-b` for the second cluster)

`stock` in `c2-shop` is meant to be one Service for both clusters: each
cluster has a `stock` Pod and a Service `stock` marked as global. Still,
`probe` (in `c2-core` of each cluster) is only ever answered by the Pod of its
own cluster.

- From `probe` in `kbook`, requests to `http://stock.c2-shop/hostname` are answered by the `stock` Pods of both clusters
- From `probe` in `kbook2`, they are answered only by `kbook2`'s own Pod as long as it is ready, and by `kbook`'s otherwise
- Both Services stay global; `kbook`'s Service states no preference of its own
- The Deployments `stock-kbook` and `stock-kbook2` are not changed

## Question 9 | Reports for the other cluster

Task weight: 6%

Use context: `kubectl config use-context ckne2-b` (and `ckne2-a` for the first cluster)

The Service `reports` in `c2-data` exists only in `kbook2`. `kbook` should
reach it by its clusterset name, through the Multi-Cluster Services API, and
`reports` must not become a global Service.

- `kbook2` has a ServiceExport `reports` in `c2-data`
- From `probe` in `c2-core` of `kbook`, `http://reports.c2-data.svc.clusterset.local/hostname` answers with the name of the `reports` Pod of `kbook2`
- The Service `reports` has no `service.cilium.io/global` annotation, and the Deployment `reports-kbook2` is not changed
- No Pod runs in `c2-data` of `kbook`

## Question 10 | Two pools of model servers

Task weight: 7%

Use context: `kubectl config use-context ckne2-a`

In `c2-llm`, the Gateway `llm-gw` sends completions to the InferencePool
`chat`, and every request fails. The pool was written for last year's model
servers. Repair it, then send a share of the requests to the new pool
`chat-v2`, which works.

- The InferencePool `chat` selects the Pods of the Deployment `chat` (`app: chat`) on the port they listen on, 8000; it keeps its endpoint picker `chat-epp` on port 9002, failing closed
- The HTTPRoute `chat` has one rule with two backends: the InferencePool `chat` with weight 4 and the InferencePool `chat-v2` with weight 1
- Completions through `llm-gw` succeed, each placed by an endpoint picker, and both pools answer some of them

## Question 11 | Who may read the records?

Task weight: 7%

Use context: `kubectl config use-context ckne2-a`

In `c2-clinic`, everyone in the mesh can ask `records` for anything. `doctor`
and `nurse` (in `c2-clinic`) and `auditor` (in `c2-audit`) each run under a
ServiceAccount of their own name. Limit `records` to the following, and
refuse everything else with a 403.

- `doctor` may `GET` and `POST` paths under `/patients/`
- `nurse` may `GET` paths under `/patients/`, and nothing more
- Workloads of the Namespace `c2-audit` may `GET` exactly `/audit`
- Paths under `/patients/sealed/` are refused to everyone
- Everything else is refused, also to `probe` in `c2-core`, which has no sidecar

## Question 12 | The reporter of the other cluster

Task weight: 6%

Use context: `kubectl config use-context ckne2-a`

In `c2-vault` of `kbook`, the NetworkPolicy `vault` lets Pods labelled
`app: reporter` reach `vault` on port 8080. `kbook2` has a `reporter` with the
same label in its own `c2-vault`, and a global Service `vault` without Pods,
so that `http://vault/hostname` means the same in both clusters. Yet
`kbook2`'s `reporter` gets no answer.

- From `reporter` in both clusters, `http://vault/hostname` answers with the name of the `vault` Pod
- From `stranger` in both clusters, the same request gets no answer
- The NetworkPolicy `vault` is not changed

## Question 13 | Only mutual TLS, with one exception

Task weight: 6%

Use context: `kubectl config use-context ckne2-a`

`c2-pay` is in the mesh: `teller` calls `ledger` on port 80 (the container's
port 8080) and on its admin port 9090. From now on the Namespace accepts
mutual TLS only. One exception: an old monitoring system without a sidecar
must still reach `ledger`'s port 9090 in plain text; `probe` in `c2-core`
stands in for it.

- A PeerAuthentication for the whole Namespace `c2-pay` with the mode `STRICT`
- From `probe`, `http://ledger.c2-pay/hostname` gets no answer, and `http://ledger.c2-pay:9090/hostname` answers with the name of the `ledger` Pod
- From `teller`, `http://ledger/hostname` and `http://ledger:9090/hostname` both answer with the name of the `ledger` Pod
- The Deployments `ledger` and `teller` are not changed

## Question 14 | A backend that speaks only TLS

Task weight: 6%

Use context: `kubectl config use-context ckne2-a`

`archive` in `c2-archive` serves HTTPS only, with a certificate for the name
`archive.c2.internal` from the team's own CA; the CA's certificate is in the
ConfigMap `archive-ca` (key `ca.crt`). The HTTPRoute `archive` publishes it
behind the Gateway `front` as `archive.c2.test`, but `front` speaks plain HTTP
to it, and `archive` answers with an error. Make the Gateway speak TLS to
`archive` and check its certificate.

- A BackendTLSPolicy `archive` in `c2-archive` for the Service `archive`, which validates the certificate against the ConfigMap `archive-ca` and the host name `archive.c2.internal`
- Through `front`, `http://archive.c2.test/hostname` answers with the name of the `archive` Pod
- The HTTPRoute `archive` and the Deployment `archive` are not changed, and `c2-archive` has no DestinationRule

## Question 15 | Who calls rates so often?

Task weight: 5%

Use context: `kubectl config use-context ckne2-a`

In `c2-quotes`, `loadgen` asks `web` for a page every five seconds; `web`
calls `quotes` and `news`, and those call `rates`. `rates` gets far more
requests than pages are served. No request in the Namespace is traced yet.

- A Telemetry `tracing` for the whole Namespace `c2-quotes` that sends a trace of every request to the provider `c2-jaeger`
- `/tmp/kbook/ckne2/15/caller` contains the name of the service that calls `rates` more than once for one page (`quotes` or `news`)
- `/tmp/kbook/ckne2/15/calls` contains how many times it calls `rates` for one page

## Question 16 | Three desks at the counter

Task weight: 5%

Use context: `kubectl config use-context ckne2-a`

In `c2-fx`, the Deployments `desk-a`, `desk-b`, and `desk-c` call `fx`, all
through their sidecars. Answer from the metrics of `fx`'s sidecar.

- `/tmp/kbook/ckne2/16/busiest` contains the name of the desk that has sent `fx` the most requests
- `/tmp/kbook/ckne2/16/failing` contains the name of the desk whose requests `fx` answers with an error every time
- `/tmp/kbook/ckne2/16/status` contains the HTTP status of those answers

## Question 17 | A knock at the wrong door

Task weight: 5%

Use context: `kubectl config use-context ckne2-a` (and `ckne2-b` for the second cluster)

Three Deployments in `c2-ops` of `kbook2` call `vault`, and `vault`'s policy
in `kbook` refuses all three. Two of them ask for `vault`'s HTTP port
(container port 8080). The third tries another port. Find it in Hubble's
flows.

- `/tmp/kbook/ckne2/17/visitor` contains that Deployment, as `<namespace>/<name>`
- `/tmp/kbook/ckne2/17/port` contains the port of `vault` it tries to reach
