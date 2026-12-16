# Chapter 70: End-to-end tracing

> **Exams:** CKNE · D5 Observability (Troubleshooting End-to-End Network Performance with Tracing)
> **Difficulty:** Advanced
> **Time:** ~50 min reading, ~50 min lab
> **Lab tier:** 1 (kind, profile `cilium-kpr`; the lab installs Jaeger, the OpenTelemetry Collector, and Istio itself)
> **Prerequisites:** Chapter 44 (HTTP headers), Chapter 58 (Hubble), Chapter 61 (service mesh), Chapter 69 (metrics)

## Learning objectives

After this chapter you can:

- Explain traces, spans, and parents, and read a trace as a tree and as a timeline
- Send spans through the OpenTelemetry Collector to Jaeger, and find out why they do not arrive
- Turn on tracing in an Istio mesh with a tracing provider and the Telemetry API
- Find the service that breaks a trace, and name the headers every service has to pass on
- Tell a slow service from a slow network by comparing the client's and the server's span
- Find one customer's failing requests, and see retries in a trace
- Choose between head and tail sampling, and keep sampled traces whole
- Look up a trace ID in Hubble's flows

## Concepts

### What a metric cannot tell you

Chapter 69's metrics say that `web`'s p99 is 900 milliseconds. They do not
say where those milliseconds went: `web` calls `catalog` and `orders`, and
`orders` calls two more services, and each of them has its own p99 from its
own mix of requests. A **trace** answers that question for one request. It is
the record of everything that happened for that request, in every service it
touched.

A trace is made of **spans**. A span is one piece of work with a start and an
end: a server handling a request, or a client waiting for an answer. Each
has:

- a **trace ID** (32 hex digits), the same for every span of the trace;
- a **span ID** (16 hex digits) of its own, and the span ID of its **parent**, the work that caused it. The span without a parent is the **root span**;
- a name, a start time, and an end time;
- a kind: `server` for handling a request, `client` for making one (there are three more, for work inside a program and for message queues);
- attributes (key-value pairs, such as the URL and the status code), and a status that can say "error".

One call between two services makes two spans: the client's, from sending
the request to receiving the answer, and under it the server's, from
receiving the request to sending the answer. The difference between the two
is the time spent between them: the network, and the proxies on the way.

| What you see | What it means |
| --- | --- |
| Server span long, its children short | the service itself is slow |
| Server span long, one child just as long | it waits for that child: look there |
| Client span long, the server span under it short | the time goes between the two: network, proxy, connection setup |
| Client span long, no server span under it | the request never arrived, or the server is not traced |
| Several server spans under one client span | the proxy tried again (retries) |
| Children one after the other | calls made in sequence, which could perhaps run in parallel |

### Passing the context on

Each service makes its own spans and sends them off on its own. What ties
them together is a request header, passed from call to call: **context
propagation**. The W3C standard header is **`traceparent`**:

```text
traceparent: 00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01
             version  trace ID                   parent span ID   flags
```

Whoever receives it makes a span with that trace ID and that parent, and
sends its own span ID as the parent in the calls it makes. The last bit of
the flags is the **sampled flag**: `01` means that the caller recorded this
trace, `00` that it did not. A second header, `tracestate`, carries
vendor-specific data along. Older systems use Zipkin's B3 headers
(`x-b3-traceid` and so on) for the same thing.

A service mesh makes spans without touching the application: the sidecar of
the client makes the client span, the sidecar of the server the server span,
and both read and write `traceparent`. But the mesh cannot do everything. A
sidecar sees a request come in, and a moment later sees the application send
one out. When many requests are in flight, it cannot know which incoming
request caused which outgoing one. Only the application knows, so **the
application has to copy the headers from the request it received to the
requests it makes**. If it does not, the trace ends there, and each of its
calls starts a new trace.

> **Exam tip:** "Istio does tracing without code changes" is half true. The
> spans come for free; a trace across more than one hop needs every service
> in the middle to pass on `traceparent`, `tracestate`, and `x-request-id`.
> The last service in a chain makes no calls and has nothing to pass on.

### OpenTelemetry and Jaeger

**OpenTelemetry** (OTel) is the CNCF's standard for producing and moving
telemetry: libraries and agents that make spans in an application, names for
common attributes, and a protocol, **OTLP** (gRPC on port 4317, HTTP on port
4318). It does not store or show anything.

The **OpenTelemetry Collector** is a program in the middle: it receives
telemetry, processes it, and exports it. Its configuration names
**receivers**, **processors**, and **exporters**, and then a **pipeline** for
each signal that joins some of them. A receiver or exporter that is
configured but not listed in a pipeline does nothing. Programs send to the
Collector and never need to know where traces end up, so you can change or
add a backend in one place.

**Jaeger** stores traces and shows them: a search by service, attribute, and
duration, and each trace as a timeline. It accepts OTLP directly. The
deployment in this chapter keeps its traces in memory, so they are gone when
its Pod restarts; a real one writes to a database.

### Tracing in Istio

Two settings belong together:

1. A **tracing provider** in the mesh configuration (`meshConfig.extensionProviders`): a name, and the Service to send spans to. Defining one does not switch anything on.
2. A **Telemetry** resource that uses it: for the whole mesh when it is in `istio-system`, for a namespace, or with a `selector` for some workloads. It sets the provider, the percentage of requests to trace, and `customTags`: extra span attributes from a fixed value, an environment variable, or a request header.

A resource closer to the workload wins over one for the namespace, and that
one over the mesh's. Without a percentage, Istio traces 1% of the requests:
the usual reason for "I sent a request and there is no trace". In ambient
mode, ztunnel works on connections and sees no requests, so spans come from
waypoints only.

Sidecars collect spans and send them every few seconds. A trace you open
right after the request can lack some of its spans.

### Sampling

