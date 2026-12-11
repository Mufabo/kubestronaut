#!/usr/bin/env bash
# Chapter 69 lab: Hubble's metrics off, Prometheus in ch69-mon, Istio, a shop
# whose traffic goes through Cilium's HTTP proxy (one client turned away), and
# a mesh with one slow workload and one whose sidecar Prometheus never scrapes.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

require_cmd helm python3
cluster_require "$LAB_PROFILE"
lab_teardown_ns "$SHOP"
lab_teardown_ns "$MESH"
remove_monitoring
hubble_metrics_off
install_istio
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE"
lab_course_reset "$LAB_ANSWERS" .
mkdir -p "$STATE"

# Which client api turns away, and which mesh workload is slow: new each setup.
clients=(cart search ads)
dropped="${clients[RANDOM % 3]}"
echo "$dropped" >"${STATE}/dropped"
if ((RANDOM % 2)); then slow=catalog; else slow=reviews; fi
echo "$slow" >"${STATE}/slow"

for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done
kubectl label namespace "$MESH" istio-injection=enabled >/dev/null
install_prometheus

# server <name> [<pod annotations>]: agnhost on 8080, and a Service on port 80.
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
    metadata:
      labels: {app: $1}
      ${2:+annotations: $2}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: $1
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          ports: [{name: http, containerPort: 8080}]
---
apiVersion: v1
kind: Service
metadata: {name: $1}
spec:
  selector: {app: $1}
  ports: [{name: http, port: 80, targetPort: http}]
YAML
}
# caller <name> <script>: a netshoot Pod that runs the shell script forever.
caller() {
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
          command: ["sh", "-c", "$2"]
YAML
}

# Every client calls api and pay about once a second; one api request in ten
# asks for a 503, one pay request in three for a 502.
# shellcheck disable=SC2016 # expanded by the client's shell, not here
shop_loop='i=0; while true; do i=$((i+1)); curl -s -o /dev/null -m 2 http://api/hostname; curl -s -o /dev/null -m 2 http://pay/hostname; if [ $((i % 10)) -eq 0 ]; then curl -s -o /dev/null -m 2 \"http://api/echo?msg=oops&code=503\"; fi; if [ $((i % 3)) -eq 0 ]; then curl -s -o /dev/null -m 2 \"http://pay/echo?msg=oops&code=502\"; fi; sleep 1; done'
allowed="$(printf '%s\n' web cart search ads | grep -v -x "$dropped" | paste -sd, -)"
{
  server api
  server pay
  for c in web cart search ads; do caller "$c" "$shop_loop"; done
  cat <<YAML
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: api}
spec:
  endpointSelector:
    matchLabels: {app: api}
  ingress:
    - fromEndpoints:
        - matchExpressions:
            - {key: app, operator: In, values: [${allowed}]}
      toPorts:
        - ports:
            - {port: "8080", protocol: TCP}
          rules:
            http:
              - {method: GET}
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: pay}
spec:
  endpointSelector:
    matchLabels: {app: pay}
  ingress:
    - fromEndpoints:
        - matchExpressions:
            - {key: app, operator: In, values: [web, cart, search, ads]}
      toPorts:
        - ports:
            - {port: "8080", protocol: TCP}
          rules:
            http:
              - {}
YAML
} | kubectl -n "$SHOP" apply -f - >/dev/null

# loadgen calls each mesh workload about twice a second; the slow one also gets
# a request that takes a second (agnhost runs "sleep 1" for it).
# shellcheck disable=SC2016 # expanded by loadgen's shell, not here
mesh_loop='while true; do for s in catalog reviews ratings; do curl -s -o /dev/null -m 5 http://$s/hostname; done; curl -s -o /dev/null -m 5 \"http://$SLOW/shell?cmd=sleep%201\"; sleep 0.5; done'
{
  server catalog
  server reviews
  server ratings '{prometheus.io/scrape: "false"}'
  caller loadgen "$mesh_loop"
} | kubectl -n "$MESH" apply -f - >/dev/null
kubectl -n "$MESH" set env deployment/loadgen SLOW="$slow" >/dev/null

for ns in "$SHOP" "$MESH"; do
  kubectl -n "$ns" rollout status deployment --timeout=300s >/dev/null
done
info "ready: Prometheus in ${MON} (kubectl -n ${MON} port-forward service/prometheus-server 9090:80); answers go in ${LAB_ANSWERS}"
