#!/usr/bin/env bash
# Build the second CKNE simulator on the two clusters of the `multi` profile:
# connect them, give kbook Multus and Istio (with the Inference Extension and
# a tracing provider), then nineteen namespaces with their apps and faults,
# and two exam contexts. A second run starts every question over; the
# clusters, Multus, and Istio stay.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
# The plugin installer from Chapter 51 (it caches the tarball in its own .state).
# shellcheck source=/dev/null
source "${here}/../../../chapters/51-multus/lab/common.sh"

rm -f "${STATE}/start"
cluster_require "$LAB_PROFILE"
require_clusters
mkdir -p "$STATE"

# --- what an earlier attempt left ----------------------------------------
lab_delete_contexts "$CTX_A" "$CTX_B"
info "removing the exam's namespaces from both clusters (if present)"
k1 delete namespace "${ALL_NS[@]}" --ignore-not-found --wait=true --timeout=600s >/dev/null &
k2 delete namespace "${ALL_NS[@]}" --ignore-not-found --wait=true --timeout=600s >/dev/null &
wait
if k1 get namespace istio-system >/dev/null 2>&1; then
  # Mesh-wide settings a candidate may have made; the exam itself makes none.
  k1 -n istio-system delete peerauthentications.security.istio.io,authorizationpolicies.security.istio.io,requestauthentications.security.istio.io,telemetries.telemetry.istio.io,destinationrules.networking.istio.io \
    --all --ignore-not-found >/dev/null 2>&1 || true
fi
# The profile installs no clusterwide policies, and neither does the exam.
k1 delete ciliumclusterwidenetworkpolicies.cilium.io --all --ignore-not-found >/dev/null 2>&1 || true
k2 delete ciliumclusterwidenetworkpolicies.cilium.io --all --ignore-not-found >/dev/null 2>&1 || true
restore_corefile
save_corefile

# --- the clusters --------------------------------------------------------
cilium_exam
connect_mesh
install_multus
install_istio
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE" "$JAEGER_IMAGE" "$LLMD_SIM_IMAGE" "$LLMD_EPP_IMAGE"
CLUSTER_NAME="$CLUSTER2_NAME" kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE"
lab_course_reset "$COURSE" 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17

# What this attempt hides: the answers of Questions 15 to 17.
caller="$(pick quotes news)"
calls="$(pick 3 4 5)"
desks=(desk-a desk-b desk-c)
busiest="$(pick "${desks[@]}")"
failing="$(pick "${desks[@]}")"
while [[ "$failing" == "$busiest" ]]; do failing="$(pick "${desks[@]}")"; done
code="$(pick 500 502 504)"
visitor="$(pick backup cron sync)"
port="$(pick 5432 6379 9200)"
echo "$caller" >"${STATE}/q15-caller"
echo "$calls" >"${STATE}/q15-calls"
echo "$busiest" >"${STATE}/q16-busiest"
echo "$failing" >"${STATE}/q16-failing"
echo "$code" >"${STATE}/q16-status"
echo "${OPS}/${visitor}" >"${STATE}/q17-visitor"
echo "$port" >"${STATE}/q17-port"

