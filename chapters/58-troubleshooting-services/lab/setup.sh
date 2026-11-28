#!/usr/bin/env bash
# Chapter 58 lab: a shop whose Services fail, each in its own way.
#   ch58-shop     catalog, cart, orders, payments: Deployments and broken Services
#                 ledger: a Deployment that only some jobs may reach (NetworkPolicy)
#                 job-a, job-b, job-c: background jobs that call ledger every 3 seconds
#                 client and stranger: netshoot Pods to test from
#   ch58-reviews  reviews: a Deployment and its Service, in another namespace
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"

cluster_require "$LAB_PROFILE"
lab_teardown_ns ch58-shop
lab_teardown_ns ch58-reviews
lab_create_ns ch58-shop
lab_create_ns ch58-reviews
lab_course_reset "$LAB_ANSWERS" .

app() {  # app <name> [replicas]: an agnhost Deployment on port 8080 (named http)
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: ${2:-1}
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {app: $1}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: $1
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          ports: [{name: http, containerPort: 8080}]
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
YAML
}
shell() {  # shell <name> [command]: a netshoot Pod
  cat <<YAML
---
apiVersion: v1
kind: Pod
metadata:
  name: $1
  labels: {app: $1}
spec:
  terminationGracePeriodSeconds: 0
  containers:
    - name: $1
      image: ${NETSHOOT_IMAGE}
      command: ["sleep", "infinity"]
YAML
}
job() {  # job <letter>: a Deployment that calls ledger every 3 seconds
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: job-$1
spec:
  replicas: 1
  selector:
    matchLabels: {app: job, job: "$1"}
  template:
    metadata:
      labels: {app: job, job: "$1"}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: job
          image: ${NETSHOOT_IMAGE}
          command: ["sh", "-c", "while true; do curl -s -m 2 -o /dev/null http://ledger/; sleep 3; done"]
YAML
}

kubectl -n ch58-shop apply -f - >/dev/null <<YAML
$(app catalog 2)
---
apiVersion: v1
kind: Service
metadata:
  name: catalog
spec:
  selector: {app: catalogue}
  ports:
    - port: 80
      targetPort: 8080
$(app cart)
---
apiVersion: v1
kind: Service
metadata:
  name: cart
spec:
  selector: {app: cart}
  ports:
    - port: 80
      targetPort: 9090
$(app orders)
---
apiVersion: v1
kind: Service
metadata:
  name: orders
spec:
  selector: {app: orders}
  ports:
    - port: 80
      targetPort: 8080
      protocol: UDP
$(app payments)
---
apiVersion: v1
kind: Service
metadata:
  name: payments
spec:
  selector: {app: payments}
  ports:
    - port: 80
      targetPort: 8080
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: payments-ingress
spec:
  podSelector:
    matchLabels: {app: payments}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {role: checkout}
      ports:
        - {protocol: TCP, port: 8080}
$(app ledger)
---
apiVersion: v1
kind: Service
metadata:
  name: ledger
spec:
  selector: {app: ledger}
  ports:
    - port: 80
      targetPort: 8080
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ledger-ingress
spec:
  podSelector:
    matchLabels: {app: ledger}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchExpressions:
              - {key: job, operator: In, values: ["a", "c"]}
      ports:
        - {protocol: TCP, port: 8080}
$(job a)
$(job b)
$(job c)
$(shell client)
$(shell stranger)
YAML
kubectl -n ch58-reviews apply -f - >/dev/null <<YAML
$(app reviews)
---
apiVersion: v1
kind: Service
metadata:
  name: reviews
spec:
  selector: {app: reviews}
  ports:
    - port: 80
      targetPort: 8080
YAML

for d in catalog cart orders payments ledger job-a job-b job-c; do
  kubectl -n ch58-shop rollout status "deployment/${d}" --timeout=180s >/dev/null
done
kubectl -n ch58-reviews rollout status deployment/reviews --timeout=180s >/dev/null
kubectl -n ch58-shop wait --for=condition=Ready pod/client pod/stranger --timeout=180s >/dev/null
info "Lab ready. Test with: kubectl -n ch58-shop exec client -- curl -s -m 3 http://<service>/hostname"
info "Hubble: kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server <hubble-relay ClusterIP>:80 ..."
