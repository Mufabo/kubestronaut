#!/usr/bin/env bash
# Chapter 64 lab: a shop with no network policies yet, and one broken policy.
#   ch64-shop: web and api (agnhost on port 8080) and db (agnhost on 5432),
#     each with a netshoot container named shell; their Services listen on 80.
#     stranger: a netshoot Deployment. api-reports: a policy with two faults.
#   ch64-ops: monitor, intruder, and reports (netshoot); ch64-dev: monitor.
#   ch64-partner (172.18.64.10) and ch64-other (172.18.64.20): test servers on
#   port 8080, outside the cluster on the kind network.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

cluster_require "$LAB_PROFILE"
docker rm -f "${OUTSIDE[@]}" >/dev/null 2>&1 || true
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE"
for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done

server() {  # server <name> <port>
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
        - name: main
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=$2"]
          ports: [{name: http, containerPort: $2}]
          readinessProbe: {httpGet: {path: /, port: http}, periodSeconds: 2}
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
---
apiVersion: v1
kind: Service
metadata: {name: $1}
spec:
  selector: {app: $1}
  ports: [{port: 80, targetPort: http}]
YAML
}
shell() {  # shell <name>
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
          command: ["sleep", "infinity"]
YAML
}
kubectl -n ch64-shop apply -f - >/dev/null <<YAML
$(server web 8080)
$(server api 8080)
$(server db 5432)
$(shell stranger)
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: api-reports
spec:
  podSelector:
    matchLabels: {app: api}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {name: ch64-ops}
          podSelector:
            matchLabels: {app: reports}
      ports:
        - {protocol: TCP, port: 80}
YAML
kubectl -n ch64-ops apply -f - >/dev/null <<YAML
$(shell monitor)
$(shell intruder)
$(shell reports)
YAML
kubectl -n ch64-dev apply -f - >/dev/null <<YAML
$(shell monitor)
YAML
docker run -d --name ch64-partner --label kubestronaut.io/lab=outside --network kind --ip "$PARTNER_IP" \
  "$AGNHOST_IMAGE" netexec --http-port=8080 >/dev/null
docker run -d --name ch64-other --label kubestronaut.io/lab=outside --network kind --ip "$OTHER_IP" \
  "$AGNHOST_IMAGE" netexec --http-port=8080 >/dev/null
for ns in "${NAMESPACES[@]}"; do
  kubectl -n "$ns" wait --for=condition=Available deployment --all --timeout=300s >/dev/null
done
info "Lab ready: ch64-shop has no network policies except api-reports."
