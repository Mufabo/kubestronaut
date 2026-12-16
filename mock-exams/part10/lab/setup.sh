#!/usr/bin/env bash
# Build the Part X simulator on the cilium-kpr cluster: Hubble exporting every
# dropped flow (no metrics), Istio with a tracing provider and JSON access logs
# (switched off), Prometheus, Jaeger, a Collector that delivers nothing, five
# namespaces with busy clients and faults, and one exam context.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

rm -f "${STATE}/start"
require_cmd helm python3
cluster_require "$LAB_PROFILE"
for ns in "$SHOP" "$MESH" "$BANK" "$OPS"; do lab_teardown_ns "$ns"; done
remove_monitoring
save_corefile
restore_corefile
install_istio
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE" "$JAEGER_IMAGE" "$OTEL_COLLECTOR_IMAGE"
hubble_exam
lab_course_reset "$COURSE" 1 2 3 4 5 6 7 8
mkdir -p "$STATE"

# The exam context: the same cluster and user as kind-kbook.
cluster="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"kind-${CLUSTER_NAME}\")].context.cluster}")"
user="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"kind-${CLUSTER_NAME}\")].context.user}")"
kubectl config set-context "$CTX" --cluster="$cluster" --user="$user" >/dev/null

# Who does what: new each setup.
mapfile -t who_shop < <(printf '%s\n' cart search ads mail | shuf)
echo "${who_shop[0]}" >"${STATE}/refused"
echo "${who_shop[1]}" >"${STATE}/dropped"
mapfile -t leaf < <(printf '%s\n' catalog stock payment | shuf)
echo "${leaf[0]}" >"${STATE}/slow"
echo "${leaf[1]}" >"${STATE}/retried"
mapfile -t who_bank < <(printf '%s\n' teller report audit | shuf)
echo "${who_bank[0]}" >"${STATE}/denied"
mapfile -t who_ops < <(printf '%s\n' batch invoice backup | shuf)
echo "${who_ops[0]}" >"${STATE}/lost"
wrong="$(printf '%s\n' valut vualt vaullt | shuf -n 1)"
echo "$wrong" >"${STATE}/wrong-name"
if ((RANDOM % 2)); then flag=UH; else flag=NC; fi
echo "$flag" >"${STATE}/flag"

for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done
kubectl label namespace "$MESH" istio-injection=enabled >/dev/null
install_prometheus

# server <name>: agnhost on port 8080
server() {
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
      terminationGracePeriodSeconds: 1
      containers:
        - name: $1
          image: ${AGNHOST_IMAGE}
          args: [netexec, --http-port=8080, --udp-port=8090]
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /healthz, port: 8080}}
YAML
}
# service <name> <selector app> <port>:<target port>...
service() {
  local name=$1 app=$2 p; shift 2
  printf -- '---\napiVersion: v1\nkind: Service\nmetadata: {name: %s}\nspec:\n  selector: {app: %s}\n  ports:\n' "$name" "$app"
  for p in "$@"; do printf '    - {name: http-%s, port: %s, targetPort: %s}\n' "${p%:*}" "${p%:*}" "${p#*:}"; done
}
# shell <name> <mode> [<more labels>]: netshoot, running run.sh in that mode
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
    metadata: {labels: {app: $1${3:+, $3}}}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sh", "/run/lab/run.sh"]
          env: [{name: MODE, value: "$2"}]
          volumeMounts: [{name: run, mountPath: /run/lab}]
      volumes: [{name: run, configMap: {name: run}}]
YAML
}

for ns in "${NAMESPACES[@]}"; do
  kubectl -n "$ns" create configmap run --from-file=run.sh=/dev/stdin >/dev/null <<SH
get() { curl -s -o /dev/null -m \${T:-1} "\$@" </dev/null; }
ask() { dig +search +short +tries=1 +time=2 "\$1" A </dev/null >/dev/null; }
case "\$MODE" in
  0) exec sleep infinity ;;
  1) f() { get http://depot/; } ;;
  2) f() { get http://depot/; get http://depot:81/; } ;;
  3) f() { get http://vault/; } ;;
  4) f() { get http://vault/; get http://vault/; } ;;
  5) f() { for c in acme globex initech; do T=5 get -H "x-customer: \$c" http://web/; get http://refunds/; done; } ;;
  6) f() { ask vault.${BANK}; ask kubernetes.default; } ;;
  7) f() { ask ${wrong}.${BANK}; ask kubernetes.default; } ;;
esac
while true; do f; sleep 3; done
SH
done

# Questions 3 and 5: Jaeger, and a Collector with two faults: no gRPC receiver,
# and an exporter that no pipeline uses.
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
    - {name: otlp-grpc, port: 4317, targetPort: otlp-grpc, appProtocol: grpc}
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
          http: {endpoint: 0.0.0.0:4318}
    exporters:
      debug: {}
      otlp_grpc/jaeger:
        endpoint: jaeger:4317
        tls: {insecure: true}
        sending_queue:
          batch: {flush_timeout: 1s}
    service:
      pipelines:
        traces:
          receivers: [otlp]
          exporters: [debug]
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
          readinessProbe: {tcpSocket: {port: otlp-http}}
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
  shell tools 0
} | kubectl -n "$MON" apply -f - >/dev/null

