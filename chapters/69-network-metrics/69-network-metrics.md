# Chapter 69: Analyzing network health with metrics

> **Exams:** CKNE · D5 Observability (Analyzing Network Health Using Metrics)
> **Difficulty:** Advanced
> **Time:** ~50 min reading, ~45 min lab
> **Lab tier:** 1 (kind, profile `cilium-kpr`; the lab installs Prometheus and Istio itself)
> **Prerequisites:** Chapter 42 (TCP), Chapter 58 (Hubble), Chapter 61 (service mesh), Chapter 65 (Cilium's HTTP rules)

## Learning objectives

After this chapter you can:

- Name the four golden signals and say which metric shows each one for a network path
- Install Prometheus, see what it scrapes and why, and query it over its HTTP API
- Read and write PromQL: selectors, `rate()`, `sum by`, ratios, and `histogram_quantile()`
- Turn on Hubble's metrics with the right labels, and know which traffic they see
- Use Istio's request metrics, and tell the source reporter from the destination reporter
- Find drops, resets, and retransmissions, and show a query on a Grafana dashboard

## Concepts

### What "healthy" means

A network path is healthy when requests across it arrive, quickly, and
without errors. The four **golden signals** turn that into numbers you can
watch:

| Signal | The question | For a network path |
| --- | --- | --- |
| Traffic | How much is asked of it? | requests per second, connections per second, bytes per second |
| Errors | How much of it fails? | the share of 5xx responses, dropped packets, reset connections |
| Latency | How long does it take? | request duration: the median (p50) and the slow tail (p99) |
| Saturation | How close is it to full? | retransmissions, queued requests, a full connection tracking table |

An average hides the slow tail: if one request in a hundred takes a second,
the average barely moves, but every user who loads a page that makes a
hundred requests waits a second. So latency is read as a **percentile**: the
p99 is the duration that 99% of requests stay under.

### Prometheus

**Prometheus** collects metrics by pulling them. Every few seconds it
**scrapes** each target: an HTTP GET to an address like
`http://10.244.1.7:9965/metrics`, which answers with plain text, one line per
number:

```text
# TYPE hubble_drop_total counter
hubble_drop_total{destination_workload="api",reason="POLICY_DENIED",source_app="stranger"} 112
```

A **metric** is a name (`hubble_drop_total`) with **labels** (key-value pairs
in braces). Each combination of name and label values is its own **time
series**: Prometheus stores its value at every scrape. Programs that serve
`/metrics` for something else (the kernel, a database) are called
**exporters**.

Prometheus finds its targets with Kubernetes service discovery: it watches
Pods, Services, and nodes. Which of them it scrapes is decided by its own
configuration, and the community Helm chart's configuration follows a
convention: it scrapes every Pod, and every Service's endpoints, annotated
`prometheus.io/scrape: "true"`, at the port in `prometheus.io/port` and the
path in `prometheus.io/path` (default `/metrics`). The annotations are not a
Kubernetes feature; another Prometheus setup (the Prometheus Operator, with
ServiceMonitor objects) ignores them.

Metrics come in three types:

- A **counter** only goes up (requests served, packets dropped), and falls to
  zero when the program restarts. Its value alone means little; what matters
  is how fast it grows.
- A **gauge** goes up and down (connections open, memory used).
- A **histogram** counts observations in buckets: `_bucket{le="0.25"}` counts
  the requests that took 0.25 seconds or less ("less or equal"), and every
  bucket includes the smaller ones. It also has `_count` and `_sum`. The
  bucket divided by `_count` is the share of requests that were fast enough.
  (Prometheus 3 writes whole numbers with a decimal: a sidecar's `le="250"`
  is stored as `le="250.0"`.)

Every label value multiplies the number of series. Labels like a workload or
a status code are fine; a label with the client's address or the request's
path can create a series per client or per URL, and that number
(**cardinality**) is what fills Prometheus's memory.

### PromQL in five moves

**PromQL** is Prometheus's query language. Five moves answer most network
questions:

1. **Select** series by name and labels: `hubble_http_requests_total{destination_namespace="shop", status=~"5.."}`. Matchers are `=`, `!=`, `=~` (regular expression), and `!~`.
2. **Rate** a counter: `rate(hubble_http_requests_total[2m])` is the average increase per second over the last two minutes, for each series. `[2m]` makes a **range vector** (every sample in the window), and `rate()` turns it back into one number per series. It handles counter resets. The window must hold at least two scrapes.
3. **Aggregate** with `sum by (destination_workload) (...)`: add up the series that share the listed labels, and drop the others.
4. **Divide** two aggregates to get a share: the 5xx rate divided by the total rate is the error ratio, matched on the labels both sides keep.
5. **Estimate a percentile** from a histogram: `histogram_quantile(0.99, sum by (le, destination_workload) (rate(..._bucket[2m])))`. The sum must keep `le`, or there are no buckets left to estimate from. The result is interpolated inside the bucket where the 99th percentile falls, so it is only as precise as the buckets.

Always `rate()` first and `sum` after: a sum of counters from several Pods
is not a counter (one Pod restarting makes it fall), so `rate(sum(...))`
gives nonsense.

### Where network metrics come from

**Hubble's metrics.** Each Cilium agent turns the flows it sees (Chapter 58)
into counters, served on port 9965 and behind the headless Service
`hubble-metrics`, which carries the `prometheus.io` annotations. They are
off until `hubble.metrics.enabled` lists them in the Helm values:

| Metric option | Series | Sees |
| --- | --- | --- |
| `flow` | `hubble_flows_processed_total` (by type and verdict) | every flow |
| `drop` | `hubble_drop_total` (by reason) | dropped packets |
| `tcp` | `hubble_tcp_flags_total` (by flag) | SYN, SYN-ACK, FIN, RST |
| `dns` | `hubble_dns_queries_total`, `hubble_dns_responses_total` | only lookups that go through Cilium's DNS proxy (a policy with DNS rules) |
| `httpV2` | `hubble_http_requests_total` (by method and status), `hubble_http_request_duration_seconds` | only requests that go through Cilium's HTTP proxy (a policy with HTTP rules) |

Each option takes `labelsContext=` with the labels to add, such as
`source_namespace`, `source_app`, `source_workload`, `source_pod`, and the
same for `destination_`. Which ones are filled depends on what the agent
that records the flow knows. An ingress drop or an HTTP request through the
proxy is recorded on the server's node, which knows its own Pods well,
owners included, but knows a client on another node only by its address and
security identity. In this book's cluster, `source_workload` stayed empty
for clients on other nodes, while `source_app` (the `app` label, part of the
identity every node knows) and `source_pod` were always filled. Label the
source by app, the destination by workload.

The agent has its own metrics as well (`cilium_drop_count_total`,
`cilium_forward_count_total`, and the state of its maps), on port 9962 when
`prometheus.enabled=true`. The `cilium-kpr` profile leaves them off.

**Istio's metrics.** Every sidecar counts the requests it handles:
`istio_requests_total` (with `source_workload`, `destination_workload`,
`response_code`, and more) and the histogram
`istio_request_duration_milliseconds`. The injector annotates every Pod
with `prometheus.io/scrape: "true"`, port 15020, and path
`/stats/prometheus`, where the sidecar serves its own metrics merged with the
application's. A request between two sidecars is counted twice, once by
each: the label `reporter` says which (`source` or `destination`). Pick
one reporter in every query, or the request is counted twice. The
destination's duration is the time spent in the server; the source's adds
the network and the server's sidecar.

**The kernel's counters.** A retransmission (Chapter 52) is counted by the
TCP stack that sends it: in the network namespace of the Pod for a Pod's
connections (`nstat TcpRetransSegs` in the Pod), in the node's for the
node's own. The Prometheus node exporter (left out here) serves the node's
as `node_netstat_Tcp_RetransSegs`; neither Hubble nor Istio counts them.

### Dashboards

**Grafana** draws **dashboards**: pages of panels, each one a query (usually
PromQL) against a data source, drawn as a graph, a number, or a table. A
dashboard is a JSON document; Cilium and Istio publish ready-made ones for
their metrics. Grafana adds no data of its own: if a query returns nothing in
Prometheus, the panel is empty too.

### Packet walk: from a dropped packet to a number

```mermaid
sequenceDiagram
    participant S as stranger Pod (kbook-worker2)
    participant D as Cilium datapath on kbook-worker
    participant H as Hubble in the Cilium agent
    participant P as Prometheus
    participant G as Grafana
    S->>D: TCP SYN to api:8080
    D->>D: ingress policy for api: stranger's identity not allowed, drop
    D->>H: drop event (reason POLICY_DENIED, source and destination identity)
    H->>H: hubble_drop_total{reason="POLICY_DENIED", source_app="stranger", destination_workload="api"} += 1
    P->>H: GET :9965/metrics (every 10 s)
    H->>P: the counter's current value
    G->>P: rate(hubble_drop_total[1m]) for the last hour
    P->>G: drops per second, one value per step
```

*Text description:* A Pod on kbook-worker2 sends a SYN to the api Pod on
kbook-worker. The Cilium datapath on kbook-worker checks api's ingress
policy, finds that the sender's identity is not allowed, and drops the
packet. It reports the drop to Hubble in the local Cilium agent, which adds
one to the counter `hubble_drop_total` with the labels for the reason, the
source app, and the destination workload. Every ten seconds Prometheus
scrapes the agent's metrics on port 9965 and stores the counter's value.
Grafana asks Prometheus for the rate of that counter over time, and gets
drops per second back.

> **Why this matters for Kubernetes:** Pods come and go, and their addresses
> with them; a packet capture from yesterday names addresses that now belong
> to someone else. Metrics labelled by namespace, app, and workload survive
> every restart, so you can still compare this hour's error ratio for `api`
> with last week's, and see the moment a rollout made it change.

## Guided walkthrough

The walkthrough runs on the `cilium-kpr` profile (`make cluster
PROFILE=cilium-kpr`) with `helm`, `istioctl`, and `jq`, at the versions in
`versions.env`. Step 2 changes Cilium's Helm values and restarts its agents;
Step 8 puts them back. Run it from the repository's root, and clean up at the
end.

### Step 1: Install Prometheus and see what it scrapes

Install the community chart with the Prometheus server only (no
Alertmanager, no exporters, no disk), scraping every 10 seconds:

```bash
kubectl create namespace monitoring
helm install prometheus prometheus --repo https://prometheus-community.github.io/helm-charts --version 31.2.0 -n monitoring \
  --set alertmanager.enabled=false --set kube-state-metrics.enabled=false \
  --set prometheus-pushgateway.enabled=false --set prometheus-node-exporter.enabled=false \
  --set server.persistentVolume.enabled=false --set server.global.scrape_interval=10s --wait
kubectl -n monitoring get pods
```

```text
namespace/monitoring created
NAME: prometheus
LAST DEPLOYED: Fri Dec 11 20:33:51 2026
NAMESPACE: monitoring
STATUS: deployed
REVISION: 1
TEST SUITE: None
...
NAME                               READY   STATUS    RESTARTS   AGE
prometheus-server-b4cb795b-9jcz2   2/2     Running   0          56s
```

Forward its port, and define a small helper that runs a query through the
HTTP API and prints one line per series: its labels, then its value.

```bash
kubectl -n monitoring port-forward service/prometheus-server 9090:80 >/dev/null 2>&1 &
promql() { curl -s localhost:9090/api/v1/query --data-urlencode "query=$1" | jq -r '.data.result[] | "\(.metric | del(.__name__) | tostring)  \(.value[1])"'; }
```

Which targets did it find? The API lists each one with its job (a group of
targets in the scrape configuration), its URL, and whether the last scrape
worked:

```bash
curl -s localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | "\(.labels.job)  \(.scrapeUrl)  \(.health)"' | sort
```

```text
kubernetes-api-servers  https://172.18.0.2:6443/metrics  up
kubernetes-nodes  https://172.18.0.2:10250/metrics  up
kubernetes-nodes  https://172.18.0.3:10250/metrics  up
kubernetes-nodes  https://172.18.0.4:10250/metrics  up
kubernetes-nodes-cadvisor  https://172.18.0.2:10250/metrics/cadvisor  up
kubernetes-nodes-cadvisor  https://172.18.0.3:10250/metrics/cadvisor  up
kubernetes-nodes-cadvisor  https://172.18.0.4:10250/metrics/cadvisor  up
kubernetes-pods  http://172.18.0.3:9963/metrics  up
kubernetes-service-endpoints  http://10.244.1.175:9153/metrics  up
kubernetes-service-endpoints  http://10.244.1.69:9153/metrics  up
kubernetes-service-endpoints  http://172.18.0.2:9964/metrics  up
kubernetes-service-endpoints  http://172.18.0.3:9964/metrics  up
kubernetes-service-endpoints  http://172.18.0.4:9964/metrics  up
prometheus  http://localhost:9090/metrics  up
```

The API server, the kubelets, and cAdvisor (the kubelet's container
metrics) come from fixed jobs. The rest are annotated: the Cilium operator's
Pod (port 9963), and the endpoints of two Services, CoreDNS's (port 9153)
and `cilium-envoy`'s (port 9964, one per node). CoreDNS's Service shows the
convention:

```bash
kubectl -n kube-system get service kube-dns -o jsonpath='{.metadata.annotations}{"\n"}'
```

```text
{"prometheus.io/port":"9153","prometheus.io/scrape":"true"}
```

Nothing from Hubble yet: its metrics are off.

### Step 2: Switch on Hubble's metrics

The values file lists five metrics; four carry labels for the source and
the destination:

```yaml
hubble:
  metrics:
    enabled:
      - "dns:labelsContext=source_namespace,source_app"
      - "drop:labelsContext=source_namespace,source_app,destination_namespace,destination_workload"
      - "tcp:labelsContext=source_namespace,source_app,destination_namespace,destination_workload"
      - flow
      - "httpV2:labelsContext=source_namespace,source_app,destination_namespace,destination_workload"
```

A file, because `--set` splits a value at its commas. `--reuse-values` keeps
the profile's other settings, and the agents read the change when they
restart:

```bash
helm upgrade cilium cilium --repo https://helm.cilium.io --version 1.20.5 -n kube-system --reuse-values -f chapters/69-network-metrics/manifests/hubble-metrics.yaml
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
```

```text
Release "cilium" has been upgraded. Happy Helming!
NAME: cilium
LAST DEPLOYED: Fri Dec 11 20:35:25 2026
NAMESPACE: kube-system
STATUS: deployed
REVISION: 28
...
daemonset.apps/cilium restarted
...
daemon set "cilium" successfully rolled out
```

The chart created the Service `hubble-metrics`, annotated for Prometheus:

```bash
kubectl -n kube-system get service hubble-metrics -o yaml | grep 'prometheus.io'
```

```text
    prometheus.io/port: "9965"
    prometheus.io/scrape: "true"
```

What Prometheus will read is plain text. Ask one agent directly, from its
node:

```bash
docker exec kbook-worker curl -s localhost:9965/metrics | grep -E '^# (HELP|TYPE) hubble_flows_processed_total|^hubble_flows_processed_total' | head -6
```

```text
# HELP hubble_flows_processed_total Total number of flows processed
# TYPE hubble_flows_processed_total counter
hubble_flows_processed_total{protocol="ICMPv4",subtype="to-overlay",type="Trace",verdict="FORWARDED"} 2
hubble_flows_processed_total{protocol="ICMPv6",subtype="",type="Drop",verdict="DROPPED"} 1
hubble_flows_processed_total{protocol="TCP",subtype="to-endpoint",type="Trace",verdict="FORWARDED"} 211
hubble_flows_processed_total{protocol="TCP",subtype="to-network",type="Trace",verdict="FORWARDED"} 75
```

### Step 3: Traffic, errors, and latency from Hubble

The shop has `api` (agnhost), `web`, which calls it twice a second (one
request in ten asks for a 503, one in five takes a second), and `stranger`,
which api's CiliumNetworkPolicy turns away. The policy allows only GET from
`web`, and its HTTP rule sends api's traffic through Cilium's proxy, so
Hubble sees each request.

```bash
kubectl create namespace shop
kubectl -n shop apply -f chapters/69-network-metrics/manifests/shop.yaml
kubectl -n shop rollout status deployment --timeout=300s
```

```text
namespace/shop created
deployment.apps/api created
service/api created
deployment.apps/web created
deployment.apps/stranger created
ciliumnetworkpolicy.cilium.io/api created
...
deployment "web" successfully rolled out
```

After two minutes of traffic, the first signal, traffic: requests per
second, by source app and destination workload.

```bash
promql 'sum by (source_app, destination_workload) (rate(hubble_http_requests_total{destination_namespace="shop"}[1m]))'
```

```text
{"destination_workload":"api","source_app":"web"}  1.7600000000000002
```

Errors: split by status, then as a ratio. The ratio's two sides keep only
`destination_workload`, so they match on it:

```bash
promql 'sum by (destination_workload, status) (rate(hubble_http_requests_total{destination_namespace="shop"}[1m]))'
promql 'sum by (destination_workload) (rate(hubble_http_requests_total{destination_namespace="shop", status=~"5.."}[2m])) / sum by (destination_workload) (rate(hubble_http_requests_total{destination_namespace="shop"}[2m]))'
```

```text
{"destination_workload":"api","status":"200"}  1.62
{"destination_workload":"api","status":"503"}  0.14
{"destination_workload":"api"}  0.07731958762886597
```

About 8%: of every thirteen requests `web` makes, one asks for a 503. Latency, as the
median and the 99th percentile, in seconds:

```bash
promql 'histogram_quantile(0.5, sum by (le, destination_workload) (rate(hubble_http_request_duration_seconds_bucket{destination_namespace="shop"}[2m])))'
promql 'histogram_quantile(0.99, sum by (le, destination_workload) (rate(hubble_http_request_duration_seconds_bucket{destination_namespace="shop"}[2m])))'
```

```text
{"destination_workload":"api"}  0.0032993197278911564
{"destination_workload":"api"}  2.4029999999999996
```

The median is 3 ms. The p99 says 2.4 seconds, but no request takes more than
about one. The buckets show why:

```bash
promql 'sum by (le) (increase(hubble_http_request_duration_seconds_bucket{destination_workload="api"}[2m]))' | sort -t'"' -k4 -g
```

```text
{"le":"0.005"}  160.36363636363635
{"le":"0.01"}  161.45454545454544
{"le":"0.025"}  162.54545454545453
{"le":"0.05"}  164.72727272727272
{"le":"0.1"}  174.54545454545453
{"le":"0.25"}  178.9090909090909
{"le":"0.5"}  178.9090909090909
{"le":"1.0"}  178.9090909090909
{"le":"2.5"}  211.63636363636363
{"le":"5.0"}  211.63636363636363
{"le":"10.0"}  211.63636363636363
{"le":"+Inf"}  211.63636363636363
```

About 212 requests in two minutes; 179 took 0.25 seconds or less, and the
other 33 (the one-second requests, slightly over 1.0) fall between 1.0 and
2.5. The 99th percentile is request 209.5, near the top of that bucket, and
`histogram_quantile()` assumes the requests are spread evenly across the
bucket: 1.0 + 1.5 × (209.5 − 178.9) / 32.7 ≈ 2.4. The estimate is only as
good as the buckets; "the p99 is somewhere between 1 and 2.5 seconds" is
what the data says.

### Step 4: Drops and TCP flags

The `stranger`'s requests never reach api:

```bash
promql 'sum by (reason, source_app, destination_workload) (rate(hubble_drop_total{destination_namespace="shop"}[1m]))'
```

```text
{"destination_workload":"api","reason":"POLICY_DENIED","source_app":"stranger"}  1
```

One drop a second: `stranger` tries once a second, and each try is a SYN
that the policy drops. The flow metric shows all the verdicts across the
cluster:

```bash
promql 'sum by (type, verdict) (rate(hubble_flows_processed_total[1m]))'
```

```text
{"type":"Trace","verdict":"FORWARDED"}  58.580000000000005
{"type":"Drop","verdict":"DROPPED"}  0.54
{"type":"L7","verdict":"FORWARDED"}  3.52
{"type":"PolicyVerdict","verdict":"DROPPED"}  0.5
{"type":"PolicyVerdict","verdict":"REDIRECTED"}  1.76
```

`L7` flows are the HTTP requests and responses the proxy saw (twice 1.76),
and `REDIRECTED` is a policy verdict that sent a new connection to the
proxy. The TCP flags show the shape of connections; a rate of `RST` next to
`SYN` would mean connections refused or cut:

```bash
promql 'sum by (flag, source_app) (rate(hubble_tcp_flags_total{destination_workload="api"}[1m]))'
```

```text
{"flag":"FIN","source_app":"web"}  2.18
{"flag":"SYN","source_app":"web"}  3.94
```

### Step 5: Retransmissions

Neither Hubble nor Istio counts retransmissions; the client's TCP stack
does, in its own network namespace. `web` has `NET_ADMIN`, so it can make
its own network lose one packet in five with `tc netem`:

```bash
kubectl -n shop exec deploy/web -- nstat -az TcpRetransSegs
kubectl -n shop exec deploy/web -- tc qdisc add dev eth0 root netem loss 20%
kubectl -n shop exec deploy/web -- sh -c 'for i in $(seq 1 10); do curl -s -o /dev/null -w "%{time_total} " http://api/hostname; done; echo'
kubectl -n shop exec deploy/web -- nstat -az TcpRetransSegs
kubectl -n shop exec deploy/web -- tc qdisc del dev eth0 root
```

```text
#kernel
TcpRetransSegs                  0                  0.0
0.006463 2.008504 2.007032 1.468234 0.005722 0.008207 2.005510 2.015442 0.024337 2.007430
#kernel
TcpRetransSegs                  7                  0.0
```

Seven segments sent again, and six of the ten requests took one and a half
to two seconds instead of a few milliseconds: every lost packet waits for a timeout
before it goes again. Every request still succeeded, so the error ratio
stays flat while the latency's tail grows. That is saturation's usual first
sign.

### Step 6: Istio's metrics

Install istiod and a mesh namespace: `catalog` and `reviews` (agnhost), and
`loadgen`, which calls both twice a second. One catalog request in ten asks
for a 503; one reviews request in three takes a second.

```bash
istioctl install -y --set profile=minimal
kubectl create namespace mesh
kubectl label namespace mesh istio-injection=enabled
kubectl -n mesh apply -f chapters/69-network-metrics/manifests/mesh.yaml
kubectl -n mesh rollout status deployment --timeout=300s
```

```text
✔ Istiod installed 🧠
- Pruning removed resources
✔ Installation complete
namespace/mesh created
namespace/mesh labeled
deployment.apps/catalog created
service/catalog created
deployment.apps/reviews created
service/reviews created
deployment.apps/loadgen created
...
deployment "reviews" successfully rolled out
```

The injector annotated the Pods for Prometheus:

```bash
kubectl -n mesh get pod -l app=catalog -o jsonpath='{.items[0].metadata.annotations}' | jq '. | with_entries(select(.key | startswith("prometheus.io")))'
```

```json
{
  "prometheus.io/path": "/stats/prometheus",
  "prometheus.io/port": "15020",
  "prometheus.io/scrape": "true"
}
```

After two minutes, the request rate by reporter:

```bash
promql 'sum by (reporter, source_workload, destination_workload, response_code) (rate(istio_requests_total{destination_workload_namespace="mesh"}[1m]))'
```

```text
{"destination_workload":"catalog","reporter":"source","response_code":"200","source_workload":"loadgen"}  1.1400000000000001
{"destination_workload":"reviews","reporter":"source","response_code":"200","source_workload":"loadgen"}  1.52
{"destination_workload":"reviews","reporter":"destination","response_code":"200","source_workload":"loadgen"}  1.5
{"destination_workload":"catalog","reporter":"destination","response_code":"200","source_workload":"loadgen"}  1.12
{"destination_workload":"catalog","reporter":"destination","response_code":"503","source_workload":"loadgen"}  0.1
{"destination_workload":"catalog","reporter":"source","response_code":"503","source_workload":"loadgen"}  0.1
```

Every request is there twice, once from each sidecar. The p99 per workload,
first as the server's sidecar measured it, then as the client's:

```bash
promql 'histogram_quantile(0.99, sum by (le, destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter="destination", destination_workload_namespace="mesh"}[2m])))'
promql 'histogram_quantile(0.99, sum by (le, destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter="source", destination_workload_namespace="mesh"}[2m])))'
```

```text
{"destination_workload":"reviews"}  979.9999999999999
{"destination_workload":"catalog"}  14.875000000000114
{"destination_workload":"catalog"}  24.250000000000004
{"destination_workload":"reviews"}  979.9999999999999
```

`reviews` is the slow one, about a second at p99. For `catalog`, the client
saw 24 ms where the server saw 15: the difference is the path between them,
two sidecars and the network. The median is under a millisecond for both:

```bash
promql 'histogram_quantile(0.5, sum by (le, destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter="destination", destination_workload_namespace="mesh"}[2m])))'
```

```text
{"destination_workload":"reviews"}  0.9477611940298507
{"destination_workload":"catalog"}  0.7465277777777778
```

### Step 7: A Grafana dashboard

Install Grafana with Prometheus as its data source. The values file lets
anyone who reaches it in as an admin, which is fine for a lab and nowhere
else. Helm warns that the chart is deprecated in this repository; the pinned
version still installs.

```bash
helm install grafana grafana --repo https://grafana.github.io/helm-charts --version 10.5.15 -n monitoring -f chapters/69-network-metrics/manifests/grafana-values.yaml --wait
kubectl -n monitoring port-forward service/grafana 3000:80 >/dev/null 2>&1 &
curl -s localhost:3000/api/health
```

```text
WARNING: This chart is deprecated
NAME: grafana
LAST DEPLOYED: Fri Dec 11 20:43:09 2026
NAMESPACE: monitoring
STATUS: deployed
REVISION: 1
...
{
  "database": "ok",
  "version": "12.3.1",
  "commit": "3a1c80ca7ce612f309fdc99338dd3c5e486339be"
}
```

```bash
curl -s localhost:3000/api/datasources | jq -r '.[] | "\(.name) \(.type) \(.url)"'
```

```text
Prometheus prometheus http://prometheus-server.monitoring
```

Open `http://localhost:3000`, create a dashboard under **Dashboards**, add a
visualization to it with the Prometheus data source, and enter a query:
`sum by (destination_workload) (rate(istio_requests_total{reporter="destination", destination_workload_namespace="mesh"}[1m]))`
draws one line per workload. Every panel runs a query like this through
Grafana's data source API; the same query from the command line:

```bash
curl -s localhost:3000/api/ds/query -H 'Content-Type: application/json' -d '{"from": "now-5m", "to": "now", "queries": [{"refId": "A", "datasource": {"uid": "prometheus"}, "instant": true, "expr": "sum by (destination_workload) (rate(istio_requests_total{reporter=\"destination\", destination_workload_namespace=\"mesh\"}[1m]))"}]}' \
  | jq -r '.results.A.frames[] | "\(.schema.fields[1].labels.destination_workload)  \(.data.values[1][0])"'
```

```text
reviews  1.44
catalog  1.1800000000000002
```

Cilium and Istio publish ready-made dashboards for their metrics (see
Further reading); Grafana imports a dashboard's JSON under **Dashboards**.

### Step 8: Clean up

```bash
kill %1 %2
helm -n monitoring uninstall grafana prometheus
kubectl delete namespace monitoring shop mesh
istioctl uninstall --purge -y
kubectl delete namespace istio-system
helm upgrade cilium cilium --repo https://helm.cilium.io --version 1.20.5 -n kube-system --reuse-values --set-json 'hubble.metrics.enabled=[]'
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
kubectl get gatewayclass -o name | grep -i istio | xargs -r kubectl delete
```

An empty list switches the metrics off and removes the Service
`hubble-metrics`; `--set hubble.metrics.enabled=null` would not (see Common
mistakes). The last line removes the GatewayClasses istiod created.

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=69
```

The lab runs on the `cilium-kpr` profile. It switches Hubble's metrics off
(a Helm upgrade that restarts the Cilium agents, if they were on), installs
Istio (minimal profile) if it is missing, and installs Prometheus in
`ch69-mon`, scraping every 10 seconds. `make teardown CH=69` removes
Prometheus, switches the metrics off again, and removes Istio if the lab
installed it.

- `ch69-shop`: `api` and `pay` (agnhost; Services on port 80 to container port 8080), and the clients `web`, `cart`, `search`, and `ads`, which call both all the time; some of the requests ask for a 5xx answer. The CiliumNetworkPolicies `api` and `pay` send their traffic through Cilium's HTTP proxy, and `api` turns one client away.
- `ch69-mesh` (sidecars): `catalog`, `reviews`, and `ratings` (agnhost, Services on port 80), and `loadgen`, which calls them all the time.
- `ch69-mon`: Prometheus (Helm release `prometheus`). Query it with `kubectl -n ch69-mon port-forward service/prometheus-server 9090:80` and `curl -s localhost:9090/api/v1/query --data-urlencode 'query=...'`, or open `http://localhost:9090` in a browser.
- Answers go in `/tmp/kbook/ch69`. A PromQL answer is a file with one query in it; the check runs it next to its own query, at the same moment, and compares the series and values.

Solutions: `chapters/69-network-metrics/lab/solutions.md`.

### Task 1: Hubble's metrics

- Cilium's Helm release has the Hubble metrics `drop` and `httpV2`, each with `labelsContext` holding at least `source_namespace`, `source_app`, `destination_namespace`, and `destination_workload`; keep every other setting.
- Prometheus has `hubble_http_requests_total` series for `web`'s requests to both `api` and `pay`, and `hubble_drop_total` series for the drops at `api`, labelled with the client's app.

### Task 2: Who is turned away

- `/tmp/kbook/ch69/dropped` contains the name of the client whose requests to `api` are dropped.

### Task 3: The error ratio

- `/tmp/kbook/ch69/errors.promql` holds a query over Hubble's HTTP metrics that returns, for each destination workload in `ch69-shop`, the share of its responses with a 5xx status over the last 2 minutes (a number from 0 to 1).
- The result has one series per workload, with `destination_workload` as its only label.

### Task 4: The slow workload

- `/tmp/kbook/ch69/p99.promql` holds a query over Istio's metrics that returns, for each destination workload in `ch69-mesh`, the 99th percentile of the request duration in milliseconds over the last 2 minutes, as the destination's sidecar reports it.
- The result has one series per workload, with `destination_workload` as its only label.
- `/tmp/kbook/ch69/slow` contains the name of the workload whose p99 is above 500 ms.

### Task 5: The missing sidecar metrics

Prometheus has `ratings`' requests only as its callers report them.

- `istio_requests_total` with `reporter="destination"` and `destination_workload="ratings"` is rising in Prometheus.
- Every `ratings` Pod runs its sidecar and is annotated `prometheus.io/scrape: "true"`.

## Exam tips

> **Exam tip:** When a query returns nothing, take labels away until it
> returns something: first the bare metric name, then one matcher at a
> time. `count by (__name__) ({__name__=~"hubble_.*"})` lists which Hubble
> metrics exist at all.

> **Exam tip:** Use a `rate()` window of at least four scrape intervals: with
> the usual 30-second or 1-minute scrapes, `[2m]` or `[5m]`. A window with
> fewer than two samples returns nothing.

> **Exam tip:** Hubble's HTTP and DNS metrics count only what Cilium's proxy
> sees. If `hubble_http_requests_total` has nothing for a workload, look for
> a CiliumNetworkPolicy with HTTP rules on it before you look at Prometheus.

## Common mistakes

- **`rate(sum(...))` instead of `sum(rate(...))`.** A sum of counters falls when one Pod restarts; rate each series first.
- **Leaving `le` out of the `sum by` before `histogram_quantile()`.** Without the buckets there is nothing to estimate from, and the result is empty.
- **Selecting a bucket with `le="250"`.** Prometheus 3 stores it as `le="250.0"`, and a selector that matches nothing is not an error, only an empty result. List the values with `count by (le) (..._bucket)`.
- **Counting Istio's requests twice.** Every request between two sidecars is reported by both; filter on `reporter`.
- **Labelling Hubble's sources by `source_workload`.** It stays empty for clients on another node than the one that records the flow; use `source_app` or `source_pod`.
- **Switching Hubble's metrics off with `--set hubble.metrics.enabled=null`.** With `--reuse-values` the old list stays; set an empty list (`--set-json 'hubble.metrics.enabled=[]'`) and restart the agents.
- **Changing the Helm values and not restarting the agents.** The agents read their configuration when they start.
- **`prometheus.io/scrape: "false"` on a Pod in the mesh.** The injector keeps it, so only the callers report that workload's traffic.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` Which of these shows saturation of a network path, rather than its traffic, errors, or latency?

- **A.** The number of requests per second the path carries
- **B.** The share of responses with a 5xx status
- **C.** TCP retransmissions rising on the clients that use the path
- **D.** The median (p50) request duration

**2.** `CKNE` After Hubble's metrics are switched on, a Prometheus installed from the community Helm chart starts collecting them without any change to its configuration. Why?

- **A.** The Cilium agents push their metrics to every Prometheus they find in the cluster
- **B.** The chart's scrape configuration scrapes the endpoints of every Service annotated `prometheus.io/scrape: "true"`, and the Service `hubble-metrics` carries that annotation with port 9965
- **C.** Prometheus reads the flows from Hubble Relay and counts them itself
- **D.** The kubelet forwards each Pod's metrics to Prometheus

**3.** `CKNE` Prometheus shows `hubble_drop_total{reason="POLICY_DENIED", source_app="stranger"} 112`. What does the 112 mean?

- **A.** 112 packets from stranger were dropped by policy since that Cilium agent started; `rate()` turns it into drops per second
- **B.** 112 packets were dropped in the last scrape interval
- **C.** 112 drops per second right now
- **D.** stranger has been dropped for 112 seconds

**4.** `CKNE` `api` runs three Pods. Which query gives its total request rate over the last 2 minutes from Hubble's HTTP metrics?

- **A.** `rate(sum(hubble_http_requests_total{destination_workload="api"})[2m])`
- **B.** `sum(hubble_http_requests_total{destination_workload="api"})`
- **C.** `rate(hubble_http_requests_total{destination_workload="api"})`
- **D.** `sum(rate(hubble_http_requests_total{destination_workload="api"}[2m]))`

**5.** `CKNE` `histogram_quantile(0.99, sum by (destination_workload) (rate(istio_request_duration_milliseconds_bucket[2m])))` returns nothing, although the bucket series exist. What is wrong?

- **A.** `histogram_quantile()` only works on `_sum` and `_count`
- **B.** The `sum by` drops the `le` label, so there are no buckets left to estimate the percentile from
- **C.** 0.99 must be written as 99
- **D.** Istio's histograms are in seconds, not milliseconds

**6.** `CKNE` Hubble's metrics include `httpV2`, and `hubble observe` shows TCP flows to the workload `orders`, but `hubble_http_requests_total` has no series for `orders`. What is the most likely reason?

- **A.** Prometheus scrapes too rarely to see HTTP
- **B.** `orders` speaks HTTP/2, which Hubble cannot count
- **C.** No CiliumNetworkPolicy with HTTP rules selects `orders`, so its requests never go through Cilium's HTTP proxy, and only the proxy sees them as HTTP
- **D.** The `httpV2` metric only counts requests that leave the cluster

**7.** `CKNE` Hubble's drop metric has `labelsContext=source_workload,destination_workload`. Drops at `api` show `source_workload` for some clients and an empty value for others. What explains it, and what label is filled for all of them?

- **A.** The drop is recorded on api's node, which knows the owners of its own Pods but not of Pods on other nodes; `source_app`, from the client's security identity, is known everywhere
- **B.** The clients without a workload are bare Pods; `source_pod` is empty for them too
- **C.** The empty ones were not dropped; use `source_ip` instead
- **D.** Prometheus removes labels it finds too long; raise its label limit

**8.** `CKNE` Both the client and the server run Istio sidecars. `sum(rate(istio_requests_total{destination_workload="catalog"}[1m]))` gives twice the request rate that `catalog`'s own log shows. Why?

- **A.** Each request is retried once by the sidecar
- **B.** The sidecar counts the request and the response separately
- **C.** Prometheus scrapes each sidecar twice
- **D.** Both sidecars report every request, once with `reporter="source"` and once with `reporter="destination"`

**9.** `CKNE` For the same workload, the p99 duration with `reporter="source"` is higher than with `reporter="destination"`. Why?

- **A.** The source reporter uses seconds and the destination milliseconds
- **B.** The client's sidecar measures from sending the request to getting the response, which adds the network and the server's sidecar to the time spent in the server
- **C.** The destination reporter only counts successful requests
- **D.** The two sidecars use different buckets, so one of them is wrong

**10.** `CKNE` You run `helm upgrade cilium ... --reuse-values --set hubble.metrics.enabled=null` to switch Hubble's metrics off, and restart the agents. What happens?

- **A.** The metrics are off and the Service `hubble-metrics` is removed
- **B.** Helm refuses `null` for a list
- **C.** The release keeps the old list, so the metrics stay on; `--set-json 'hubble.metrics.enabled=[]'` switches them off
- **D.** Only the HTTP metrics stay on

**11.** `CKNE` A client Pod's requests sometimes take two seconds, and you suspect lost packets. Where are the retransmissions of its TCP connections counted?

- **A.** In the TCP counters of the Pod's own network namespace: `kubectl exec` into it and run `nstat -az TcpRetransSegs`
- **B.** In `hubble_tcp_flags_total`, as the flag `RETRANSMIT`
- **C.** In the node exporter's `node_netstat_Tcp_RetransSegs` for the Pod's node
- **D.** In `istio_requests_total` with `response_code="0"`

**12. (Task)** `CKNE` Prometheus (Service `prometheus-server` in namespace `monitoring`) scrapes the Istio sidecars in namespace `store`. Write a query that returns, for each destination workload in `store`, the share of requests answered with a 5xx code over the last 5 minutes, counted once per request, as one series per workload labelled `destination_workload`.

**13. (Task)** `CKNE` Cilium (Helm release `cilium` in `kube-system`, chart version 1.20.5) has no Hubble metrics yet. Turn on the `drop` and `httpV2` metrics, labelled with the source's namespace and app and the destination's namespace and workload, without changing any other setting, and show the drops per second by reason and source app.

**14. (Task)** `CKNE` In namespace `pay` (Istio sidecars), Prometheus has `istio_requests_total` for the workload `ledger` only with `reporter="source"`. Find out why and fix it.

<details>
<summary>Answers</summary>

**1. C.** Saturation is how close a path is to full. Retransmissions rise when packets are lost in queues that overflow, before requests start failing. Requests per second are traffic, the 5xx share is errors, and the median duration is latency (and hides the slow tail that p99 shows).

**2. B.** Prometheus pulls: it scrapes targets it discovers through the Kubernetes API. The `prometheus.io/*` annotations are a convention the chart's scrape configuration follows, not a Kubernetes feature, and the Cilium chart annotates `hubble-metrics` (Step 2). A Prometheus Operator setup ignores the annotations and needs a ServiceMonitor instead.

**3. A.** A counter only goes up, from zero at the program's start, so its value alone says little. `rate(hubble_drop_total[1m])` gives the average increase per second over the last minute, and handles the reset when the agent restarts.

**4. D.** Rate each series first, then add them up. A sum of counters is not a counter: when one agent restarts, its part falls to zero and `rate()` of the sum misreads the drop. The bare sum is a total since the agents started, and `rate()` needs a range like `[2m]`.

**5. B.** Each bucket series is told apart by `le`, its upper bound. The aggregation must keep it: `sum by (le, destination_workload) (...)`. The percentile is then interpolated inside the bucket where it falls (Step 3).

**6. C.** The datapath sees packets; requests, methods, and status codes are seen only by the proxy, which handles traffic that an L7 rule sends to it. DNS metrics work the same way, with DNS rules. A rule like `http: [{}]` allows every request and still sends them through the proxy.

**7. A.** In this book's cluster, the server's agent filled `source_workload` only for clients on its own node (Step 3 uses `source_app` for this reason). The `app` label is part of the Pod's identity, which every agent knows, and `source_pod` is filled too.

**8. D.** Every request between two sidecars is counted by both. Filter on one reporter in every query; `destination` counts what the server received (Step 6).

**9. B.** The destination's sidecar measures the time the request spent in the server; the source's measures the whole trip from the client's side. The difference is what the path between them adds, which is what a network check wants to see.

**10. C.** In this book's cluster, the rendered configuration still had the metrics after the `null` upgrade. An empty list renders no `hubble-metrics` setting and no Service; then restart the agents so they read it.

**11. A.** Each network namespace has its own TCP stack and counters, and the Pod's connections are in the Pod's. The node exporter reads the node's namespace, so it counts the node's own connections. Hubble counts the flags SYN, SYN-ACK, FIN, and RST, not retransmissions (Step 5).

**12.**

```bash
kubectl -n monitoring port-forward service/prometheus-server 9090:80 >/dev/null &
curl -s localhost:9090/api/v1/query --data-urlencode 'query=
  sum by (destination_workload) (rate(istio_requests_total{reporter="destination", destination_workload_namespace="store", response_code=~"5.."}[5m]))
  /
  sum by (destination_workload) (rate(istio_requests_total{reporter="destination", destination_workload_namespace="store"}[5m]))' | jq '.data.result'
```

`reporter="destination"` counts each request once. A workload with no 5xx at all has no series on the left side and is left out of the result; add `or (0 * sum by (destination_workload) (...))` if it should show 0.

**13.**

```bash
cat > hubble-metrics.yaml <<'EOF'
hubble:
  metrics:
    enabled:
      - "drop:labelsContext=source_namespace,source_app,destination_namespace,destination_workload"
      - "httpV2:labelsContext=source_namespace,source_app,destination_namespace,destination_workload"
EOF
helm upgrade cilium cilium --repo https://helm.cilium.io --version 1.20.5 -n kube-system --reuse-values -f hubble-metrics.yaml
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
curl -s localhost:9090/api/v1/query --data-urlencode 'query=sum by (reason, source_app) (rate(hubble_drop_total[1m]))' | jq '.data.result'
```

A values file keeps the commas in `labelsContext` away from `--set`, which splits lists at commas. `--reuse-values` keeps the rest of the release; the agents read the new setting only when they restart.

**14.**

```bash
kubectl -n pay get pods -l app=ledger -o jsonpath='{.items[0].metadata.annotations}'; echo
kubectl -n pay get deployment ledger -o jsonpath='{.spec.template.metadata.annotations}'; echo
kubectl -n pay patch deployment ledger --type=json \
  -p '[{"op": "remove", "path": "/spec/template/metadata/annotations/prometheus.io~1scrape"}]'
kubectl -n pay rollout status deployment/ledger
```

The Pod template sets `prometheus.io/scrape: "false"`, and the injector keeps an annotation that is already there, so Prometheus never scrapes `ledger`'s sidecar; only its callers report its requests. Without the annotation, the injector adds `scrape: "true"`, port 15020, and path `/stats/prometheus`. Then `sum by (reporter) (rate(istio_requests_total{destination_workload="ledger"}[1m]))` shows both reporters.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Prometheus: [Querying basics](https://prometheus.io/docs/prometheus/latest/querying/basics/), [Histograms and summaries](https://prometheus.io/docs/practices/histograms/), [Metric types](https://prometheus.io/docs/concepts/metric_types/)
- Cilium: [Hubble metrics](https://docs.cilium.io/en/stable/observability/metrics/#hubble-metrics), [Monitoring with Prometheus and Grafana](https://docs.cilium.io/en/stable/observability/grafana/)
- Istio: [Standard metrics](https://istio.io/latest/docs/reference/config/metrics/), [Prometheus integration](https://istio.io/latest/docs/ops/integrations/prometheus/), [Grafana dashboards](https://istio.io/latest/docs/ops/integrations/grafana/)
- Google SRE book: [Monitoring distributed systems](https://sre.google/sre-book/monitoring-distributed-systems/) (the four golden signals)
- Grafana: [Dashboards](https://grafana.com/docs/grafana/latest/dashboards/)