# The exam contexts: the same clusters and users as the kind contexts.
for pair in "${CTX_A}=${C1}" "${CTX_B}=${C2}"; do
  cluster="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"${pair#*=}\")].context.cluster}")"
  user="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"${pair#*=}\")].context.user}")"
  kubectl config set-context "${pair%=*}" --cluster="$cluster" --user="$user" >/dev/null
done

for ns in "${NS1[@]}"; do k1 create namespace "$ns" >/dev/null; done
for ns in "${NS2[@]}"; do k2 create namespace "$ns" >/dev/null; done
info "namespaces created: ${#NS1[@]} in ${N1}, ${#NS2[@]} in ${N2}"
for ns in "${MESH_NS[@]}"; do k1 label namespace "$ns" istio-injection=enabled >/dev/null; done

# --- what the apps are made of -------------------------------------------
# app <name> <replicas> [<service account>] [<app label>]: an agnhost Deployment on port 8080
app() {
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: $2
  selector:
    matchLabels: {app: ${4:-$1}}
  template:
    metadata:
      labels: {app: ${4:-$1}}
    spec:
      terminationGracePeriodSeconds: 0
      serviceAccountName: ${3:-default}
      containers:
        - name: main
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          ports: [{name: http, containerPort: 8080}]
YAML
}
# service <name> [<selector>] [<port name>] [<annotations>]: port 80 to 8080
service() {
  cat <<YAML
---
apiVersion: v1
kind: Service
metadata:
  name: $1
  annotations: {${4:-}}
spec:
  selector: {${2:-app: $1}}
  ports:
    - {name: ${3:-http}, port: 80, targetPort: 8080}
YAML
}
# shell <name> [<service account>] [<script>]: a netshoot Deployment, container
# shell; it sleeps, or runs the script (no double quotes or backslashes in it)
shell() {
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: 1
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {app: $1}
    spec:
      terminationGracePeriodSeconds: 0
      serviceAccountName: ${2:-default}
      containers:
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sh", "-c", "${3:-sleep infinity}"]
YAML
}
account() { printf -- '---\napiVersion: v1\nkind: ServiceAccount\nmetadata: {name: %s}\n' "$1"; }
# two_ports <name> [<service account>]: one Pod that answers on 8080 and on 9090, and its Service
two_ports() {
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: 1
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {app: $1}
    spec:
      terminationGracePeriodSeconds: 0
      serviceAccountName: ${2:-default}
      containers:
        - name: main
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          ports: [{name: http, containerPort: 8080}]
        - name: second
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=9090", "--udp-port=8082"]
          ports: [{name: http-admin, containerPort: 9090}]
---
apiVersion: v1
kind: Service
metadata:
  name: $1
spec:
  selector: {app: $1}
  ports:
    - {name: http, port: 80, targetPort: 8080}
    - {name: http-admin, port: 9090, targetPort: 9090}
YAML
}
# settle <context> <namespace>...: wait until the Deployments there are available.
# The exam starts in steps. On a small machine, fifty Pods that start at once
# starve each other, and the proxies of Istio's Gateways are restarted by
# their own startup probes.
settle() {
  local c=$1 ns
  shift
  for ns in "$@"; do
    [[ -n "$(kc "$c" -n "$ns" get deployments -o name 2>/dev/null)" ]] || continue
    kc "$c" -n "$ns" wait --for=condition=Available deployment --all --timeout=900s >/dev/null
  done
}

# --- the two Gateways first: their proxies start best on a quiet machine --
k1 -n "$EDGE" apply -f - >/dev/null <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: front
  annotations: {networking.istio.io/service-type: ClusterIP}
spec:
  gatewayClassName: istio
  listeners:
    - name: http
      port: 80
      protocol: HTTP
      allowedRoutes:
        namespaces: {from: All}
YAML
k1 -n "$LLM" apply -f - >/dev/null <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: llm-gw
  annotations: {networking.istio.io/service-type: ClusterIP}
spec:
  gatewayClassName: istio
  listeners: [{name: http, port: 80, protocol: HTTP}]
YAML
info "waiting for the Gateways front and llm-gw"
k1 -n "$EDGE" wait --for=condition=Programmed gateway/front --timeout=900s >/dev/null
k1 -n "$EDGE" rollout status deployment/front-istio --timeout=900s >/dev/null
k1 -n "$LLM" wait --for=condition=Programmed gateway/llm-gw --timeout=900s >/dev/null
k1 -n "$LLM" rollout status deployment/llm-gw-istio --timeout=900s >/dev/null

# --- c2-core in both clusters (Questions 1 and 4): probe, and echo behind its Service
info "starting the apps, a few Namespaces at a time"
core() { shell probe; app echo 1; service echo; }
core | k1 -n "$CORE" apply -f - >/dev/null
core | k2 -n "$CORE" apply -f - >/dev/null

# --- Question 2: a secondary network with two addresses for three Pods ----
k1 -n "$PLANT" apply -f - >/dev/null <<YAML
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: meters
spec:
  config: '{"cniVersion": "1.0.0", "name": "meters", "type": "macvlan", "master": "eth0", "mode": "bridge", "ipam": {"type": "host-local", "subnet": "192.168.80.0/24", "rangeStart": "${METERS_FIRST}", "rangeEnd": "192.168.80.11"}}'
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: meter
spec:
  replicas: 3
  selector:
    matchLabels: {app: meter}
  template:
    metadata:
      labels: {app: meter}
      annotations: {k8s.v1.cni.cncf.io/networks: meters}
    spec:
      terminationGracePeriodSeconds: 0
      # host-local keeps its books per node, so all three share one node's range.
      nodeSelector: {kubernetes.io/hostname: ${N1}-worker}
      containers:
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
YAML

# --- Question 3: uploader's own firewall rules (kbook2) ------------------
k2 -n "$STORE" apply -f - >/dev/null <<YAML
$(two_ports store)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: uploader
spec:
  replicas: 1
  selector:
    matchLabels: {app: uploader}
  template:
    metadata:
      labels: {app: uploader}
    spec:
      terminationGracePeriodSeconds: 0
      initContainers:
        - name: harden
          image: ${NETSHOOT_IMAGE}
          command:
            - sh
            - -c
            - |
              iptables -A OUTPUT -p tcp --dport 8080 -j REJECT --reject-with tcp-reset
              iptables -A OUTPUT -p tcp --dport 9090 -j REJECT --reject-with tcp-reset
          securityContext:
            capabilities: {add: ["NET_ADMIN"]}
      containers:
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
YAML

# --- Question 5: members that wait for each other's names (kbook2) -------
k2 -n "$QUORUM" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Service
metadata:
  name: quorum
spec:
  clusterIP: None
  selector: {app: quorum}
  ports:
    - {name: peer, port: 7000}
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: quorum
spec:
  serviceName: quorum
  replicas: 3
  podManagementPolicy: Parallel
  selector:
    matchLabels: {app: quorum}
  template:
    metadata:
      labels: {app: quorum}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: member
          image: ${NETSHOOT_IMAGE}
          # A member opens its port when it has found the names of all three.
          command:
            - sh
            - -c
            - |
              until getent hosts quorum-0.quorum >/dev/null && getent hosts quorum-1.quorum >/dev/null && getent hosts quorum-2.quorum >/dev/null; do
                echo "waiting for quorum-0.quorum, quorum-1.quorum, and quorum-2.quorum"
                sleep 5
              done
              echo "found all three members; serving on port 7000"
              exec socat -u TCP-LISTEN:7000,fork,reuseaddr OPEN:/dev/null
          ports: [{name: peer, containerPort: 7000}]
          readinessProbe:
            tcpSocket: {port: peer}
            periodSeconds: 5
YAML
settle "$C1" "$CORE"
settle "$C2" "$CORE" "$STORE"

# --- Questions 6 and 14: the shop for the Gateway front, and the archive behind it
k1 -n "$WEB" apply -f - >/dev/null <<YAML
$(app site 1)
$(service site)
$(app api 1)
$(service api)
YAML
ca="$(mktemp -d)"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj "/CN=c2 archive CA" \
  -keyout "${ca}/ca.key" -out "${ca}/ca.crt" 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=archive" \
  -keyout "${ca}/tls.key" -out "${ca}/tls.csr" 2>/dev/null
openssl x509 -req -in "${ca}/tls.csr" -CA "${ca}/ca.crt" -CAkey "${ca}/ca.key" -CAcreateserial -days 30 \
  -extfile <(printf 'subjectAltName=DNS:archive.c2.internal') -out "${ca}/tls.crt" 2>/dev/null
k1 -n "$ARCHIVE" create secret tls archive-tls --cert="${ca}/tls.crt" --key="${ca}/tls.key" >/dev/null
k1 -n "$ARCHIVE" create configmap archive-ca --from-file=ca.crt="${ca}/ca.crt" >/dev/null
rm -rf "$ca"
k1 -n "$ARCHIVE" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: archive
spec:
  replicas: 1
  selector:
    matchLabels: {app: archive}
  template:
    metadata:
      labels: {app: archive}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: main
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8443", "--tls-cert-file=/certs/tls.crt", "--tls-private-key-file=/certs/tls.key"]
          ports: [{name: https, containerPort: 8443}]
          volumeMounts: [{name: certs, mountPath: /certs}]
      volumes:
        - name: certs
          secret: {secretName: archive-tls}
---
apiVersion: v1
kind: Service
metadata:
  name: archive
spec:
  selector: {app: archive}
  ports:
    - {name: https, port: 443, targetPort: 8443}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: archive
spec:
  parentRefs:
    - {name: front, namespace: ${EDGE}}
  hostnames: [archive.c2.test]
  rules:
    - backendRefs:
        - {name: archive, port: 443}
YAML

# --- Question 7: Services with old names (kbook2) ------------------------
k2 -n "$LEGACY" apply -f - >/dev/null <<YAML
$(app db 1)
$(service db)
$(app cache 1)
$(service cache)
YAML

# --- Question 8: one stock for both clusters, but the port names differ ---
{ app "stock-${N1}" 1 "" stock; service stock "app: stock" http 'service.cilium.io/global: "true"'; } |
  k1 -n "$SHOP" apply -f - >/dev/null
{ app "stock-${N2}" 1 "" stock; service stock "app: stock" web 'service.cilium.io/global: "true"'; } |
  k2 -n "$SHOP" apply -f - >/dev/null

# --- Question 9: reports, only in kbook2, and not exported ---------------
{ app "reports-${N2}" 1 "" reports; service reports "app: reports"; } | k2 -n "$DATA" apply -f - >/dev/null
settle "$C1" "$WEB" "$ARCHIVE" "$SHOP"
settle "$C2" "$LEGACY" "$SHOP" "$DATA"

# --- Question 10: two pools of model servers; the pool chat is wrong -----
model_server() { # model_server <name> <replicas>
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
          readinessProbe: {httpGet: {path: /health, port: 8000}, periodSeconds: 10, timeoutSeconds: 5}
          resources: {requests: {cpu: 10m, memory: 32Mi}}
YAML
}
picker() { # picker <name> <pool>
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
subjects: [{kind: ServiceAccount, name: $1, namespace: ${LLM}}]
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
          # It asks every model server for its metrics once a second, not twenty times.
          args: ["--pool-name=$2", "--pool-namespace=${LLM}", "--config-file=/config/default-plugins.yaml",
                 "--zap-encoder=json", "--tracing=false",
                 "--refresh-metrics-interval=1s", "--metrics-staleness-threshold=10s"]
          ports:
            - {name: grpc, containerPort: 9002}
            - {name: grpc-health, containerPort: 9003}
            - {name: metrics, containerPort: 9090}
          # The picker makes a certificate before it listens: minutes, on a busy machine.
          startupProbe: {tcpSocket: {port: 9002}, periodSeconds: 5, timeoutSeconds: 3, failureThreshold: 180}
          readinessProbe: {grpc: {port: 9003, service: readiness}, periodSeconds: 10, timeoutSeconds: 5}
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
  host: $1.${LLM}.svc.cluster.local
  trafficPolicy: {tls: {mode: SIMPLE, insecureSkipVerify: true}}
YAML
}
k1 -n "$LLM" apply -f - >/dev/null <<YAML
$(model_server chat 1)
$(model_server chat-v2 1)
$(picker chat-epp chat)
$(picker chat-v2-epp chat-v2)
---
# Written for the model servers of last year: another label, another port.
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata: {name: chat}
spec:
  selector: {matchLabels: {app: chat-server}}
  targetPorts: [{number: 8080}]
  endpointPickerRef: {name: chat-epp, port: {number: 9002}, failureMode: FailClose}
---
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata: {name: chat-v2}
spec:
  selector: {matchLabels: {app: chat-v2}}
  targetPorts: [{number: 8000}]
  endpointPickerRef: {name: chat-v2-epp, port: {number: 9002}, failureMode: FailClose}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: chat}
spec:
  parentRefs: [{name: llm-gw}]
  rules:
    - matches: [{path: {type: PathPrefix, value: /v1}}]
      backendRefs: [{group: inference.networking.k8s.io, kind: InferencePool, name: chat}]
YAML
for d in chat chat-v2 chat-epp chat-v2-epp; do
  k1 -n "$LLM" rollout status "deployment/${d}" --timeout=1200s >/dev/null
done

# --- Question 11: records and its callers, all in the mesh ---------------
k1 -n "$CLINIC" apply -f - >/dev/null <<YAML
$(account records)
$(account doctor)
$(account nurse)
$(app records 1 records)
$(service records)
$(shell doctor doctor)
$(shell nurse nurse)
YAML
{ account auditor; shell auditor auditor; } | k1 -n "$AUDIT" apply -f - >/dev/null
settle "$C1" "$CLINIC" "$AUDIT"

# --- Questions 12 and 17: vault, its visitors, and one more from kbook2 ---
vault_service() {
  cat <<YAML
---
apiVersion: v1
kind: Service
metadata:
  name: vault
  annotations: {service.cilium.io/global: "true"}
spec:
  selector: {app: vault}
  ports:
    - {name: http, port: 80, targetPort: 8080}
    - {name: pg, port: 5432, targetPort: 5432}
    - {name: redis, port: 6379, targetPort: 6379}
    - {name: search, port: 9200, targetPort: 9200}
YAML
}
k1 -n "$VAULT" apply -f - >/dev/null <<YAML
$(app vault 1)
$(vault_service)
$(shell reporter)
$(shell stranger)
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: vault
spec:
  podSelector:
    matchLabels: {app: vault}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: reporter}
      ports:
        - {protocol: TCP, port: 8080}