A busy service cannot keep every trace: ten thousand requests a second with
ten spans each are a hundred thousand records a second. **Sampling** keeps
some.

- **Head sampling** decides at the start, before anything is known about the request: "1%". It is cheap, and it misses most of the rare failures.
- **Tail sampling** decides at the end. The Collector holds all spans of a trace for some seconds, then keeps the trace if, for example, a span failed or the whole took too long. It needs every span to reach the same Collector, and the memory to hold them.

With head sampling, every hop must make the same decision, or the trace has
holes. In Istio, each sidecar decides for itself, from the request ID: the
header **`x-request-id`**, which the first sidecar creates and which also
carries the decision. Two sidecars that see the same request ID decide the
same. A service that passes on `traceparent` but not `x-request-id` makes
its sidecar draw again, and at 25% most traces are then fragments (Step 7).
In this book's cluster, a caller's sampled flag `00` was respected, but `01`
did not force a trace below 100%: at 10% and at 0%, such requests were not
traced more often.

### Traces and the network below

A trace shows requests; it does not show a dropped SYN or a policy. For
that, go from the trace to the network tools with what the span tells you:
the two workloads, the time, and the trace ID. Hubble reads `traceparent`
from the HTTP requests that go through Cilium's proxy (Chapter 65), and
`hubble observe --trace-id` shows the flows of one trace, in order, with
their verdicts. It cannot look into a mesh's mutual TLS, so this works for
workloads without a sidecar.

### Packet walk: one request, two spans

```mermaid
sequenceDiagram
    participant A as orders (app)
    participant P as orders' sidecar
    participant Q as payment's sidecar
    participant B as payment (app)
    participant C as Collector
    participant J as Jaeger
    A->>P: GET http://payment/ traceparent 00-T-S1-01
    P->>P: start client span S2 (trace T, parent S1)
    P->>Q: GET / traceparent 00-T-S2-01 (mutual TLS, VXLAN)
    Q->>Q: start server span S3 (trace T, parent S2)
    Q->>B: GET / traceparent 00-T-S3-01
    B->>Q: 200 after 12 ms
    Q->>Q: end S3 (12 ms)
    Q->>P: 200
    P->>P: end S2 (16 ms)
    P->>A: 200
    P->>C: OTLP/gRPC :4317, span S2 (within seconds)
    Q->>C: OTLP/gRPC :4317, span S3 (within seconds)
    C->>J: OTLP/gRPC :4317, a batch of spans
```

*Text description:* The orders application calls payment and copies the
`traceparent` header it received: trace T, parent S1, sampled. Its sidecar
starts client span S2 with parent S1, replaces the parent in the header with
S2, and sends the request to payment's sidecar over mutual TLS. That sidecar
starts server span S3 with parent S2 and hands the request, now with parent
S3, to the payment application. The application answers after 12
milliseconds, which ends S3; the answer reaches orders' sidecar after 16
milliseconds, which ends S2. The 4 milliseconds between them were spent on
the network and in the two proxies. Within seconds, each sidecar sends its
own span to the Collector, which forwards both in a batch to Jaeger. Jaeger
joins them by trace ID and parent.

> **Why this matters for Kubernetes:** Splitting an application into
> services turns function calls into network calls, and a stack trace into
> log lines on five nodes. A trace puts the call stack back together, across
> Pods that may be gone by the time you look.

## Guided walkthrough

The walkthrough runs on the `cilium-kpr` profile (`make cluster
PROFILE=cilium-kpr`) with `istioctl` at the version in `versions.env`, and
`jq`. Run it from the repository's root, and clean up at the end.

### Step 1: A trace by hand

Start Jaeger and an OpenTelemetry Collector that forwards to it, and forward
Jaeger's UI and API (16686) and the Collector's OTLP port for HTTP (4318):

```bash
kubectl create namespace tracing
kubectl -n tracing apply -f chapters/70-tracing/manifests/jaeger.yaml -f chapters/70-tracing/manifests/collector.yaml
kubectl -n tracing rollout status deployment --timeout=300s
kubectl -n tracing port-forward service/jaeger 16686:16686 >/dev/null 2>&1 &
kubectl -n tracing port-forward service/otel-collector 4318:4318 >/dev/null 2>&1 &
```

```text
namespace/tracing created
deployment.apps/jaeger created
service/jaeger created
configmap/otel-collector created
deployment.apps/otel-collector created
service/otel-collector created
...
deployment "jaeger" successfully rolled out
deployment "otel-collector" successfully rolled out
```

The Collector's configuration is one pipeline, from an OTLP receiver to an
OTLP exporter:

```yaml
receivers:
  otlp:
    protocols:
      grpc: {endpoint: 0.0.0.0:4317}
      http: {endpoint: 0.0.0.0:4318}
exporters:
  otlp_grpc/jaeger:
    endpoint: jaeger:4317
    tls: {insecure: true}
    sending_queue:
      batch: {flush_timeout: 1s}
service:
  pipelines:
    traces:
      receivers: [otlp]
      exporters: [otlp_grpc/jaeger]
```

A span is only a record. Make two yourself: a purchase that took 300
milliseconds, and inside it a call that took 200. They share a trace ID, and
the second names the first as its parent. (`kind` 2 is `server`, 3 is
`client`.)

```bash
now=$(date +%s)
curl -s localhost:4318/v1/traces -H 'Content-Type: application/json' -d '{"resourceSpans": [{
  "resource": {"attributes": [{"key": "service.name", "value": {"stringValue": "by-hand"}}]},
  "scopeSpans": [{"spans": [
    {"traceId": "0af7651916cd43dd8448eb211c80319c", "spanId": "b7ad6b7169203331", "name": "buy", "kind": 2,
     "startTimeUnixNano": "'$now'000000000", "endTimeUnixNano": "'$now'300000000"},
    {"traceId": "0af7651916cd43dd8448eb211c80319c", "spanId": "00f067aa0ba902b7", "parentSpanId": "b7ad6b7169203331", "name": "charge card", "kind": 3,
     "startTimeUnixNano": "'$now'050000000", "endTimeUnixNano": "'$now'250000000"}]}]}]}'; echo
```

