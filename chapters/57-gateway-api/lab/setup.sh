#!/usr/bin/env bash
# Chapter 57 lab: apps waiting for a Gateway.
#   ch57-gateway  web-v1 and web-v2 (Services of the same names, port 80)
#   ch57-backend  api (Service api, port 80) and grpc, a gRPC server with the
#                 standard health service (Service grpc, port 5000)
#   ch57-pool     LoadBalancer addresses 172.18.57.16/28, announced on the kind network
#   ch57-outside  a netshoot container outside the cluster, with health.proto in /tmp
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"

cluster_require "$LAB_PROFILE"
docker rm -f ch57-outside >/dev/null 2>&1 || true
lab_teardown_ns ch57-gateway
lab_teardown_ns ch57-backend
kubectl delete ciliumloadbalancerippools.cilium.io ch57-pool --ignore-not-found >/dev/null
kubectl delete ciliuml2announcementpolicies.cilium.io ch57-l2 --ignore-not-found >/dev/null
lab_create_ns ch57-gateway
lab_create_ns ch57-backend

kubectl apply -f - >/dev/null <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: ch57-pool
spec:
  blocks:
    - cidr: 172.18.57.16/28
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: ch57-l2
spec:
  interfaces: ["^eth0$"]
  loadBalancerIPs: true
YAML

app() {  # app <namespace> <name> <labels> [args...]: a Deployment and its Service on port 80
  local ns=$1 name=$2 labels=$3; shift 3
  kubectl -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${name}
spec:
  replicas: 1
  selector:
    matchLabels: {${labels}}
  template:
    metadata:
      labels: {${labels}}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: ${name}
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
---
apiVersion: v1
kind: Service
metadata:
  name: ${name}
spec:
  selector: {${labels}}
  ports:
    - port: 80
      targetPort: 8080
YAML
}
app ch57-gateway web-v1 "app: web, version: v1"
app ch57-gateway web-v2 "app: web, version: v2"
app ch57-backend api "app: api"
kubectl -n ch57-backend apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: grpc
spec:
  replicas: 1
  selector:
    matchLabels: {app: grpc}
  template:
    metadata:
      labels: {app: grpc}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: grpc
          image: ${AGNHOST_IMAGE}
          args: ["grpc-health-checking"]
          readinessProbe:
            tcpSocket: {port: 5000}
            periodSeconds: 2
---
apiVersion: v1
kind: Service
metadata:
  name: grpc
spec:
  selector: {app: grpc}
  ports:
    - name: grpc
      port: 5000
      targetPort: 5000
      appProtocol: kubernetes.io/h2c
YAML

docker run -d --name ch57-outside --label kubestronaut.io/lab=outside --network kind \
  "$NETSHOOT_IMAGE" sleep infinity >/dev/null
docker cp "${here}/../manifests/health.proto" ch57-outside:/tmp/health.proto >/dev/null
for d in ch57-gateway/web-v1 ch57-gateway/web-v2 ch57-backend/api ch57-backend/grpc; do
  kubectl -n "${d%/*}" rollout status "deployment/${d#*/}" --timeout=180s >/dev/null
done
info "Lab ready. Test from outside the cluster: docker exec ch57-outside curl -H 'Host: <name>' http://<Gateway address>/hostname"
info "gRPC: docker exec ch57-outside grpcurl -plaintext -import-path /tmp -proto health.proto -authority <name> <address>:80 grpc.health.v1.Health/Check"