# Question 1: depot. Its policy turns one client away; another one also calls
# port 81, where nothing listens.
{
  server depot
  service depot depot 80:8080 81:8081
  for i in 0 1 2 3; do
    mode=1
    ((i != 0)) || mode=2
    shell "${who_shop[i]}" "$mode"
  done
  cat <<YAML
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: depot}
spec:
  podSelector: {matchLabels: {app: depot}}
  ingress:
    - from: [{podSelector: {matchExpressions: [{key: app, operator: In, values: [${who_shop[0]}, ${who_shop[2]}, ${who_shop[3]}]}]}}]
YAML
} | kubectl -n "$SHOP" apply -f - >/dev/null

# Question 6: vault, two clients it accepts, one it denies, and the scanner.
{
  server vault
  service vault vault 80:8080
  shell "${who_bank[0]}" 3
  shell "${who_bank[1]}" 3 "role: client"
  shell "${who_bank[2]}" 3 "role: client"
  shell prober 4
  cat <<'YAML'
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: vault}
spec:
  podSelector: {matchLabels: {app: vault}}
  ingress: [{from: [{podSelector: {matchLabels: {role: client}}}]}]
YAML
} | kubectl -n "$BANK" apply -f - >/dev/null

# Question 8: three Pods that look up names.
{
  shell "${who_ops[0]}" 7
  shell "${who_ops[1]}" 6
  shell "${who_ops[2]}" 6
} | kubectl -n "$OPS" apply -f - >/dev/null

# Questions 2, 4, 5, and 7: the mesh. mesh_app <name> <urls it calls>
mesh_app() {
  local work=10 fail="" flaky=0
  [[ "$1" != "${leaf[0]}" ]] || work=600
  [[ "$1" != "${leaf[1]}" ]] || flaky=1
  [[ "$1" != "${leaf[2]}" ]] || fail=globex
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
      terminationGracePeriodSeconds: 1
      containers:
        - name: app
          image: ${NETSHOOT_IMAGE}
          command: ["python3", "/app/app.py"]
          env:
            - {name: NAME, value: $1}
            - {name: CALLS, value: "$2"}
            - {name: FORWARD, value: "traceparent,tracestate,x-customer"}
            - {name: WORK_MS, value: "${work}"}
            - {name: FAIL_FOR, value: "${fail}"}
            - {name: FLAKY, value: "${flaky}"}
          ports: [{name: http, containerPort: 8080}]
          readinessProbe: {tcpSocket: {port: http}}
          volumeMounts: [{name: app, mountPath: /app}]
      volumes: [{name: app, configMap: {name: app}}]
YAML
}
mesh() {
  mesh_app web "http://catalog http://orders"
  mesh_app catalog ""
  mesh_app orders "http://stock http://payment"
  mesh_app stock ""
  mesh_app payment ""
  mesh_app refunds ""
  for s in "${SERVICES[@]}"; do service "$s" "$s" 80:8080; done
  shell loadgen 5
  cat <<YAML
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata: {name: ${leaf[1]}}
spec:
  hosts: [${leaf[1]}]
  http:
    - route: [{destination: {host: ${leaf[1]}}}]
      retries: {attempts: 2, retryOn: 5xx}
---
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata: {name: tracing}
spec:
  tracing:
    - providers: [{name: ${PROVIDER}}]
      randomSamplingPercentage: 25
YAML
  if [[ "$flag" == UH ]]; then
    service refunds refund 80:8080
  else
    service refunds refunds 80:8080
    cat <<'YAML'
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata: {name: refunds}
spec: {hosts: [refunds], http: [{route: [{destination: {host: refunds, subset: v2}}]}]}
YAML
  fi
}
kubectl -n "$MESH" create configmap app --from-file="${here}/app.py" >/dev/null
apply_mesh() { mesh | kubectl -n "$MESH" apply -f -; }
wait_for "istiod to accept the mesh's resources" 60 apply_mesh

for ns in "${NAMESPACES[@]}"; do
  kubectl -n "$ns" rollout status deployment --timeout=300s >/dev/null
done
shop_answers() { [[ "$(mesh_code http://web/)" == 200 ]]; }
wait_for "the mesh to answer" 180 shop_answers
metrics_arrive() { [[ -n "$(values_of 'rate(istio_requests_total{destination_workload="web"}[2m]) > 0' destination_workload)" ]]; }
wait_for "Prometheus to scrape the sidecars" 180 metrics_arrive

date +%s >"${STATE}/start"
info "Exam ready: 8 questions, ${EXAM_MINUTES} minutes. Questions: mock-exams/part10/part10.md"
info "Score with: make mock-score EXAM=part10"
