# Solutions: Part X simulator

Read these after scoring. `solve.sh` in this folder does the same for the
test loop. Which client, service, and name is at fault changes with every
setup; the examples use one set.

The commands use these helpers (Chapters 69 and 70):

```bash
source versions.env
kubectl -n p10-mon port-forward service/prometheus 9090:80 >/dev/null 2>&1 &
kubectl -n p10-mon port-forward service/jaeger 16686:16686 >/dev/null 2>&1 &
promql() { curl -s localhost:9090/api/v1/query --data-urlencode "query=$1" | jq -r '.data.result[] | "\(.metric | del(.__name__) | tostring)  \(.value[1])"'; }
spans() { bash chapters/70-tracing/manifests/spans.sh "$@"; }
```

## Question 1 | Refused and dropped

`labelsContext` contains commas, so use a values file, not `--set`. Add
Question 6's exporter to the same file (below) and you restart the agents
only once:

```yaml
hubble:
  metrics:
    enabled:
      - "tcp:labelsContext=source_namespace,source_app,destination_namespace,destination_app"
      - "drop:labelsContext=source_namespace,source_app,destination_namespace,destination_app"
```

```bash
helm upgrade cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" -n kube-system --reuse-values -f values.yaml
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
```

Without `--reuse-values`, the upgrade would put every other setting back to
the chart's default, kube-proxy replacement included. After a minute or two:

```bash
promql 'sum by (source_app, destination_app) (rate(hubble_tcp_flags_total{flag="RST", source_app="depot"}[2m])) > 0'
promql 'sum by (source_app, reason) (rate(hubble_drop_total{destination_app="depot"}[2m])) > 0'
```

A port where nothing listens answers a SYN with a RST. The packet comes
*from* `depot`, so the client is the destination. A policy's drop is silent:
there is no RST, the client times out, and the client is the source.

## Question 2 | Two queries for the dashboard

```text
sum by (source_workload, destination_service_name) (
  rate(istio_requests_total{reporter="source", source_workload_namespace="p10-mesh", response_code=~"5.."}[2m])
)
```

`reporter="source"` is the callers' view, and here it matters: `refunds`
answers 503 without any server ever seeing the request, so with
`reporter="destination"` its failures are missing.

```text
sum by (destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter="destination", destination_workload_namespace="p10-mesh", le="250.0"}[2m]))
/
sum by (destination_workload) (rate(istio_request_duration_milliseconds_count{reporter="destination", destination_workload_namespace="p10-mesh"}[2m]))
```

The bucket of 250 counts every request that took 250 ms or less, including
those in the smaller buckets, so it is the whole numerator. The denominator
is `_count`, or the bucket `le="+Inf"`. (A percentile would answer the
opposite question: how long, for a given share.)

`le="250"` returns nothing at all. The sidecar exports the label like that,
but Prometheus 3 stores whole numbers as `250.0`. When a selector finds
nothing, list the values the label really has:

```bash
promql 'count by (le) (istio_request_duration_milliseconds_bucket)'
```

## Question 3 | A Collector that keeps everything to itself

```bash
kubectl -n p10-mon get configmap otel-collector -o jsonpath='{.data.config\.yaml}'
kubectl -n p10-mon logs deploy/otel-collector | tail
```

Two faults: the receiver has only `http`, and the exporter `otlp_grpc/jaeger`
is defined, but the pipeline exports to `debug`. With
`kubectl -n p10-mon edit configmap otel-collector`:

```yaml
receivers:
  otlp:
    protocols:
      grpc: {endpoint: 0.0.0.0:4317}
      http: {endpoint: 0.0.0.0:4318}
# ...
service:
  pipelines:
    traces:
      receivers: [otlp]
      exporters: [otlp_grpc/jaeger]
```

The Collector reads its file at the start:

```bash
kubectl -n p10-mon rollout restart deployment/otel-collector
```

To test it, send a span as in Step 1 of Chapter 70's walkthrough, and look it
up in Jaeger by its trace ID.

## Question 4 | Traces with holes

```bash
kubectl -n p10-mesh exec deploy/loadgen -c shell -- curl -s http://web/
```

```text
web traceparent=00-b4d6cf78a22911b0b98384500640fb65-a48414bb713dc52c-01 x-request-id=32192de6-4993-902a-8604-e7f3961164b6
catalog traceparent=00-b4d6cf78a22911b0b98384500640fb65-687b02eee43fbedd-00 x-request-id=fc892f4d-5e5d-47a0-88c0-f5346e65a9cc
orders traceparent=00-b4d6cf78a22911b0b98384500640fb65-767b1ee82934aed7-00 x-request-id=ed7ee46e-d663-41a4-8f35-3d592cd1a9a6
stock traceparent=00-b4d6cf78a22911b0b98384500640fb65-10a43ae9fdfe4d42-00 x-request-id=8faf2936-d904-9e76-8af9-9441c2b776be
payment traceparent=00-b4d6cf78a22911b0b98384500640fb65-56cf155d315b70d7-00 x-request-id=0e49f894-e5da-43c2-8939-9cb55f036864
```

