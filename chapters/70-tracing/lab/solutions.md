# Chapter 70 lab: solutions

Keep Jaeger at hand, and a small tool that prints a trace as a tree:

```bash
kubectl -n ch70-obs port-forward service/jaeger 16686:16686 >/dev/null 2>&1 &
spans() { bash chapters/70-tracing/manifests/spans.sh "$@"; }
```

## Task 1: The Collector's export

The Collector's log says what happens to the spans it gets:

```bash
kubectl -n ch70-obs logs deploy/otel-collector | grep -i -E 'warn|error' | tail -3
kubectl -n ch70-obs get configmap otel-collector -o yaml
```

The exporter sends to `jaeger:14250`, a port the Service does not have (it
was Jaeger's own gRPC port, before OTLP), and it expects TLS. Jaeger takes
OTLP over gRPC on 4317, without TLS:

```yaml
    exporters:
      otlp_grpc/jaeger:
        endpoint: jaeger:4317
        tls: {insecure: true}
        sending_queue:
          batch: {flush_timeout: 1s}
```

```bash
kubectl -n ch70-obs edit configmap otel-collector
kubectl -n ch70-obs rollout restart deployment/otel-collector
```

Fixing only the port is not enough: the export then fails in the TLS
handshake. The restart matters too, because the Collector reads the file
only when it starts. `chapters/70-tracing/manifests/collector.yaml` has a
working configuration to compare with.

## Task 2: Tracing for the shop

```bash
kubectl -n ch70-shop apply -f - <<'EOF'
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: tracing
spec:
  tracing:
    - providers:
        - name: lab-otel
      randomSamplingPercentage: 100
      customTags:
        customer:
          header:
            name: x-customer
            defaultValue: none
EOF
```

Without `randomSamplingPercentage`, Istio traces 1% of the requests. The
change reaches open connections only after the sidecars have drained them,
so allow a minute before you judge it.

## Task 3: One request, one trace

Ask `web` and compare what each service received:

```bash
kubectl -n ch70-shop exec deploy/client -c shell -- curl -s http://web/
kubectl -n ch70-shop get deployments -o custom-columns='NAME:.metadata.name,FORWARD:.spec.template.spec.containers[0].env[?(@.name=="FORWARD")].value'
```

The trace ID and the request ID change after one of the two services that
make calls (`web` or `orders`): it passes on only `x-customer`. Give it the
trace headers too, and keep the customer:

```bash
kubectl -n ch70-shop set env deployment/web deployment/orders FORWARD=x-request-id,traceparent,tracestate,x-customer
kubectl -n ch70-shop rollout status deployment
```

`catalog`, `stock`, and `payment` call nobody, so what they forward does not
matter.

## Task 4: Where the time goes

```bash
kubectl -n ch70-shop exec deploy/client -c shell -- curl -s -o /dev/null http://web/
sleep 10
spans -l web.ch70-shop | head -3
spans <trace id>
```

Compare the two lines of each call to `catalog`, `stock`, and `payment`:

- One has a client span and a server span of about 350 milliseconds: the service itself takes the time. That is `slow-app`.
- One has a client span of more than 200 milliseconds and a server span of about 12 under it: the answer spends the time on its way. That is `slow-network`. (Its Pod delays every packet it sends with `tc netem`.)

```bash
echo <service> > /tmp/kbook/ch70/slow-app
echo <service> > /tmp/kbook/ch70/slow-network
```

## Task 5: One customer's errors

With the attribute from Task 2, Jaeger can search for the customer (in the
UI: service `web.ch70-shop`, tags `customer=globex error=true`):

```bash
spans -l web.ch70-shop customer=globex | head -3
spans <trace id>
```

Every span from the client down to one service has status 500. The last one
in that chain, a server span with nothing failing under it, is where the
error starts; its callers pass it on.

```bash
echo <service> > /tmp/kbook/ch70/failing
echo <trace id> > /tmp/kbook/ch70/failing-trace
```

`loadgen` sends one of `globex`'s requests every three seconds, so there is
always a recent one. Traces are kept in Jaeger's memory: if its Pod
restarts, pick a new one.