```text
{"partialSuccess":{}}
```

The Collector took both (an empty `partialSuccess` means that nothing was
rejected). Ask Jaeger's API for the trace. If it is not there yet, wait: here
the Collector had started before Jaeger, its first export failed, and it
tried again about 15 seconds later.

```bash
curl -s localhost:16686/api/v3/traces/0af7651916cd43dd8448eb211c80319c | jq -c '.result.resourceSpans[].scopeSpans[].spans[] | {traceId, spanId, parentSpanId, name, kind}'
```

```text
{"traceId":"0af7651916cd43dd8448eb211c80319c","spanId":"b7ad6b7169203331","parentSpanId":null,"name":"buy","kind":2}
{"traceId":"0af7651916cd43dd8448eb211c80319c","spanId":"00f067aa0ba902b7","parentSpanId":"b7ad6b7169203331","name":"charge card","kind":3}
```

In the UI (`http://localhost:16686`), the same trace is a timeline. For the
terminal, `spans.sh` in the chapter's manifests reads this API and prints a
trace as a tree: when each span started and how long it took (milliseconds),
the service, the kind, and the HTTP status if it has one. With `-l
<service>`, it lists a service's recent traces.

```bash
spans() { bash chapters/70-tracing/manifests/spans.sh "$@"; }
spans 0af7651916cd43dd8448eb211c80319c
```

```text
     0    300  by-hand server  -
    50    200    by-hand client  -
```

### Step 2: Trace a mesh

Install Istio with a tracing provider. The file adds this to the minimal
profile:

```yaml
meshConfig:
  enableTracing: true
  extensionProviders:
    - name: otel
      opentelemetry:
        service: otel-collector.tracing.svc.cluster.local
        port: 4317
```

The shop has five services that all run the same small program: `web` calls
`catalog`, then `orders`, and `orders` calls `stock`, then `payment`. Each
answers with the trace headers it received. A Telemetry resource traces
every request in the namespace with the provider `otel`:

```yaml
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata: {name: tracing}
spec:
  tracing:
    - providers: [{name: otel}]
      randomSamplingPercentage: 100
```

```bash
istioctl install -y -f chapters/70-tracing/manifests/istio.yaml
kubectl create namespace shop
kubectl label namespace shop istio-injection=enabled
kubectl -n shop create configmap app --from-file=chapters/70-tracing/manifests/app.py
kubectl -n shop apply -f chapters/70-tracing/manifests/telemetry.yaml -f chapters/70-tracing/manifests/shop.yaml
kubectl -n shop rollout status deployment --timeout=300s
```

Send a request, and look at what each service received:

```bash
kubectl -n shop exec deploy/client -c shell -- curl -s http://web/
```

```text
web traceparent=00-b5e697471635403c22ea20e3ffee02f8-296d83d34fce1d76-01 x-request-id=31d1ebe7-b092-9129-a02a-8e789d53766b
catalog traceparent=00-b5e697471635403c22ea20e3ffee02f8-350fb659c2bafc97-01 x-request-id=fa2bda8a-64a9-9845-bfaf-48f3d562647e
orders traceparent=00-b5e697471635403c22ea20e3ffee02f8-13503c71e0903daa-01 x-request-id=83ac58cb-04b4-9c57-ad6e-ef6b17bec637
stock traceparent=00-f5d2748c0629e2050bb7a2331013dfa4-65f4d01dc4b58afc-01 x-request-id=f1a5adac-4ef5-994d-a2bc-c6774669189a
payment traceparent=00-9d0543d4e5ed0ff6f77894c2c3467c3c-63440630814b4bab-01 x-request-id=0c3de4ed-36ec-955d-838f-faf04c7448fa
```

The client sent no trace header; its sidecar made one up. `web`, `catalog`,
and `orders` share the trace ID, each with a different parent. `stock` and
`payment` each have another trace ID. Ten seconds later, the spans have
arrived. `-l` prints the trace ID, the number of spans, the duration in
milliseconds, and the service of the root span:

```bash
SINCE='20 seconds' spans -l web.shop
spans b5e697471635403c22ea20e3ffee02f8
```

```text
b5e697471635403c22ea20e3ffee02f8  6  112  client.shop
     0    112  client.shop client  200
     4    100    web.shop server  200
    21     15      web.shop client  200
    23     12        catalog.shop server  200
    39     65      web.shop client  200
    39     63        orders.shop server  200
```

Each call has its pair of spans, and the trace ends at `orders`. The rest of
the request is in two other traces, which start at `orders`' sidecar:

```bash
SINCE='20 seconds' spans -l payment.shop
SINCE='20 seconds' spans -l stock.shop
```

```text
9d0543d4e5ed0ff6f77894c2c3467c3c  2  19  orders.shop
f5d2748c0629e2050bb7a2331013dfa4  2  17  orders.shop
```

Someone who looks at the first trace sees `orders` take 63 milliseconds and
cannot tell why. One full span, `catalog`'s, shows what a sidecar records
(some attributes left out):

```text
{
  "traceId": "b5e697471635403c22ea20e3ffee02f8",
  "spanId": "350fb659c2bafc97",
  "parentSpanId": "0e574ad5d61e8313",
  "name": "catalog.shop.svc.cluster.local:80/*",
  "kind": 2,
  "startTimeUnixNano": "1797416756124738000",
  "endTimeUnixNano": "1797416756136607000",
  "attributes": [
    "component=proxy",
    "guid:x-request-id=fa2bda8a-64a9-9845-bfaf-48f3d562647e",
    "http.method=GET",
    "http.status_code=200",
    "http.url=http://catalog/",
    "istio.canonical_service=catalog",
    "istio.namespace=shop",
    "peer.address=10.244.1.94",
    "response_flags=-",
    ...
```

