#!/usr/bin/env bash
# Chapter 62 lab, on both clusters of the `multi` profile (kind-kbook and
# kind-kbook2), which start disconnected. In each cluster:
#   ch62-shop  client; echo-<cluster> (Service echo, not global);
#              cart-<cluster> (Service cart, global); ledger-<cluster>
#              (Service ledger, global); in kbook2 also inventory (Service
#              inventory, not exported)
#   ch62-ops   client; reports-<cluster> (Service reports, global); in kbook2
#              the namespace is annotated clustermesh.cilium.io/global=false
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

cluster_require "$LAB_PROFILE"
require_clusters
disconnect_mesh

# deploy <name> <app label> [client]   a Deployment: an agnhost server, or a netshoot client
deploy() {
  local image=$AGNHOST_IMAGE args='args: ["netexec", "--http-port=8080"]'
  [[ "${3:-}" == client ]] && { image=$NETSHOOT_IMAGE; args='command: ["sleep", "infinity"]'; }
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: 1
  selector:
    matchLabels: {app: $2}
  template:
    metadata:
      labels: {app: $2}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: main
          image: ${image}
          ${args}
YAML
}
# service <name> [global]
service() {
  local ann=""
  [[ "${2:-}" == global ]] && ann='annotations: {service.cilium.io/global: "true"}'
  cat <<YAML
---
apiVersion: v1
kind: Service
metadata:
  name: $1
  ${ann}
spec:
  selector: {app: $1}
  ports:
    - {name: http, port: 80, targetPort: 8080}
YAML
}

for c in "$C1" "$C2"; do
  name="${c#kind-}"
  kc "$c" delete namespace ch62-shop ch62-ops --ignore-not-found --wait=true --timeout=180s >/dev/null
  kc "$c" create namespace ch62-shop >/dev/null
  kc "$c" create namespace ch62-ops >/dev/null
  kc "$c" -n ch62-shop apply -f - >/dev/null <<YAML
$(deploy client client client)
$(deploy "echo-${name}" echo)
$(service echo)
$(deploy "cart-${name}" cart)
$(service cart global)
$(deploy "ledger-${name}" ledger)
$(service ledger global)
YAML
  kc "$c" -n ch62-ops apply -f - >/dev/null <<YAML
$(deploy client client client)
$(deploy "reports-${name}" reports)
$(service reports global)
YAML
done
k2 -n ch62-shop apply -f - >/dev/null <<YAML
$(deploy inventory inventory)
$(service inventory)
YAML
k2 annotate namespace ch62-ops clustermesh.cilium.io/global=false >/dev/null

for c in "$C1" "$C2"; do
  for ns in ch62-shop ch62-ops; do
    kc "$c" -n "$ns" wait --for=condition=Available deployment --all --timeout=300s >/dev/null
  done
done
info "Lab ready on ${C1} and ${C2}; the clusters are not connected."
info "Test with: kubectl --context ${C1} -n ch62-shop exec deploy/client -c main -- curl -s http://echo/hostname"