YAML
{ vault_service; shell reporter; shell stranger; } | k2 -n "$VAULT" apply -f - >/dev/null
# All three call vault, and vault's policy refuses all three. Two ask its HTTP
# port; one knocks at another port.
job() {
  if [[ "$1" == "$visitor" ]]; then
    shell "$1" "" "while true; do nc -z -w 2 vault.${VAULT} ${port}; sleep 8; done"
  else
    shell "$1" "" "while true; do curl -s -o /dev/null -m 2 http://vault.${VAULT}/hostname; sleep 8; done"
  fi
}
{ job backup; job cron; job sync; } | k2 -n "$OPS" apply -f - >/dev/null
settle "$C1" "$VAULT"
settle "$C2" "$VAULT" "$OPS"

# --- Question 13: ledger and teller, and a rule that switches TLS off -----
k1 -n "$PAY" apply -f - >/dev/null <<YAML
$(account ledger)
$(account teller)
$(two_ports ledger ledger)
$(shell teller teller)
---
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: ledger
spec:
  host: ledger.${PAY}.svc.cluster.local
  trafficPolicy:
    tls: {mode: DISABLE}
YAML
settle "$C1" "$PAY"

# --- Question 15: a chain of services, and Jaeger ------------------------
# chain <name> <urls it calls>: app.py; it passes the trace headers on
chain() {
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: 1
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {app: $1}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: app
          image: ${NETSHOOT_IMAGE}
          command: ["python3", "/app/app.py"]
          env:
            - {name: NAME, value: $1}
            - {name: CALLS, value: "$2"}
            - {name: WORK_MS, value: "5"}
            - {name: FORWARD, value: "x-request-id,traceparent,tracestate"}
          ports: [{name: http, containerPort: 8080}]
          readinessProbe:
            tcpSocket: {port: http}
            periodSeconds: 10
            timeoutSeconds: 5
          volumeMounts: [{name: app, mountPath: /app}]
      volumes:
        - name: app
          configMap: {name: app}
$(service "$1")
YAML
}
many=""
for ((i = 0; i < calls; i++)); do many+="http://rates "; done
k1 -n "$QUOTES" create configmap app --from-file="${here}/app.py" >/dev/null
k1 -n "$QUOTES" apply -f - >/dev/null <<YAML
$(chain web "http://quotes http://news")
$(chain quotes "$([[ "$caller" == quotes ]] && echo "${many% }" || echo http://rates)")
$(chain news "$([[ "$caller" == news ]] && echo "${many% }" || echo http://rates)")
$(chain rates "")
$(shell loadgen "" "while true; do curl -s -o /dev/null -m 5 http://web/; sleep 5; done")
YAML
k1 -n "$OBS" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: jaeger
spec:
  replicas: 1
  selector:
    matchLabels: {app: jaeger}
  template:
    metadata:
      labels: {app: jaeger}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: jaeger
          image: ${JAEGER_IMAGE}
          ports:
            - {name: ui, containerPort: 16686}
            - {name: otlp-grpc, containerPort: 4317}
          readinessProbe:
            httpGet: {path: /, port: ui}
            periodSeconds: 10
            timeoutSeconds: 5
          resources: {requests: {cpu: 20m, memory: 64Mi}, limits: {memory: 512Mi}}
