#!/usr/bin/env bash
# Chapter 70 lab: Istio with a tracing provider, Jaeger and a Collector that
# cannot reach it, and a shop of five services: one breaks the trace, one is
# slow, one sits behind a slow network, and one fails for one customer.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

require_cmd python3
cluster_require "$LAB_PROFILE"
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
install_istio
kind_preload "$NETSHOOT_IMAGE" "$JAEGER_IMAGE" "$OTEL_COLLECTOR_IMAGE"
lab_course_reset "$LAB_ANSWERS" .
mkdir -p "$STATE"

# Which service has which problem: new each setup.
leaves=(catalog stock payment)
turn=$((RANDOM % 3)) flip=$((RANDOM % 2))
slow_app="${leaves[turn]}"
slow_net="${leaves[(turn + 1 + flip) % 3]}"
failing="${leaves[(turn + 2 - flip) % 3]}"
if ((RANDOM % 2)); then broken=web; else broken=orders; fi
echo "$slow_app" >"${STATE}/slow-app"
echo "$slow_net" >"${STATE}/slow-network"
echo "$failing" >"${STATE}/failing"

for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done
kubectl label namespace "$SHOP" istio-injection=enabled >/dev/null

# shell <name> <command>: a netshoot Pod.
shell() {
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1}
spec:
  replicas: 1
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1}}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sh", "-c", "$2"]
YAML
}

{
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: jaeger}
spec:
  replicas: 1
  selector: {matchLabels: {app: jaeger}}
  template:
    metadata: {labels: {app: jaeger}}
    spec:
      containers:
        - name: jaeger
          image: ${JAEGER_IMAGE}
          ports:
            - {name: ui, containerPort: 16686}
            - {name: otlp-grpc, containerPort: 4317}
            - {name: otlp-http, containerPort: 4318}
          readinessProbe: {httpGet: {path: /, port: ui}}
---
apiVersion: v1
kind: Service
metadata: {name: jaeger}
spec:
  selector: {app: jaeger}
  ports:
    - {name: ui, port: 16686, targetPort: ui}
    - {name: otlp-grpc, port: 4317, targetPort: otlp-grpc}
    - {name: otlp-http, port: 4318, targetPort: otlp-http}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: otel-collector}
data:
  config.yaml: |
    receivers:
      otlp:
        protocols:
          grpc: {endpoint: 0.0.0.0:4317}
          http: {endpoint: 0.0.0.0:4318}
    exporters:
      otlp_grpc/jaeger:
        endpoint: jaeger:14250
        sending_queue:
          batch: {flush_timeout: 1s}
    service:
      pipelines:
        traces:
          receivers: [otlp]
          exporters: [otlp_grpc/jaeger]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: otel-collector}
spec:
  replicas: 1
  selector: {matchLabels: {app: otel-collector}}
  template:
    metadata: {labels: {app: otel-collector}}
    spec:
      terminationGracePeriodSeconds: 5
      containers:
        - name: collector
          image: ${OTEL_COLLECTOR_IMAGE}
          args: ["--config=/etc/otel/config.yaml"]
          ports:
            - {name: otlp-grpc, containerPort: 4317}
            - {name: otlp-http, containerPort: 4318}
          readinessProbe: {tcpSocket: {port: otlp-grpc}}
          volumeMounts: [{name: config, mountPath: /etc/otel}]
      volumes:
        - name: config
          configMap: {name: otel-collector}
---
apiVersion: v1
kind: Service
metadata: {name: otel-collector}
spec:
  selector: {app: otel-collector}
  ports:
    - {name: otlp-grpc, port: 4317, targetPort: otlp-grpc, appProtocol: grpc}
    - {name: otlp-http, port: 4318, targetPort: otlp-http}
YAML
  shell tools "sleep infinity"
} | kubectl -n "$OBS" apply -f - >/dev/null

# service <name> <urls it calls>: app.py, with the problems chosen above. The
# init container delays every packet the Pod sends (the slow network).
service() {
  local work=10 fail="" forward="x-request-id,traceparent,tracestate,x-customer" net=""
  [[ "$1" != "$slow_app" ]] || work=350
  [[ "$1" != "$failing" ]] || fail=globex
  [[ "$1" != "$broken" ]] || forward=x-customer
  [[ "$1" != "$slow_net" ]] || net="
      initContainers:
        - name: net
          image: ${NETSHOOT_IMAGE}
          command: [tc, qdisc, add, dev, eth0, root, netem, delay, 200ms]
          securityContext: {capabilities: {add: [NET_ADMIN]}}"
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1}
spec:
  replicas: 1
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1}}
    spec:
      terminationGracePeriodSeconds: 1${net}
      containers:
        - name: app
          image: ${NETSHOOT_IMAGE}
          command: ["python3", "/app/app.py"]
          env:
            - {name: NAME, value: $1}
            - {name: CALLS, value: "$2"}
            - {name: WORK_MS, value: "${work}"}
            - {name: FORWARD, value: "${forward}"}
            - {name: FAIL_FOR, value: "${fail}"}
          ports: [{name: http, containerPort: 8080}]
          readinessProbe: {tcpSocket: {port: http}}
          volumeMounts: [{name: app, mountPath: /app}]
      volumes: [{name: app, configMap: {name: app}}]
---
apiVersion: v1
kind: Service
metadata: {name: $1}
spec:
  selector: {app: $1}
  ports: [{name: http, port: 80, targetPort: http}]
YAML
}
kubectl -n "$SHOP" create configmap app --from-file="${here}/../manifests/app.py" >/dev/null
# shellcheck disable=SC2016 # expanded by loadgen's shell, not here
loop='while true; do for c in acme globex initech; do curl -s -o /dev/null -m 5 -H \"x-customer: $c\" http://web/; sleep 1; done; done'
{
  service web "http://catalog http://orders"
  service catalog ""
  service orders "http://stock http://payment"
  service stock ""
  service payment ""
  shell loadgen "$loop"
  shell client "sleep infinity"
} | kubectl -n "$SHOP" apply -f - >/dev/null

for ns in "${NAMESPACES[@]}"; do
  kubectl -n "$ns" rollout status deployment --timeout=300s >/dev/null
done
info "ready: Jaeger in ${OBS} (kubectl -n ${OBS} port-forward service/jaeger 16686:16686); answers go in ${LAB_ANSWERS}"