One trace ID, but five different values of `x-request-id`. Each sidecar
decides from the request ID whether to trace, so at 25% the five sidecars
draw five times. `web` and `orders`, the two that call others, must pass it
on:

```bash
kubectl -n p10-mesh set env deployment/web deployment/orders FORWARD=x-request-id,traceparent,tracestate,x-customer
```

Raising the percentage to 100 hides the problem and keeps four times the
traces; the question rules it out.

## Question 5 | What the traces say

```bash
SINCE='5 minutes' spans -l web.p10-mesh
spans <trace ID>
```

Open a few of them. This one shows both, and a failure for `globex` besides:

```text
     0    765  loadgen.p10-mesh client  500
     6    758    web.p10-mesh server  500
    33    604      web.p10-mesh client  200
    35    602        catalog.p10-mesh server  200
   641    122      web.p10-mesh client  500
   642    121        orders.p10-mesh server  500
   657     89          orders.p10-mesh client  200
   657     13            stock.p10-mesh server  503
   693     52            stock.p10-mesh server  200
   748     13          orders.p10-mesh client  500
   749     12            payment.p10-mesh server  500
```

- **Slow:** `catalog`, the server span of 602 ms with no child span under it. `web` is longer still, but it waits for `catalog`.
- **Retried:** `stock`, with two server spans, the first with a 503, under *one* client span. The application `orders` made one call and got a 200; only the trace shows the first try. About half of the requests have one.

Copy the trace ID of one of those into `5/retried-trace`.

## Question 6 | Less noise in the audit file

In the Helm values (or by hand in `kube-system/cilium-flowlog-config`, if you
do not upgrade Cilium again afterwards):

```yaml
hubble:
  export:
    dynamic:
      enabled: true
      config:
        content:
          - name: denied
            filePath: /var/run/cilium/hubble/denied.log
            fileMaxSizeMb: 5
            fileMaxBackups: 1
            fieldMask:
              - time
              - node_name
              - verdict
              - drop_reason_desc
              - source.namespace
              - source.pod_name
              - destination.namespace
              - destination.pod_name
              - l4.TCP.destination_port
            includeFilters:
              - verdict: [DROPPED]
                destination_pod: ["p10-bank/"]
            excludeFilters:
              - source_pod: ["p10-bank/prober"]
```

`verdict` and `destination_pod` belong in one filter, where both have to
match. As two list entries they would be alternatives: every dropped flow,
and every flow to the bank. A Pod filter matches the start of the name, so
`p10-bank/` is the whole namespace.

Then read the file on the node where `vault` runs:

```bash
node=$(kubectl -n p10-bank get pod -l app=vault -o jsonpath='{.items[0].spec.nodeName}')
docker exec "$node" tail -n 20 /var/run/cilium/hubble/denied.log | jq -r .flow.source.pod_name | sort | uniq -c
```

## Question 7 | Refunds are down

The log first. A Telemetry with a `selector` applies to one workload, and
leaves the namespace's `tracing` in force for it:

```yaml
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata: {name: access-logs, namespace: p10-mesh}
spec:
  selector: {matchLabels: {app: loadgen}}
  accessLogging:
    - providers: [{name: envoy}]
      filter: {expression: "response.code >= 500"}
```

```bash
kubectl -n p10-mesh logs deploy/loadgen -c istio-proxy --since=30s | grep '^{' | jq -c '{authority, response_code, response_flags, response_code_details}'
```

There are two versions of the fault:

- `UH`, `no_healthy_upstream`: the Service has no endpoints. Its selector says `app: refund`, the Pods are labelled `app: refunds`.

  ```bash
  kubectl -n p10-mesh patch service refunds --type=merge -p '{"spec": {"selector": {"app": "refunds"}}}'
  ```

- `NC`, `cluster_not_found`: the VirtualService `refunds` sends everything to the subset `v2`, which no DestinationRule defines. Delete the VirtualService, or remove the subset from its route.

  ```bash
  kubectl -n p10-mesh delete virtualservice refunds
  ```

## Question 8 | The wrong name

Below `errors` in the Corefile (`kubectl -n kube-system edit configmap
coredns`), then restart CoreDNS or wait for it to reload:

```text
    log . {
        class denial
    }
```

```bash
kubectl -n kube-system rollout restart deployment coredns
kubectl -n kube-system logs -l k8s-app=kube-dns --since=20s | grep NXDOMAIN | grep 'p10-bank.svc.cluster.local. '
kubectl -n p10-ops get pods -o wide
```

All three Pods cause `NXDOMAIN` lines, because `vault.p10-bank` is tried with
every entry of the search list: `vault.p10-bank.p10-ops.svc.cluster.local`
does not exist, and nothing is wrong with that. Look for the name that fails
where it should work, directly in `svc.cluster.local`:

```text
[INFO] 10.244.1.236:33433 - 22347 "A IN valut.p10-bank.svc.cluster.local. udp 73 false 1232" NXDOMAIN qr,aa,rd 143 0.022069389s
```

The Service name is `valut`, and `10.244.1.236` is the Pod's address, here
one of `backup`.