`response_flags` are Envoy's reasons for a failure (Chapter 61), and the
request ID finds the same request in the access logs.

### Step 3: One request, one trace

`orders` does not copy the trace headers. The program copies the headers
listed in its variable `FORWARD`, and for `orders` the list is empty:

```bash
kubectl -n shop set env deployment/orders FORWARD=traceparent,tracestate
kubectl -n shop rollout status deployment/orders
kubectl -n shop exec deploy/client -c shell -- curl -s http://web/ | cut -c1-70
```

```text
...
web traceparent=00-9ec0b8997f3050e1b31514dc97540c1b-16075b79494829ac-0
catalog traceparent=00-9ec0b8997f3050e1b31514dc97540c1b-01151a4d039def
orders traceparent=00-9ec0b8997f3050e1b31514dc97540c1b-c553da23de452d3
stock traceparent=00-9ec0b8997f3050e1b31514dc97540c1b-48629e656926267d
payment traceparent=00-9ec0b8997f3050e1b31514dc97540c1b-8066ddd8d0e402
```

```bash
spans 9ec0b8997f3050e1b31514dc97540c1b
```

```text
     0    107  client.shop client  200
     1    106    web.shop server  200
    10     14      web.shop client  200
    11     12        catalog.shop server  200
    29     68      web.shop client  200
    33     57        orders.shop server  200
    44     20          orders.shop client  200
    52     12            stock.shop server  200
    74     14          orders.shop client  200
    74     13            payment.shop server  200
```

Five calls, ten spans, one trace. It shows the order too: `orders` calls
`payment` only after `stock` has answered.

From here on, wait ten seconds between a request and its trace, so that all
sidecars have sent their spans.

### Step 4: Slow service or slow network?

Make two services slow in two ways. `payment` gets more work, 400
milliseconds of it. `stock` stays as fast as it was, but its network delays
every packet it sends by 200 milliseconds. The debug container shares the
Pod's network namespace and has the right to change it:

```bash
kubectl -n shop set env deployment/payment WORK_MS=400
kubectl -n shop rollout status deployment/payment
kubectl -n shop debug "$(kubectl -n shop get pod -l app=stock -o name)" --image=nicolaka/netshoot:v0.14 --profile=netadmin -- tc qdisc add dev eth0 root netem delay 200ms
kubectl -n shop exec deploy/client -c shell -- curl -s -o /dev/null -w '%{time_total}\n' http://web/
```

```text
...
0.680830
```

The request takes 680 milliseconds instead of 110. (Send it more than once:
the first one can take longer still, because new connections are set up over
the slow network too.) Its trace:

```bash
spans "$(spans -l web.shop | head -1 | cut -d' ' -f1)"
```

```text
     0    677  client.shop client  200
     1    675    web.shop server  200
    11     15      web.shop client  200
    12     13        catalog.shop server  200
    30    638      web.shop client  200
    32    634        orders.shop server  200
    41    214          orders.shop client  200
    42     12            stock.shop server  200
   259    405          orders.shop client  200
   260    403            payment.shop server  200
```

Read it from the top, and follow the time. `web` is slow because `orders`
is; `orders` is slow because of two calls, one after the other.

- `payment`: 405 milliseconds for the client, 403 for the server. The time is spent in the service.
- `stock`: 214 for the client, 12 for the server. The service is fine; 202 milliseconds went by between the two sidecars. Now it is worth looking at the network: the nodes of the two Pods, retransmissions (Chapter 69), a capture on both sides.

`stock`'s own metrics would not have shown it: its server-side duration is
still 12 milliseconds. Undo both:

```bash
kubectl -n shop rollout restart deployment/stock
kubectl -n shop set env deployment/payment WORK_MS=10
```

### Step 5: One customer's errors

`globex` reports errors; the error ratio hardly moves, because it is one
customer of many. If the customer is on the spans, you can search for it.
`customTags` takes the value from a request header:

```yaml
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata: {name: tracing}
spec:
  tracing:
    - providers: [{name: otel}]
      randomSamplingPercentage: 100
      customTags:
        customer:
          header: {name: x-customer, defaultValue: none}
```

The header has to be passed on as well, if it should be on the later spans.
The last command makes `payment` fail for this customer:

```bash
kubectl -n shop apply -f chapters/70-tracing/manifests/telemetry-customer.yaml
kubectl -n shop set env deployment/web deployment/orders FORWARD=traceparent,tracestate,x-customer
kubectl -n shop set env deployment/payment FAIL_FOR=globex
kubectl -n shop rollout status deployment
```

Wait a minute: connections that are already open keep the old tracing
configuration until the sidecars have drained them. Then:

```bash
for c in acme initech globex; do kubectl -n shop exec deploy/client -c shell -- curl -s -o /dev/null -w "$c %{http_code}\n" -H "x-customer: $c" http://web/; done
```

```text
acme 200
initech 200
globex 500
```

```bash
SINCE='1 minute' spans -l web.shop customer=globex
spans 7bf7bd37a1436079f7b0cbb01af2ad67
```

```text
7bf7bd37a1436079f7b0cbb01af2ad67  10  124  client.shop
     0    124  client.shop client  500
    12    105    web.shop server  500
    24     14      web.shop client  200
    25     12        catalog.shop server  200
    41     66      web.shop client  500
    42     59        orders.shop server  500
    51     14          orders.shop client  200
    51     12            stock.shop server  200
    73     20          orders.shop client  500
    74     12            payment.shop server  500
```

Three services answered with a 500. The error started at the bottom of the
chain, in `payment`: nothing under it failed. `orders` and `web` passed it
on. In the UI, the same search is the service `web.shop` with the tags
`customer=globex`.

