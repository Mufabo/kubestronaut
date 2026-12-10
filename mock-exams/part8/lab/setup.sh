#!/usr/bin/env bash
# Build the Part VIII simulator on the cilium-kpr cluster: an FRR router, a
# client behind it, and a bank server outside the cluster; an extra address
# on kbook-worker2; Istio with the Gateway API Inference Extension; five
# namespaces with their apps and faults; and one exam context.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

rm -f "${STATE}/start"
cluster_require "$LAB_PROFILE"
install_stack
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
remove_cluster_objects
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE" "$LLMD_SIM_IMAGE" "$LLMD_EPP_IMAGE"
for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done
kubectl label namespace p8-mesh istio-injection=enabled >/dev/null
lab_course_reset "$COURSE" 1 2 3 4 5 6 7 8

# The exam context: the same cluster and user as kind-kbook.
cluster="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"kind-${CLUSTER_NAME}\")].context.cluster}")"
user="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"kind-${CLUSTER_NAME}\")].context.user}")"
kubectl config set-context "$CTX" --cluster="$cluster" --user="$user" >/dev/null

# Question 1: the router (FRR, AS 65000), which accepts sessions from AS 65080,
# and a client whose route for 10.80.0.0/24 points at it.
conf="$(mktemp -d)"
trap 'rm -rf "$conf"' EXIT
cat > "${conf}/daemons" <<'EOF'
bgpd=yes
vtysh_enable=yes
zebra_options="  -A 127.0.0.1 -s 90000000"
bgpd_options="   -A 127.0.0.1"
EOF
cat > "${conf}/frr.conf" <<EOF
frr defaults traditional
hostname p8-router
log stdout
!
router bgp 65000
 bgp router-id ${ROUTER_IP}
 no bgp ebgp-requires-policy
 neighbor CLUSTER peer-group
 neighbor CLUSTER remote-as 65080
 bgp listen range 172.18.0.0/16 peer-group CLUSTER
 !
 address-family ipv4 unicast
  maximum-paths 8
 exit-address-family
!
EOF
: > "${conf}/vtysh.conf"
docker create --name "$ROUTER" --label kubestronaut.io/lab=outside --network kind --ip "$ROUTER_IP" \
  --privileged --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.conf.all.send_redirects=0 \
  "$FRR_IMAGE" >/dev/null
docker cp "${conf}/." "${ROUTER}:/etc/frr/" >/dev/null
docker start "$ROUTER" >/dev/null
bgp_up() { [[ "$(router 'show bgp summary')" == *"No BGP neighbors"* || "$(router 'show bgp summary')" == *"Neighbor"* ]]; }
wait_for "the router's BGP daemon" 60 bgp_up
docker run -d --name "$CLIENT" --label kubestronaut.io/lab=outside --network kind --ip "$CLIENT_IP" \
  --cap-add NET_ADMIN "$NETSHOOT_IMAGE" sleep infinity >/dev/null
docker exec "$CLIENT" ip route add 10.80.0.0/24 via "$ROUTER_IP"
# Question 3: the bank (answers /clientip with the address it sees), and the
# address the bank allows, on kbook-worker2.
docker run -d --name "$BANK" --label kubestronaut.io/lab=outside --network kind --ip "$BANK_IP" \
  "$AGNHOST_IMAGE" netexec --http-port=8080 >/dev/null
node_exec "$GW_NODE" ip address add "${EGRESS_IP}/16" dev eth0

app() {  # app <name> <replicas> [labels]: an agnhost Deployment on port 8080
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: $2
  selector:
    matchLabels: {${3:-app: $1}}
  template:
    metadata:
      labels: {${3:-app: $1}}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: main
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          ports: [{name: http, containerPort: 8080}]
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
YAML
}
service() {  # service <name> [selector]
  cat <<YAML
---
apiVersion: v1
kind: Service
metadata:
  name: $1
spec:
  selector: {${2:-app: $1}}
  ports:
    - {name: http, port: 80, targetPort: 8080}
YAML
}
client() {  # client [name]: a netshoot Deployment
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${1:-client}
spec:
  replicas: 1
  selector:
    matchLabels: {app: ${1:-client}}
  template:
    metadata:
      labels: {app: ${1:-client}}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: main
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
YAML
}

