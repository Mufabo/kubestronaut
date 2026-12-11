#!/usr/bin/env bash
# Build the Part IX simulator on the cilium-kpr cluster: Cilium without
# encryption, Istio (sidecars) and cert-manager, the exam CA, an address pool
# with L2 announcements, three containers outside the cluster, nine
# namespaces with their apps and faults, the tokens for Question 8, and one
# exam context.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

rm -f "${STATE}/start"
require_cmd helm openssl python3
cluster_require "$LAB_PROFILE"
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
remove_cluster_objects
if encryption_on; then encryption_off; fi
install_istio
install_cert_manager
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE"
for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done
kubectl label namespace p9-ops team=operations >/dev/null
kubectl label namespace p9-dev p9-guest trust=low >/dev/null
kubectl label namespace p9-hr istio-injection=enabled >/dev/null
lab_course_reset "$COURSE" 1 2 3 4 5 6 7 8
make_tokens "${COURSE}/8"

# The exam context: the same cluster and user as kind-kbook.
cluster="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"kind-${CLUSTER_NAME}\")].context.cluster}")"
user="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"kind-${CLUSTER_NAME}\")].context.user}")"
kubectl config set-context "$CTX" --cluster="$cluster" --user="$user" >/dev/null

# The exam CA. cert-manager's webhook can answer a few seconds after its Pod
# is Ready, so the first apply is retried.
exam_ca() {
  kubectl apply -f - <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: p9-bootstrap
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: p9-ca
  namespace: ${CM_NS}
spec:
  isCA: true
  commonName: Part IX Exam CA
  secretName: p9-ca
  duration: 87600h
  privateKey:
    algorithm: ECDSA
    size: 256
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p9-bootstrap
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: p9-ca
spec:
  ca:
    secretName: p9-ca
YAML
}
wait_for "cert-manager's webhook to accept the exam CA" 120 exam_ca
kubectl wait --for=condition=Ready clusterissuer/p9-ca --timeout=120s >/dev/null

kubectl apply -f - >/dev/null <<YAML
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: p9-pool
spec:
  blocks:
    - cidr: ${POOL_CIDR}
  serviceSelector:
    matchLabels:
      io.kubernetes.service.namespace: p9-store
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: p9-l2
spec:
  serviceSelector:
    matchLabels:
      io.kubernetes.service.namespace: p9-store
  interfaces: ["^eth0$"]
  loadBalancerIPs: true
YAML

# Outside the cluster: the partner, the stand-in metadata service, and a client
# that trusts the exam CA.
docker run -d --name "$PARTNER" --label kubestronaut.io/lab=outside --network kind --ip "$PARTNER_IP" \
  "$AGNHOST_IMAGE" netexec --http-port=8080 >/dev/null
docker run -d --name "$METADATA" --label kubestronaut.io/lab=outside --network kind --ip "$METADATA_IP" \
  "$AGNHOST_IMAGE" netexec --http-port=80 >/dev/null
docker run -d --name "$CLIENT" --label kubestronaut.io/lab=outside --network kind "$NETSHOOT_IMAGE" sleep infinity >/dev/null
kubectl -n "$CM_NS" get secret p9-ca -o jsonpath='{.data.ca\.crt}' | base64 -d |
  docker exec -i "$CLIENT" sh -c 'cat > /tmp/ca.crt'

# server <name> [service account]: an agnhost Deployment (port 8080) with a shell
# container, and its Service (port 80 to 8080).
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
      ${2:+serviceAccountName: $2}
      terminationGracePeriodSeconds: 0
      containers:
        - name: $1
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          ports: [{name: http, containerPort: 8080}]
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
---
apiVersion: v1
kind: Service
metadata: {name: $1}
spec:
  selector: {app: $1}
  ports: [{name: http, port: 80, targetPort: 8080}]
YAML
}
# shell <name> [service account]: a netshoot Deployment whose container is called shell.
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
      ${2:+serviceAccountName: $2}
      terminationGracePeriodSeconds: 0
      containers:
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
YAML
}
sa() { printf -- '---\napiVersion: v1\nkind: ServiceAccount\nmetadata: {name: %s}\n' "$1"; }

# Question 1: three tiers, no policies yet.
{ shell web; server api; server db; } | kubectl -n p9-shop apply -f - >/dev/null
# Question 2: ledger, and a policy that should let p9-ops' monitor in.
{
  server ledger
  cat <<'YAML'
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ledger-ingress
spec:
  podSelector:
    matchLabels:
      app: ledger
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              team: ops
          podSelector:
            matchLabels:
              app: monitor
      ports:
        - port: 80
          protocol: TCP
YAML
} | kubectl -n p9-pay apply -f - >/dev/null
{ shell monitor; shell backup; } | kubectl -n p9-ops apply -f - >/dev/null
# Questions 1, 2, 4, 6, 8: callers in low-trust namespaces.
shell tester | kubectl -n p9-dev apply -f - >/dev/null
shell guest | kubectl -n p9-guest apply -f - >/dev/null
# Question 3: the catalog and two callers.
{ server catalog; shell frontend; shell scraper; } | kubectl -n p9-web apply -f - >/dev/null
# Question 6: the bank's Pods start before the namespace asks for sidecars.
{ shell teller; server ledger; } | kubectl -n p9-bank apply -f - >/dev/null
kubectl -n p9-bank rollout status deployment --timeout=300s >/dev/null
kubectl label namespace p9-bank istio-injection=enabled >/dev/null
# Question 7: the store, behind a Gateway with plain HTTP only.
{
  server web
  cat <<'YAML'
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: store
spec:
  gatewayClassName: cilium
  listeners:
    - name: http
      protocol: HTTP
      port: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: store
spec:
  parentRefs:
    - name: store
  hostnames: ["store.p9.test"]
  rules:
    - backendRefs:
        - name: web
          port: 80
YAML
} | kubectl -n p9-store apply -f - >/dev/null
# Question 8: payroll and its callers, in the mesh from the start.
{ sa payroll; sa portal; sa intern; server payroll payroll; shell portal portal; shell intern intern; } |
  kubectl -n p9-hr apply -f - >/dev/null

for ns in "${NAMESPACES[@]}"; do
  kubectl -n "$ns" rollout status deployment --timeout=300s >/dev/null
done
store_addr() { [[ -n "$(kubectl -n p9-store get gateway store -o jsonpath='{.status.addresses[0].value}' 2>/dev/null)" ]]; }
wait_for "the Gateway store to get an address" 180 store_addr
store_answers() {
  local addr
  addr="$(kubectl -n p9-store get gateway store -o jsonpath='{.status.addresses[0].value}')"
  docker exec "$CLIENT" curl -sf -m 3 -H 'Host: store.p9.test' "http://${addr}/hostname" >/dev/null 2>&1
}
wait_for "the store to answer over HTTP" 180 store_answers
payroll_answers() { [[ "$(status p9-hr/portal http://payroll.p9-hr/hostname)" == 200 ]]; }
wait_for "payroll to answer in the mesh" 180 payroll_answers

mkdir -p "$STATE"
date +%s >"${STATE}/start"
info "Exam ready: 8 questions, ${EXAM_MINUTES} minutes. Questions: mock-exams/part9/part9.md"
info "Score with: make mock-score EXAM=part9"