### Step 6: Retries in a trace

A VirtualService lets the sidecars try `payment` up to two more times:

```bash
kubectl -n shop apply -f chapters/70-tracing/manifests/payment-retries.yaml
kubectl -n shop exec deploy/client -c shell -- curl -s -o /dev/null -w "%{http_code}\n" -H "x-customer: globex" http://web/
spans "$(SINCE='1 minute' spans -l web.shop customer=globex | head -1 | cut -d' ' -f1)"
```

```text
virtualservice.networking.istio.io/payment created
500
     0    235  client.shop client  500
     1    233    web.shop server  500
    13     17      web.shop client  200
    14     14        catalog.shop server  200
    44    182      web.shop client  500
    45    173        orders.shop server  500
    65     15          orders.shop client  200
    66     13            stock.shop server  200
    86    124          orders.shop client  500
   101     14            payment.shop server  500
   123     14            payment.shop server  500
   197     12            payment.shop server  500
```

One client span, three server spans: the application `orders` made one call,
and its sidecar sent it three times, with a growing pause between the
tries. The call took 124 milliseconds instead of 20, and `payment` got three
times the load: retries can push a busy service over the edge, and a trace
shows them plainly. Remove them again:

```bash
kubectl -n shop delete virtualservice payment
```

### Step 7: Sampling, and traces with holes

Trace a quarter of the requests, wait a minute, and send a hundred:

```bash
kubectl -n shop patch telemetry tracing --type=json -p '[{"op": "replace", "path": "/spec/tracing/0/randomSamplingPercentage", "value": 25}]'
kubectl -n shop exec deploy/client -c shell -- sh -c 'for i in $(seq 100); do curl -s -o /dev/null http://web/; done'
SINCE='40 seconds' spans -l web.shop | awk '{print $2 " spans"}' | sort -n | uniq -c
```

```text
     12 2 spans
      8 4 spans
      3 6 spans
      1 8 spans
```

Twenty-four traces, about a quarter, and not one is complete: each should
have ten spans. The services pass on `traceparent`, but every sidecar
decides for itself whether to trace, from the request ID, and Step 2 showed
five different ones for one request. Pass on `x-request-id` as well, and try
again:

```bash
kubectl -n shop set env deployment/web deployment/orders FORWARD=x-request-id,traceparent,tracestate,x-customer
kubectl -n shop rollout status deployment
kubectl -n shop exec deploy/client -c shell -- sh -c 'for i in $(seq 100); do curl -s -o /dev/null http://web/; done'
SINCE='40 seconds' spans -l web.shop | awk '{print $2 " spans"}' | sort -n | uniq -c
```

```text
...
     22 10 spans
```

Twenty-two traces, all complete.

A quarter of the traces is also a quarter of the failures. Tail sampling
keeps the interesting ones instead. The sidecars send everything again, and
the Collector decides, with a processor in the pipeline:

```yaml
processors:
  tail_sampling:
    decision_wait: 10s
    policies:
      - {name: errors, type: status_code, status_code: {status_codes: [ERROR]}}
      - {name: slow, type: latency, latency: {threshold_ms: 500}}
```

```bash
kubectl -n shop patch telemetry tracing --type=json -p '[{"op": "replace", "path": "/spec/tracing/0/randomSamplingPercentage", "value": 100}]'
kubectl -n tracing apply -f chapters/70-tracing/manifests/collector-tail.yaml
kubectl -n tracing rollout restart deployment/otel-collector
kubectl -n tracing rollout status deployment/otel-collector
```

After a minute, fifty requests that work and one that fails:

```bash
kubectl -n shop exec deploy/client -c shell -- sh -c 'for i in $(seq 50); do curl -s -o /dev/null http://web/; done; curl -s -o /dev/null -H "x-customer: globex" http://web/'
SINCE='45 seconds' spans -l web.shop
```

```text
5bcae6947f7d89e6f5466227eebc2414  10  181  client.shop
```

Fifty-one requests, one trace, and it is the one that failed. (It shows up
after the ten seconds of `decision_wait`.)

### Step 8: From a trace to the network flows

Without a mesh, Cilium can see the header. The namespace `plain` gets the
same shop without sidecars, and a CiliumNetworkPolicy that allows everything
but has an HTTP rule, so that requests go through Cilium's proxy:

```bash
kubectl create namespace plain
kubectl -n plain create configmap app --from-file=chapters/70-tracing/manifests/app.py
kubectl -n plain apply -f chapters/70-tracing/manifests/shop.yaml -f chapters/70-tracing/manifests/visibility.yaml
kubectl -n plain set env deployment/orders FORWARD=traceparent
kubectl -n plain rollout status deployment
```

No sidecar makes a trace ID here, so the client sends one. Then ask Hubble
Relay for the flows with that ID:

```bash
kubectl -n plain exec deploy/client -- curl -s -o /dev/null -w '%{http_code}\n' -H 'traceparent: 00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01' http://web/
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server "$relay:80" --trace-id 4bf92f3577b34da6a3ce929d0e0e4736 --last 20 -o compact
```