# Questions 1 and 2
kubectl -n p8-edge apply -f - >/dev/null <<YAML
$(app shop 2)
YAML
kubectl -n p8-lan apply -f - >/dev/null <<YAML
$(app kiosk 1)
YAML
# Question 3: two payments Pods away from kbook-worker2, and a policy with two faults
kubectl -n p8-pay apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: payments
spec:
  replicas: 2
  selector:
    matchLabels: {app: payments}
  template:
    metadata:
      labels: {app: payments}
    spec:
      terminationGracePeriodSeconds: 0
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - {key: kubernetes.io/hostname, operator: NotIn, values: [${GW_NODE}]}
      tolerations:
        - {key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: DoNotSchedule
          labelSelector:
            matchLabels: {app: payments}
      containers:
        - name: main
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
YAML
kubectl apply -f - >/dev/null <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumEgressGatewayPolicy
metadata:
  name: payments-egress
spec:
  selectors:
    - podSelector:
        matchLabels:
          app: payment
          io.kubernetes.pod.namespace: p8-pay
  destinationCIDRs: ["172.18.80.100/32"]
  egressGateway:
    nodeSelector:
      matchLabels:
        egress-gateway: "true"
    egressIP: 172.18.80.50
YAML
# Questions 4 to 6: a namespace in the mesh; orders has opted out of the sidecar
broken="command: [\"socat\", \"TCP-LISTEN:8080,fork,reuseaddr\", \"SYSTEM:printf 'HTTP/1.1 503 Service Unavailable\\\\r\\\\nContent-Length: 4\\\\r\\\\nConnection: close\\\\r\\\\n\\\\r\\\\nbad\\\\n'\"]"
kubectl -n p8-mesh apply -f - >/dev/null <<YAML
$(app web-v1 1 "app: web, version: v1")
$(app web-v2 1 "app: web, version: v2")
$(service web)
$(app flaky-good 1 "app: flaky, health: good")
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: flaky-bad
spec:
  replicas: 1
  selector:
    matchLabels: {app: flaky, health: bad}
  template:
    metadata:
      labels: {app: flaky, health: bad}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: main
          image: ${NETSHOOT_IMAGE}
          ${broken}
$(service flaky)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: orders
spec:
  replicas: 1
  selector:
    matchLabels: {app: orders}
  template:
    metadata:
      labels: {app: orders}
      annotations:
        sidecar.istio.io/inject: "false"
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: main
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
$(service orders)
$(client)
YAML

# Questions 7 and 8: simulated model servers and their endpoint pickers. The
# pool chat does not exist yet; the pool chat-v2 points at the wrong port.
model_server() {  # model_server <name> <replicas>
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
picker() {  # picker <name> <pool>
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
subjects: [{kind: ServiceAccount, name: $1, namespace: p8-llm}]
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
  replicas: 1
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
          args: ["--pool-name=$2", "--pool-namespace=p8-llm", "--config-file=/config/default-plugins.yaml",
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
  host: $1.p8-llm.svc.cluster.local
  trafficPolicy: {tls: {mode: SIMPLE, insecureSkipVerify: true}}
YAML
}
kubectl -n p8-llm apply -f - >/dev/null <<YAML
$(model_server chat 2)
$(model_server chat-v2 1)
$(picker chat-epp chat)
$(picker chat-v2-epp chat-v2)
---
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata: {name: chat-v2}
spec:
  selector: {matchLabels: {app: chat-v2}}
  targetPorts: [{number: 8000}]
  endpointPickerRef: {name: chat-v2-epp, port: {number: 9003}, failureMode: FailClose}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: llm-gw
  annotations: {networking.istio.io/service-type: ClusterIP}
spec:
  gatewayClassName: istio
  listeners: [{name: http, port: 80, protocol: HTTP}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: chat-v2}
spec:
  parentRefs: [{name: llm-gw}]
  rules:
    - matches: [{path: {type: PathPrefix, value: /v1}, headers: [{name: x-model-version, value: v2}]}]
      backendRefs: [{group: inference.networking.k8s.io, kind: InferencePool, name: chat-v2}]
$(client)
YAML

for d in p8-edge/shop p8-lan/kiosk p8-pay/payments p8-mesh/web-v1 p8-mesh/web-v2 p8-mesh/flaky-good \
  p8-mesh/flaky-bad p8-mesh/orders p8-mesh/client p8-llm/chat p8-llm/chat-v2 p8-llm/chat-v2-epp p8-llm/client; do
  kubectl -n "${d%/*}" rollout status "deployment/${d#*/}" --timeout=300s >/dev/null
done
# chat-epp stays not Ready until its InferencePool chat exists (question 7).
kubectl -n p8-llm wait --for=condition=Programmed gateway/llm-gw --timeout=300s >/dev/null
kubectl -n p8-llm rollout status deployment/llm-gw-istio --timeout=300s >/dev/null

date +%s > "${STATE}/start"       # the clock starts when setup ends
info "Exam ready. You have ${EXAM_MINUTES} minutes; the pass mark is ${EXAM_PASS_PERCENT}%."
info "Questions: mock-exams/part8/part8.md. Score with: make mock-score EXAM=part8"
