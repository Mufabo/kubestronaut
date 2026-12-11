#!/usr/bin/env bash
# Chapter 68 lab: a mesh namespace with no authorization yet, a broken
# AuthorizationPolicy, a token issuer's keys and tokens, and a Cilium policy
# without authentication (see common.sh for what runs where).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

require_cmd helm openssl python3
cluster_require "$LAB_PROFILE"
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
mutual_auth_on
install_istio
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE"
lab_course_reset "$LAB_ANSWERS" .
make_tokens "$LAB_ANSWERS"
for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done
kubectl label namespace "$SHOP" "$DEV" istio-injection=enabled >/dev/null

workload() {  # workload <name> server|client: a ServiceAccount and a Deployment, and for a server a Service (80 -> 8080)
  local name=$1 kind=$2
  cat <<YAML
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: ${name}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: ${name}}
spec:
  replicas: 1
  selector: {matchLabels: {app: ${name}}}
  template:
    metadata: {labels: {app: ${name}}}
    spec:
      serviceAccountName: ${name}
      terminationGracePeriodSeconds: 0
      containers:
        - name: ${name}
YAML
  if [[ "$kind" == server ]]; then
    cat <<YAML
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          ports: [{containerPort: 8080}]
---
apiVersion: v1
kind: Service
metadata: {name: ${name}}
spec:
  selector: {app: ${name}}
  ports: [{name: http, port: 80, targetPort: 8080}]
YAML
  else
    cat <<YAML
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
YAML
  fi
}
{
  for s in api orders reports catalog; do workload "$s" server; done
  for c in web checkout; do workload "$c" client; done
} | kubectl -n "$SHOP" apply -f - >/dev/null
workload tester client | kubectl -n "$DEV" apply -f - >/dev/null
workload outsider client | kubectl -n "$LEGACY" apply -f - >/dev/null

# Someone wrote orders' policy with the Service's port.
orders_policy() {
  kubectl -n "$SHOP" apply -f - >/dev/null <<YAML
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: orders
spec:
  selector:
    matchLabels:
      app: orders
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/${SHOP}/sa/checkout"]
      to:
        - operation:
            methods: ["POST"]
            ports: ["80"]
YAML
}
# Istio's validating webhook can be out of reach for a moment after the Cilium
# agents restart, so the apply is retried until istiod answers.
wait_for "istiod's webhook to accept the AuthorizationPolicy" 180 orders_policy

# Bare Pods need the namespace's default ServiceAccount, which a controller
# creates a moment after the namespace.
wait_for "the default ServiceAccount in ${VAULT}" 60 kubectl -n "$VAULT" get serviceaccount default
kubectl -n "$VAULT" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: vault, labels: {app: vault}}
spec:
  nodeName: ${W2}
  terminationGracePeriodSeconds: 0
  containers:
    - name: vault
      image: ${AGNHOST_IMAGE}
      args: ["netexec", "--http-port=8080"]
---
apiVersion: v1
kind: Pod
metadata: {name: teller, labels: {app: teller}}
spec:
  nodeName: ${W1}
  terminationGracePeriodSeconds: 0
  containers:
    - name: teller
      image: ${NETSHOOT_IMAGE}
      command: ["sleep", "infinity"]
---
apiVersion: v1
kind: Pod
metadata: {name: intruder, labels: {app: intruder}}
spec:
  nodeName: ${W1}
  terminationGracePeriodSeconds: 0
  containers:
    - name: intruder
      image: ${NETSHOOT_IMAGE}
      command: ["sleep", "infinity"]
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: vault
spec:
  endpointSelector:
    matchLabels:
      app: vault
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: teller
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
YAML

for ns in "$SHOP" "$DEV" "$LEGACY"; do kubectl -n "$ns" rollout status deployment --timeout=300s >/dev/null; done
kubectl -n "$VAULT" wait --for=condition=Ready pod --all --timeout=300s >/dev/null
mesh_answers() {
  [[ "$(code "$SHOP/web" GET "http://catalog.${SHOP}/hostname")" == 200 ]] &&
    [[ "$(code "$SHOP/checkout" POST "http://orders.${SHOP}/echo?msg=ch68")" == 403 ]]
}
wait_for "the mesh to answer, with orders' policy in force" 180 mesh_answers
teller_answers() { [[ "$(pod_code teller)" == 200 ]]; }
wait_for "teller to reach vault" 120 teller_answers
info "ready: start with Task 1 (the tokens and the issuer's keys are in ${LAB_ANSWERS})"