```text
200
Dec 16 10:35:46.523: plain/client-588db5b467-nk48g:35210 (ID:30775) -> plain/web-78ff4dfb7f-vvb4v:8080 (ID:36353) http-request FORWARDED (HTTP/1.1 GET http://web/)
Dec 16 10:35:46.542: plain/web-78ff4dfb7f-vvb4v:58260 (ID:36353) -> plain/catalog-54844b4784-tvd7p:8080 (ID:20661) http-request FORWARDED (HTTP/1.1 GET http://catalog/)
Dec 16 10:35:46.556: plain/web-78ff4dfb7f-vvb4v:58260 (ID:36353) <- plain/catalog-54844b4784-tvd7p:8080 (ID:20661) http-response FORWARDED (HTTP/1.1 200 14ms (GET http://catalog/))
Dec 16 10:35:46.576: plain/web-78ff4dfb7f-vvb4v:36200 (ID:36353) -> plain/orders-58d88f8fc7-vsn2t:8080 (ID:2359) http-request FORWARDED (HTTP/1.1 GET http://orders/)
Dec 16 10:35:46.595: plain/orders-58d88f8fc7-vsn2t:33378 (ID:2359) -> plain/stock-5789f9c458-zsxzl:8080 (ID:20795) http-request FORWARDED (HTTP/1.1 GET http://stock/)
Dec 16 10:35:46.609: plain/orders-58d88f8fc7-vsn2t:33378 (ID:2359) <- plain/stock-5789f9c458-zsxzl:8080 (ID:20795) http-response FORWARDED (HTTP/1.1 200 13ms (GET http://stock/))
Dec 16 10:35:46.617: plain/orders-58d88f8fc7-vsn2t:53300 (ID:2359) -> plain/payment-5b97fc5cc4-7lkzw:8080 (ID:3155) http-request FORWARDED (HTTP/1.1 GET http://payment/)
Dec 16 10:35:46.630: plain/orders-58d88f8fc7-vsn2t:53300 (ID:2359) <- plain/payment-5b97fc5cc4-7lkzw:8080 (ID:3155) http-response FORWARDED (HTTP/1.1 200 12ms (GET http://payment/))
Dec 16 10:35:46.636: plain/web-78ff4dfb7f-vvb4v:36200 (ID:36353) <- plain/orders-58d88f8fc7-vsn2t:8080 (ID:2359) http-response FORWARDED (HTTP/1.1 200 60ms (GET http://orders/))
Dec 16 10:35:46.638: plain/client-588db5b467-nk48g:35210 (ID:30775) <- plain/web-78ff4dfb7f-vvb4v:8080 (ID:36353) http-response FORWARDED (HTTP/1.1 200 118ms (GET http://web/))
```

Ten flows for five calls, out of everything the cluster was doing, with
Pods, ports, security identities, and the time each answer took. No span
was recorded anywhere: this needs only the header, passed on by the
services.

### Step 9: Clean up

```bash
kill %1 %2
kubectl delete namespace shop plain tracing
istioctl uninstall --purge -y
kubectl delete namespace istio-system
kubectl get gatewayclass -o name | grep -i istio | xargs -r kubectl delete
```

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=70
```

The lab runs on the `cilium-kpr` profile. It installs Istio (minimal profile)
with a tracing provider named `lab-otel`: the Collector in `ch70-obs`, port
4317. If Istio is already there without that provider (from the walkthrough,
for example), setup stops and asks you to remove it first. `make teardown
CH=70` removes everything, Istio included.

- `ch70-obs`: `jaeger` (UI and API on port 16686, OTLP over gRPC on 4317 and over HTTP on 4318, no TLS), `otel-collector` (its configuration is in the ConfigMap `otel-collector`), and `tools`, a shell.
- `ch70-shop` (sidecars): `web` calls `catalog`, then `orders`; `orders` calls `stock`, then `payment`. `loadgen` sends `web` a request a second, for the customers `acme`, `globex`, and `initech` in turn (header `x-customer`), and `client` is a shell: `kubectl -n ch70-shop exec deploy/client -c shell -- curl -s http://web/`.
- Every service runs the same program. It answers with the trace headers it received, and copies the request headers listed in its environment variable `FORWARD` to the calls it makes.
- Look at traces in Jaeger's UI: `kubectl -n ch70-obs port-forward service/jaeger 16686:16686`, then `http://localhost:16686`; or with `bash chapters/70-tracing/manifests/spans.sh` (Step 2 of the walkthrough). Services are named `<workload>.ch70-shop`.
- Answers go in `/tmp/kbook/ch70`.

Solutions: `chapters/70-tracing/lab/solutions.md`.

### Task 1: The Collector's export

Spans reach the Collector, but Jaeger has none.

- A span sent to `otel-collector` in `ch70-obs` (OTLP over HTTP, port 4318) arrives in Jaeger.

### Task 2: Tracing for the shop

- Every request to `web` in `ch70-shop` is traced, through the provider `lab-otel`.
- The sidecars' spans carry the attribute `customer` with the value of the request header `x-customer`.

### Task 3: One request, one trace

Part of each request ends up in a trace of its own.

- A request to `web` makes one trace that contains the server spans of `web`, `catalog`, `orders`, `stock`, and `payment`, with one root span.
- All five services receive the same `x-request-id`.

### Task 4: Where the time goes

A request takes more than half a second. Two of the services `catalog`,
`stock`, and `payment` are to blame, for different reasons.

- `/tmp/kbook/ch70/slow-app` contains the name of the service that works for a long time itself.
- `/tmp/kbook/ch70/slow-network` contains the name of the service that answers quickly, but sits behind a slow network.

### Task 5: One customer's errors

The customer `globex` gets errors; the others do not.

- `/tmp/kbook/ch70/failing` contains the name of the service where the errors start (its callers only pass them on).
- `/tmp/kbook/ch70/failing-trace` contains the trace ID of one of `globex`'s failed requests, in which that service answered with a 500.

## Exam tips

> **Exam tip:** No traces at all? Follow the path: is there a Telemetry with
> a provider for this namespace, and what percentage? Does the provider's
> name match `extensionProviders` in the mesh configuration? Does the
> Collector log export errors? Is the exporter in the pipeline?

> **Exam tip:** Traces that stop at the same service every time mean that
> this service does not pass the headers on. The service to fix is the last
> one in the trace, not the first one missing.

> **Exam tip:** Compare durations in pairs. A client span and the server
> span under it tell you whether to look at the service or at the network
> before you open any other tool.

## Common mistakes

