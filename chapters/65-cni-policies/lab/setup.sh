#!/usr/bin/env bash
# Chapter 65 lab: the shop with no Cilium policies yet, a monitor allowed to
# reach everything, and one broken policy.
#   ch65-shop: api (agnhost on 8080, Service port 80) with a netshoot container
#     named shell; web and stranger (netshoot).
#   ch65-ops: monitor (policy monitor-egress: all egress), backup, and reports
#     (policy reports-egress: misses its DNS rule); ch65-dev: tester.
#   Outside the cluster on the kind network, port 8080: ch65-partner
#   (api.partner.example), ch65-other (other.partner.example), ch65-files
#   (files.partner.example), and ch65-metadata (172.18.65.254, no name).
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
kubectl delete ciliumclusterwidenetworkpolicy block-metadata --ignore-not-found >/dev/null
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
forget_files
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE"
for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done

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
kubectl -n ch65-shop apply -f - >/dev/null <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: api}
spec:
  replicas: 1
  selector: {matchLabels: {app: api}}
  template:
    metadata: {labels: {app: api}}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: api
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          ports: [{name: http, containerPort: 8080}]
          readinessProbe: {httpGet: {path: /hostname, port: http}, periodSeconds: 2}
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
---
apiVersion: v1
kind: Service
metadata: {name: api}
spec:
  selector: {app: api}
  ports: [{port: 80, targetPort: http}]
$(shell web)
$(shell stranger)
YAML
kubectl -n ch65-ops apply -f - >/dev/null <<YAML
$(shell monitor)
$(shell backup)
$(shell reports)
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: monitor-egress}
spec:
  endpointSelector:
    matchLabels: {app: monitor}
  egress:
    - toEntities: [world, cluster]
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: reports-egress}
spec:
  endpointSelector:
    matchLabels: {app: reports}
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: kube-dns
      toPorts:
        - ports:
            - {port: "53", protocol: ANY}
    - toFQDNs:
        - matchName: files.partner.example
      toPorts:
        - ports:
            - {port: "8080", protocol: TCP}
YAML
kubectl -n ch65-dev apply -f - >/dev/null <<YAML
$(shell tester)
YAML
outside() {  # outside <container> <ip> [<DNS name>]
  docker run -d --name "$1" --label kubestronaut.io/lab=outside --network kind --ip "$2" \
    ${3:+--network-alias "$3"} "$AGNHOST_IMAGE" netexec --http-port=8080 >/dev/null
}
outside ch65-partner "$PARTNER_IP" api.partner.example
outside ch65-other "$OTHER_IP" other.partner.example
outside ch65-files "$FILES_IP" files.partner.example
outside ch65-metadata "$METADATA_IP"
for ns in "${NAMESPACES[@]}"; do
  kubectl -n "$ns" wait --for=condition=Available deployment --all --timeout=300s >/dev/null
done
info "Lab ready: no Cilium policies in ch65-shop; ch65-ops has monitor-egress and reports-egress."
