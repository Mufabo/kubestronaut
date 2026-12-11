# shellcheck shell=bash
# shellcheck disable=SC2154  # here comes from the sourcing script
# Shared by the Chapter 63 lab scripts: Istio with the Gateway API Inference
# Extension switched on, the Gateway API and Inference Extension CRDs, and the
# model servers' building blocks. The lab installs what is missing and
# removes what it installed.

NS=ch63-llm
GW="http://llm-gw-istio.${NS}.svc.cluster.local"
GWAPI_URL="https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
GAIE_URL="https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/${GAIE_VERSION}/manifests.yaml"
MARKS="${here}/.state"

# istiod_flag   istiod runs with the Inference Extension switched on
istiod_flag() {
  [[ "$(kubectl -n istio-system get deployment istiod -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="ENABLE_GATEWAY_API_INFERENCE_EXTENSION")].value}' 2>/dev/null)" == true ]]
}

install_stack() {
  require_cmd istioctl
  [[ "$(istioctl version --remote=false 2>/dev/null)" == *"${ISTIO_VERSION}"* ]] ||
    die "this lab needs istioctl ${ISTIO_VERSION} (versions.env); Chapter 36 shows how to install it"
  mkdir -p "$MARKS"
  if ! kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
    info "installing the Gateway API ${GATEWAY_API_VERSION} CRDs"
    kubectl apply --server-side -f "$GWAPI_URL" >/dev/null
    touch "${MARKS}/gateway-api-installed"
  fi
  if ! kubectl get crd inferencepools.inference.networking.k8s.io >/dev/null 2>&1; then
    info "installing the Gateway API Inference Extension ${GAIE_VERSION} CRDs"
    kubectl apply --server-side -f "$GAIE_URL" >/dev/null
    touch "${MARKS}/gaie-installed"
  fi
  if kubectl -n istio-system get deployment istiod >/dev/null 2>&1; then
    istiod_flag || die "Istio is installed without the Inference Extension (Chapter 61's lab installs it that way); remove it first: make teardown CH=61"
  else
    info "installing Istio ${ISTIO_VERSION} (minimal profile, with the Inference Extension)"
    istioctl install -y --set profile=minimal \
      --set values.pilot.env.SUPPORT_GATEWAY_API_INFERENCE_EXTENSION=true \
      --set values.pilot.env.ENABLE_GATEWAY_API_INFERENCE_EXTENSION=true \
      --set values.pilot.resources.requests.cpu=50m --set values.pilot.resources.requests.memory=128Mi \
      >/dev/null 2>&1 || die "istioctl install failed; run it by hand to see why"
    touch "${MARKS}/istio-installed"
  fi
  kubectl -n istio-system rollout status deployment/istiod --timeout=300s >/dev/null
}

remove_stack() {
  if [[ -f "${MARKS}/istio-installed" ]]; then
    info "removing Istio"
    istioctl uninstall --purge -y >/dev/null 2>&1 || true
    remove_istio_gatewayclasses
    lab_teardown_ns istio-system
    rm -f "${MARKS}/istio-installed"
  fi
  if [[ -f "${MARKS}/gaie-installed" ]]; then
    info "removing the Inference Extension CRDs this lab installed"
    kubectl delete -f "$GAIE_URL" --ignore-not-found >/dev/null 2>&1 || true
    rm -f "${MARKS}/gaie-installed"
  fi
  if [[ -f "${MARKS}/gateway-api-installed" ]]; then
    info "removing the Gateway API CRDs this lab installed"
    kubectl delete -f "$GWAPI_URL" --ignore-not-found >/dev/null 2>&1 || true
    rm -f "${MARKS}/gateway-api-installed"
  fi
}

# model_server <name> <replicas>   simulated vLLM servers (label app=<name>) serving kbook/chat-8b
model_server() {
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: $2
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {app: $1}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: sim
          image: ${LLMD_SIM_IMAGE}
          args: ["--model=kbook/chat-8b", "--port=8000", "--max-num-seqs=1",
                 "--time-to-first-token=100ms", "--inter-token-latency=50ms"]
          env:
            - {name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}
            - {name: NAMESPACE, valueFrom: {fieldRef: {fieldPath: metadata.namespace}}}
            - {name: POD_IP, valueFrom: {fieldRef: {fieldPath: status.podIP}}}
          ports: [{name: http, containerPort: 8000}]
          readinessProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 2}
          resources: {requests: {cpu: 10m, memory: 32Mi}}