---
apiVersion: v1
kind: Service
metadata:
  name: jaeger
spec:
  selector: {app: jaeger}
  ports:
    - {name: ui, port: 16686, targetPort: ui}
    - {name: grpc-otlp, port: 4317, targetPort: otlp-grpc, appProtocol: grpc}
YAML
settle "$C1" "$QUOTES" "$OBS"

# --- Question 16: three desks ask fx, at three paces; one gets errors -----
desk() {
  local every=7 url="http://fx/echo?msg=ok"
  [[ "$1" != "$busiest" ]] || every=3
  [[ "$1" != "$failing" ]] || url+="&code=${code}"
  [[ "$1" != desk-c || "$every" == 3 ]] || every=11
  shell "$1" "$1" "while true; do curl -s -o /dev/null -m 3 '${url}'; sleep ${every}; done"
}
k1 -n "$FX" apply -f - >/dev/null <<YAML
$(account fx)
$(account desk-a)
$(account desk-b)
$(account desk-c)
$(app fx 1 fx)
$(service fx)
$(desk desk-a)
$(desk desk-b)
$(desk desk-c)
YAML
settle "$C1" "$FX"

# --- wait until the exam is as the questions describe it ------------------
info "waiting until the exam is as the questions describe it"
k1 -n "$EDGE" rollout status deployment/front-istio --timeout=600s >/dev/null
k1 -n "$LLM" rollout status deployment/llm-gw-istio --timeout=600s >/dev/null
# Two meters get the two addresses; the third stays without one.
two_meters() { [[ "$(k1 -n "$PLANT" get deployment meter -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" == 2 ]]; }
wait_for "two of the three meter Pods to run" 600 two_meters
quorum_runs() { [[ "$(k2 -n "$QUORUM" get pods -l app=quorum --field-selector=status.phase=Running -o name 2>/dev/null | wc -l)" -eq 3 ]]; }
wait_for "the quorum Pods to run" 600 quorum_runs
archive_refuses() { [[ "$(front archive.c2.test /hostname)" == *"HTTPS server"* ]]; }
wait_for "the Gateway front to reach archive (in plain text, which archive refuses)" 300 archive_refuses
stock_answers() { [[ "$(seen "$C1" "http://stock.${SHOP}/hostname" 3)" == "stock-${N1}" && "$(seen "$C2" "http://stock.${SHOP}/hostname" 3)" == "stock-${N2}" ]]; }
wait_for "stock to answer in both clusters" 300 stock_answers
vault_guarded() {
  [[ "$(body "$C1" "$VAULT" reporter http://vault/hostname)" == vault-* && "$(status "$C1" "$VAULT" stranger http://vault/hostname)" == 000 ]]
}
wait_for "vault to answer its own cluster's reporter only" 300 vault_guarded
mesh_answers() {
  [[ "$(body "$C1" "$PAY" teller http://ledger/hostname)" == ledger-* && "$(body "$C1" "$CLINIC" doctor "http://records.${CLINIC}/hostname")" == records-* ]]
}
wait_for "the sidecars of c2-pay and c2-clinic to pass requests" 300 mesh_answers

# Question 1: the address on the ticket belongs to one of the four Pods of c2-core.
pick_address() {
  local all
  all="$({ k1 -n "$CORE" get pods -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}'
    k2 -n "$CORE" get pods -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}'; } 2>/dev/null | grep -E '^[0-9.]+$' || true)"
  [[ "$(wc -l <<<"$all")" -eq 4 ]] || return 1
  # shellcheck disable=SC2086 # one word per address
  pick $all
}
address="$(pick_address)" || die "the four Pods of c2-core (probe and echo in each cluster) have no addresses yet; run setup again"
k1 -n "$CORE" create configmap ticket --from-literal=address="$address" \
  --from-literal=note="Seen in the firewall's log. Whose address is it?" >/dev/null

date +%s >"${STATE}/start"       # the clock starts when setup ends
info "Exam ready. You have ${EXAM_MINUTES} minutes; the pass mark is ${EXAM_PASS_PERCENT}%."
info "Questions: mock-exams/ckne2/ckne2.md. Score with: make mock-score EXAM=ckne2"
