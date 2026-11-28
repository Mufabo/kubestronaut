#!/usr/bin/env bash
# Chapter 60 lab: apps that call partners outside the cluster.
#   ch60-partner  a test server at 172.18.60.100 (answers /clientip with the
#                 address it sees); ch60-monitor  the same at 172.18.60.101
#   kbook-worker2 carries the extra address 172.18.60.50 on eth0, reserved as
#                 the egress address the partner allows
#   ch60-egress   billing (two Pods, on kbook-control-plane and kbook-worker)
#                 and reports (one Pod, on kbook-worker): netshoot clients
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

cluster_require "$LAB_PROFILE"
undo_cluster_changes
lab_teardown_ns "$LAB_NS"
lab_create_ns "$LAB_NS"
lab_course_reset "$LAB_ANSWERS" .

docker run -d --name "$PARTNER" --label kubestronaut.io/lab=outside --network kind --ip "$PARTNER_IP" \
  "$AGNHOST_IMAGE" netexec --http-port=8080 >/dev/null
docker run -d --name "$MONITOR" --label kubestronaut.io/lab=outside --network kind --ip "$MONITOR_IP" \
  "$AGNHOST_IMAGE" netexec --http-port=8080 >/dev/null
node_exec "$GW_NODE" ip address add "${EGRESS_IP}/16" dev eth0

kubectl -n "$LAB_NS" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: billing
spec:
  replicas: 2
  selector:
    matchLabels: {app: billing}
  template:
    metadata:
      labels: {app: billing}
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
            matchLabels: {app: billing}
      containers:
        - name: billing
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: reports
spec:
  replicas: 1
  selector:
    matchLabels: {app: reports}
  template:
    metadata:
      labels: {app: reports}
    spec:
      terminationGracePeriodSeconds: 0
      nodeSelector: {kubernetes.io/hostname: ${CLUSTER_NAME}-worker}
      containers:
        - name: reports
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
YAML
kubectl -n "$LAB_NS" rollout status deployment/billing --timeout=180s >/dev/null
kubectl -n "$LAB_NS" rollout status deployment/reports --timeout=180s >/dev/null
info "Lab ready. Ask the partner what it sees: kubectl -n ${LAB_NS} exec <pod> -- curl -s http://${PARTNER_IP}:8080/clientip"
