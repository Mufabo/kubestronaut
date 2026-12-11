# Chapter 69 lab: solutions

Query Prometheus from your machine while you work:

```bash
kubectl -n ch69-mon port-forward service/prometheus-server 9090:80 >/dev/null &
promql() { curl -s localhost:9090/api/v1/query --data-urlencode "query=$1" | jq -r '.data.result[] | "\(.metric | del(.__name__) | tostring)  \(.value[1])"'; }
```

## Task 1: Hubble's metrics

A values file keeps the `labelsContext` commas away from `--set`, which would
split the list at every comma. `--reuse-values` keeps everything else the
profile set (kube-proxy replacement, LB-IPAM, Gateway API, Hubble Relay).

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
promql 'sum by (source_app, destination_workload) (rate(hubble_http_requests_total{destination_namespace="ch69-shop"}[1m]))'
```

The Prometheus chart scrapes the `hubble-metrics` Service on its own: the
Service carries `prometheus.io/scrape: "true"` and port 9965. The series
appear within a minute after the agents are back.

Why `source_app` and not `source_workload`: the HTTP requests and the drops
are recorded on the server's node, and that agent fills `source_workload`
only for clients on its own node. `source_app` comes from the client's
security identity, which every node knows.

## Task 2: Who is turned away

```bash
promql 'sum by (source_app, reason) (rate(hubble_drop_total{destination_workload="api"}[1m]))'
```

One app has a rate of `POLICY_DENIED` drops; write its name:

```bash
echo <app> > /tmp/kbook/ch69/dropped
```

Hubble's flows say the same: `kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server hubble-relay.kube-system:80 --namespace ch69-shop --verdict DROPPED`.
Reading the policy `api` works too: the client its `In` list leaves out.

## Task 3: The error ratio

```bash
cat > /tmp/kbook/ch69/errors.promql <<'EOF'
sum by (destination_workload) (rate(hubble_http_requests_total{destination_namespace="ch69-shop", status=~"5.."}[2m]))
/
sum by (destination_workload) (rate(hubble_http_requests_total{destination_namespace="ch69-shop"}[2m]))
EOF
promql "$(cat /tmp/kbook/ch69/errors.promql)"
```

Both sides are summed by `destination_workload` only, so the division
matches them on that label and the result has no other. Dividing two
`rate()`s over the same window gives the same ratio as dividing two
`increase()`s.

## Task 4: The slow workload

```bash
cat > /tmp/kbook/ch69/p99.promql <<'EOF'
histogram_quantile(0.99, sum by (le, destination_workload) (rate(istio_request_duration_milliseconds_bucket{reporter="destination", destination_workload_namespace="ch69-mesh"}[2m])))
EOF
promql "$(cat /tmp/kbook/ch69/p99.promql)"
promql "$(cat /tmp/kbook/ch69/p99.promql) > 500"
echo <workload> > /tmp/kbook/ch69/slow
```

Without `reporter="destination"`, the sum adds the clients' buckets (which
include the network and the server's sidecar) to the servers', and the
percentile is a different number. Without `le` in the `sum by`,
`histogram_quantile()` has no buckets and returns nothing.

## Task 5: The missing sidecar metrics

`ratings`' Pod template sets `prometheus.io/scrape: "false"`. The injector
keeps an annotation that is already there, so Prometheus skips the Pod; only
`loadgen`'s sidecar (`reporter="source"`) counts `ratings`' requests.

```bash
kubectl -n ch69-mesh get pods -l app=ratings -o jsonpath='{.items[0].metadata.annotations}'; echo
kubectl -n ch69-mesh patch deployment ratings --type=json \
  -p '[{"op": "remove", "path": "/spec/template/metadata/annotations/prometheus.io~1scrape"}]'
kubectl -n ch69-mesh rollout status deployment/ratings
promql 'sum by (reporter) (rate(istio_requests_total{destination_workload="ratings"}[1m]))'
```

Without the annotation, the injector adds its own three (`scrape: "true"`,
port 15020, path `/stats/prometheus`). Setting it to `"true"` works too.