- **Expecting the mesh to join the spans.** The sidecars make them; the application has to copy `traceparent`, `tracestate`, and `x-request-id` to its own calls.
- **Passing on `traceparent` only.** It works at 100%, and breaks when someone lowers the percentage: each sidecar then decides from a different request ID.
- **Defining the provider and no Telemetry** (or the other way round). Each does nothing without the other.
- **A provider that points to a Service that does not exist.** Istio then leaves tracing out of the sidecars' configuration, and nothing reports an error where you look. `istioctl proxy-config listener <pod> -o json | grep -A2 randomSampling` shows whether a sidecar traces, and how much.
- **Forgetting the 1% default.** Set `randomSamplingPercentage` while you investigate, and lower it afterwards.
- **Changing the Collector's ConfigMap and not restarting it.** It reads its configuration when it starts.
- **A Collector component that is in no pipeline.** It is configured, but never used.
- **Reading a trace too early.** Sidecars send their spans every few seconds; wait, then load it again.
- **Blaming the service with the longest span.** The root's span is always the longest. Look for the span whose time is not explained by its children.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` In a trace, the client span of `orders`' call to `stock` lasts 214 ms, and the server span of `stock` under it lasts 12 ms. Where do you look next?

- **A.** At the code of `stock`, which is slow
- **B.** At the code of `orders`, which waits before it sends the request
- **C.** At the path between the two Pods: the network, the proxies, and connection setup
- **D.** At the services that `stock` calls

**2.** `CKNE` Every service of a shop runs in an Istio mesh with tracing at 100%. Traces of a request to `web` contain `web`, `catalog`, and `orders`, but `stock` and `payment`, which `orders` calls, always show up in separate traces. What has to change?

- **A.** `orders` has to copy the trace headers of the request it received to the requests it makes
- **B.** `stock` and `payment` have to be restarted, so that they get sidecars
- **C.** The Telemetry resource needs `stock` and `payment` in its selector
- **D.** The sidecar of `orders` needs a higher sampling percentage

**3.** `CKNE` What does `00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01` in a `traceparent` header tell the service that receives it?

- **A.** The request ID, the customer's ID, and that the request is urgent
- **B.** The span ID it must use for its own span, and the number of hops so far
- **C.** The trace's start time, its duration, and its status
- **D.** The trace's ID, the span ID of the caller, which becomes the parent of its own span, and that the caller sampled the trace

**4.** `CKNE` You add a tracing provider to Istio's `meshConfig.extensionProviders`. The Collector it points to works, but no spans arrive. What is missing?

- **A.** A Service of type LoadBalancer for the Collector
- **B.** A Telemetry resource that uses the provider
- **C.** An annotation `prometheus.io/scrape: "true"` on every Pod
- **D.** A DestinationRule that turns off mutual TLS for the Collector

**5.** `CKNE` A Telemetry resource names the right provider and sets nothing else under `tracing`. You send five requests and find no trace. What is the most likely reason?

- **A.** Without `randomSamplingPercentage`, Istio traces 1% of the requests
- **B.** Tracing starts only after 100 requests
- **C.** The sidecars have to be restarted after every change to a Telemetry resource
- **D.** Istio only traces requests that fail

**6.** `CKNE` The services of a shop pass on `traceparent` and `tracestate`. At 100% sampling, every trace has all ten spans. After the percentage is lowered to 25, most traces have only two or four. Which change makes the sampled traces whole again?

- **A.** Send `traceparent` with the sampled flag `01` from the client
- **B.** Give the Collector more memory
- **C.** Raise the timeout of the batch exporter
- **D.** Have the services pass on `x-request-id` too, so that every sidecar makes the same decision

**7.** `CKNE` You want to keep every trace that contains an error or takes longer than half a second, and drop all others. How?

- **A.** Set `randomSamplingPercentage` to the share of failing requests
- **B.** Use tail sampling in the Collector: it decides when the trace's spans have arrived
- **C.** Set the sampled flag to `00` on requests that succeed
- **D.** Use head sampling in the client's sidecar, with a rule for the status code

**8.** `CKNE` The OpenTelemetry Collector's configuration defines the exporter `otlp_grpc/jaeger`, its log shows no errors, and Jaeger stays empty. The sidecars do reach the Collector. What do you check first?

- **A.** Whether the Collector's Pod has a sidecar
- **B.** Whether Jaeger is scraped by Prometheus
- **C.** Whether the exporter is listed in the `traces` pipeline under `service.pipelines`
- **D.** Whether the Collector runs on the same node as Jaeger

**9.** `CKNE` In a trace, the client span of `orders`' call to `payment` has three server spans of `payment` under it, one after the other, each with status 500. What happened?

- **A.** `payment` has three replicas, and each of them answered
- **B.** `orders`' sidecar sent the request three times: the first try and two retries
- **C.** The application `orders` called `payment` in a loop
- **D.** The spans were delivered to Jaeger three times

**10.** `CKNE` Which statement about the OpenTelemetry Collector and Jaeger is right?

- **A.** The Collector stores the traces, and Jaeger sends them to it
- **B.** Both do the same, and you run one or the other
- **C.** The Collector makes the spans by reading the network traffic of every Pod
- **D.** The Collector receives, processes, and exports spans; Jaeger stores them and shows them

**11.** `CKNE` A request without sidecars passes three services, all selected by CiliumNetworkPolicies with HTTP rules, and each passes `traceparent` on. How do you see the network flows of exactly this request?

- **A.** `hubble observe --trace-id <trace ID>`
- **B.** `hubble observe --protocol trace`
- **C.** `cilium-dbg monitor --type trace`
- **D.** `kubectl logs` of the Cilium agent, filtered by the trace ID

**12. (Task)** `CKNE` Istio has a tracing provider named `otel`. Trace 10% of the requests of every workload in the namespace `store`, and put the value of the request header `x-tenant` on the spans as the attribute `tenant` (`unknown` when the header is missing).