YAML
}

# picker <name> <pool> <replicas>   an llm-d endpoint picker for the InferencePool <pool>
picker() {
  cat <<YAML
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: $1}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: $1}
rules:
  - {apiGroups: [""], resources: ["pods"], verbs: ["get", "watch", "list"]}
  - {apiGroups: ["inference.networking.k8s.io"], resources: ["inferencepools"], verbs: ["get", "watch", "list"]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: $1}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: $1}
subjects: [{kind: ServiceAccount, name: $1, namespace: ${NS}}]
---
apiVersion: v1
kind: ConfigMap
metadata: {name: $1}
data:
  default-plugins.yaml: |
    apiVersion: llm-d.ai/v1
    kind: EndpointPickerConfig
    plugins:
    - type: queue-scorer
    - type: kv-cache-utilization-scorer
    - type: prefix-cache-scorer
    - type: metrics-data-source
      parameters: {scheme: "http", path: "/metrics"}
    - type: core-metrics-extractor
    schedulingProfiles:
    - name: default
      plugins:
      - {pluginRef: queue-scorer, weight: 2}
      - {pluginRef: kv-cache-utilization-scorer, weight: 2}
      - {pluginRef: prefix-cache-scorer, weight: 3}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1}
spec:
  replicas: $3
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {app: $1}
    spec:
      serviceAccountName: $1
      containers:
        - name: epp
          image: ${LLMD_EPP_IMAGE}
          args: ["--pool-name=$2", "--pool-namespace=${NS}", "--config-file=/config/default-plugins.yaml",
                 "--zap-encoder=json", "--tracing=false"]
          ports:
            - {name: grpc, containerPort: 9002}
            - {name: grpc-health, containerPort: 9003}
            - {name: metrics, containerPort: 9090}
          startupProbe: {tcpSocket: {port: 9002}, periodSeconds: 1, failureThreshold: 120}
          readinessProbe: {grpc: {port: 9003, service: readiness}, periodSeconds: 2}
          resources: {requests: {cpu: 20m, memory: 64Mi}, limits: {memory: 256Mi}}
          volumeMounts: [{name: config, mountPath: /config}]
      volumes: [{name: config, configMap: {name: $1}}]
---
apiVersion: v1
kind: Service
metadata: {name: $1}
spec:
  selector: {app: $1}
  ports: [{name: grpc-ext-proc, port: 9002, appProtocol: kubernetes.io/h2c}]
---
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata: {name: $1}
spec:
  host: $1.${NS}.svc.cluster.local
  trafficPolicy: {tls: {mode: SIMPLE, insecureSkipVerify: true}}
YAML
}

# ask [curl options...]   a completion through the Gateway from the client; prints the
# answering Pod (x-inference-pod) and the HTTP status, e.g. "chat-5d...-x2k 200"
ask() {
  local prompt=${PROMPT:-Hello} tokens=${TOKENS:-2}
  kubectl -n "$NS" exec deploy/client -c main -- curl -s -m "${MAXTIME:-10}" -o /dev/null -D - \
    -w 'status %{http_code}\n' "$@" "${GW}/v1/completions" -H 'Content-Type: application/json' \
    -d "{\"model\": \"kbook/chat-8b\", \"prompt\": \"${prompt}\", \"max_tokens\": ${tokens}, \"ignore_eos\": true}" 2>/dev/null |
    tr -d '\r' | awk '/^x-inference-pod:/ {p=$2} /^status / {s=$2} END {print (p ? p : "-"), s}'
}

# answers <n>   which Deployments answered n requests through the Gateway (one exec), with counts
answers() {
  local n=$1
  kubectl -n "$NS" exec deploy/client -c main -- sh -c "for i in \$(seq $n); do curl -s -m 10 -o /dev/null -D - ${GW}/v1/completions -H 'Content-Type: application/json' -d \"{\\\"model\\\": \\\"kbook/chat-8b\\\", \\\"prompt\\\": \\\"q\$i\\\", \\\"max_tokens\\\": 2}\" | sed -n 's/^x-inference-pod: //p'; done" 2>/dev/null |
    tr -d '\r' | sed 's/-[a-z0-9]\{1,10\}-[a-z0-9]\{5\}$//' | sort | uniq -c
}
