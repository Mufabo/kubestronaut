#!/usr/bin/env bash
# Chapter 55 lab: six Services whose endpoints do not behave as they should.
#   api       3 replicas whose readiness probe checks the wrong port
#   db        a StatefulSet that is never ready, behind the headless Service db
#   web       1 replica on kbook-worker2, NodePort 30055 (externalTrafficPolicy Cluster)
#   agent     a DaemonSet (one Pod per node), Service agent
#   cache     a DaemonSet (one Pod per node), Service cache
#   checkout  2 replicas without a graceful shutdown
#   client: a netshoot Pod on kbook-worker; ch55-outside: a netshoot container
#   on the kind Docker network, outside the cluster.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"

cluster_require "$LAB_PROFILE"
docker rm -f ch55-outside >/dev/null 2>&1 || true
lab_teardown_ns "$LAB_NS"
lab_create_ns "$LAB_NS"

server() {  # server <name>: an agnhost test server container on port 8080
  cat <<YAML
        - name: $1
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          ports: [{name: http, containerPort: 8080}]
YAML
}
per_node() {  # per_node <name>: a DaemonSet with one test server on every node
  cat <<YAML
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: $1
spec:
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {app: $1}
    spec:
      terminationGracePeriodSeconds: 0
      tolerations:
        - {key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}
      containers:
$(server "$1")
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
---
apiVersion: v1
kind: Service
metadata:
  name: $1
spec:
  selector: {app: $1}
  ports:
    - port: 80
      targetPort: http
YAML
}

kubectl -n "$LAB_NS" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api
spec:
  replicas: 3
  selector:
    matchLabels: {app: api}
  template:
    metadata:
      labels: {app: api}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
$(server api)
          readinessProbe:
            httpGet: {path: /, port: 9090}
            periodSeconds: 2
---
apiVersion: v1
kind: Service
metadata:
  name: api
spec:
  selector: {app: api}
  ports:
    - port: 80
      targetPort: http
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: db
spec:
  serviceName: db
  replicas: 3
  podManagementPolicy: Parallel
  selector:
    matchLabels: {app: db}
  template:
    metadata:
      labels: {app: db}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
$(server db)
          # Ready only once a quorum of peers answers on 5432; nothing ever does.
          readinessProbe:
            tcpSocket: {port: 5432}
            periodSeconds: 5
---
apiVersion: v1
kind: Service
metadata:
  name: db
spec:
  clusterIP: None
  selector: {app: db}
  ports:
    - port: 8080
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 1
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      terminationGracePeriodSeconds: 0
      nodeSelector: {kubernetes.io/hostname: ${CLUSTER_NAME}-worker2}
      containers:
$(server web)
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
---
apiVersion: v1
kind: Service
metadata:
  name: web-np
spec:
  type: NodePort
  selector: {app: web}
  ports:
    - port: 80
      targetPort: http
      nodePort: 30055
$(per_node agent)
$(per_node cache)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: checkout
spec:
  replicas: 2
  selector:
    matchLabels: {app: checkout}
  template:
    metadata:
      labels: {app: checkout}
    spec:
      containers:
$(server checkout)
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
---
apiVersion: v1
kind: Service
metadata:
  name: checkout
spec:
  selector: {app: checkout}
  ports:
    - port: 80
      targetPort: http
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  labels: {app: client}
spec:
  nodeName: ${CLUSTER_NAME}-worker
  terminationGracePeriodSeconds: 0
  containers:
    - name: client
      image: ${NETSHOOT_IMAGE}
      command: ["sleep", "infinity"]
YAML

docker run -d --name ch55-outside --label kubestronaut.io/lab=outside --network kind \
  "$NETSHOOT_IMAGE" sleep infinity >/dev/null
for d in web checkout; do kubectl -n "$LAB_NS" rollout status "deployment/${d}" --timeout=180s >/dev/null; done
for d in agent cache; do kubectl -n "$LAB_NS" rollout status "daemonset/${d}" --timeout=180s >/dev/null; done
# api and db never become ready (that is the lab); wait until all six run.
six_running() {
  [[ "$(kubectl -n "$LAB_NS" get pods -l 'app in (api,db)' --field-selector=status.phase=Running -o name 2>/dev/null | wc -l)" -eq 6 ]]
}
wait_for "the api and db Pods to run" 180 six_running
kubectl -n "$LAB_NS" wait --for=condition=Ready pod/client --timeout=180s >/dev/null
info "Lab ready. Test from inside with: kubectl -n ${LAB_NS} exec client -- curl ..."
info "From a node: docker exec ${CLUSTER_NAME}-worker curl ...; from outside: docker exec ch55-outside curl ..."