**13. (Task)** `CKNE` Jaeger's API is port-forwarded to `localhost:16686`. Find the traces of the last hour in which the service `web.shop` took part and a span has the attribute `customer` with the value `globex`, and print their trace IDs.

**14. (Task)** `CKNE` The OpenTelemetry Collector in the namespace `tracing` (Deployment and ConfigMap `otel-collector`, key `config.yaml`) receives spans, but its log repeats `connection refused` for `jaeger:14250`. Jaeger's Service listens for OTLP over gRPC on port 4317, without TLS. Repair the export.

<details>
<summary>Answers</summary>

**1. C.** The server span covers the time `stock` needed, from receiving the request to sending its answer: 12 ms. The client span covers the wait on the other side. The 202 ms between them were spent on the way (Step 4). A slow `stock` would show a long server span, and slow calls made by `stock` would be children of it.

**2. A.** Both services have spans, so they have sidecars and are traced. Their spans have no parent because `orders` sends its calls without `traceparent`: its sidecar cannot know which incoming request caused them, and starts a new trace for each. Only the application can pass the headers on (Step 3).

**3. D.** The fields are the version (`00`), the trace ID (32 hex digits), the parent's span ID (16), and flags, whose last bit is the sampled flag. The receiver makes a new span ID for its own span and sends that one on as the parent in its own calls.

**4. B.** The provider is only a name and an address. A Telemetry resource switches tracing on, for the mesh, a namespace, or some workloads, with the provider's name and a percentage (Step 2). The scrape annotations are for metrics.

**5. A.** The default is 1%, so five requests give no trace about 95 times out of 100. Set the percentage to 100 while you investigate. Sidecars receive changes from istiod without a restart; only connections that are already open keep the old configuration for a short time.

**6. D.** Below 100%, each sidecar decides from the request ID whether to trace. A service that does not pass `x-request-id` on gets a new one for each of its calls, and with it a new decision (Step 7). In this book's cluster, the sampled flag of the caller did not force a trace.

**7. B.** Head sampling decides when the request starts, before anyone knows how it will end. Tail sampling holds a trace's spans for some seconds and then applies rules such as `status_code` and `latency` (Step 7). The sidecars have to send everything to the Collector for this to work.

**8. C.** A component that is defined but not used in a pipeline does nothing, and nothing fails. An exporter that is in the pipeline but cannot reach Jaeger would log export errors. Remember to restart the Collector after changing its ConfigMap.

**9. B.** A retry is made by the proxy, inside one client span, so each try adds a server span under it (Step 6). Calls made by the application in a loop would each have a client span of their own.

**10. D.** The Collector is a pipeline in the middle: programs and sidecars send it OTLP, and it exports to one or more backends, such as Jaeger. It keeps nothing for later, and it does not create spans by itself.

**11. A.** Cilium's HTTP proxy reads the `traceparent` header, and Hubble stores the trace ID with the HTTP flows, so it can filter by it (Step 8). `trace` in `cilium-dbg monitor` and in Hubble's flow types means datapath trace events, which have nothing to do with distributed traces. In a mesh with mutual TLS, Cilium cannot read the header.

**12.**

```bash
kubectl apply -f - <<'EOF'
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: tracing
  namespace: store
spec:
  tracing:
    - providers:
        - name: otel
      randomSamplingPercentage: 10
      customTags:
        tenant:
          header:
            name: x-tenant
            defaultValue: unknown
EOF
```

Without a `selector`, the resource applies to every workload in its namespace. To keep the sampled traces whole at 10%, the services have to pass on `x-request-id` together with `traceparent`, and `x-tenant` if the attribute should be on the later spans too.

**13.**

```bash
curl -s -G localhost:16686/api/v3/traces \
  --data-urlencode 'query.service_name=web.shop' \
  --data-urlencode "query.start_time_min=$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)" \
  --data-urlencode "query.start_time_max=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --data-urlencode 'query.attributes={"customer":"globex"}' \
  | jq -r '.result.resourceSpans[].scopeSpans[].spans[].traceId' | sort -u
```

The service name and both times are required. In the UI, the same search is: service `web.shop`, tags `customer=globex`, lookback one hour. The helper from this chapter does it with `spans.sh -l web.shop customer=globex`.

**14.**

```bash
kubectl -n tracing logs deploy/otel-collector | tail -3
kubectl -n tracing edit configmap otel-collector
```

Change the exporter to:

```yaml
exporters:
  otlp_grpc/jaeger:
    endpoint: jaeger:4317
    tls:
      insecure: true
```

```bash
kubectl -n tracing rollout restart deployment/otel-collector
kubectl -n tracing rollout status deployment/otel-collector
kubectl -n tracing logs deploy/otel-collector | grep -i error
```

The OTLP exporter uses TLS unless told otherwise, so correcting the port alone gives a handshake error. The Collector reads its configuration only when it starts.

</details>

<!-- QUESTIONS:END -->

## Further reading

- OpenTelemetry: [Traces](https://opentelemetry.io/docs/concepts/signals/traces/), [Context propagation](https://opentelemetry.io/docs/concepts/context-propagation/), [Collector configuration](https://opentelemetry.io/docs/collector/configuration/), [Sampling](https://opentelemetry.io/docs/concepts/sampling/)
- W3C: [Trace Context](https://www.w3.org/TR/trace-context/) (the `traceparent` header)
- Istio: [Distributed tracing](https://istio.io/latest/docs/tasks/observability/distributed-tracing/), [Telemetry API](https://istio.io/latest/docs/reference/config/telemetry/)
- Jaeger: [Documentation](https://www.jaegertracing.io/docs/latest/)
- Cilium: [Hubble and layer 7 visibility](https://docs.cilium.io/en/stable/observability/visibility/)
