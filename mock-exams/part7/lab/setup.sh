#!/usr/bin/env bash
# Build the Part VII simulator on the cilium-kpr cluster: six namespaces with
# their apps and faults, an address pool for Gateways, a DNS server for the
# partner zone, one exam context, and a netshoot container outside the cluster.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

rm -f "${STATE}/start"
cluster_require "$LAB_PROFILE"
save_corefile
restore_corefile
docker rm -f p7-outside >/dev/null 2>&1 || true
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
remove_cluster_objects
for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done
lab_course_reset "$COURSE" 1 2 3 4 5 6 7 8

# The exam context: the same cluster and user as kind-kbook.
cluster="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"kind-${CLUSTER_NAME}\")].context.cluster}")"
user="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"kind-${CLUSTER_NAME}\")].context.user}")"
kubectl config set-context "$CTX" --cluster="$cluster" --user="$user" >/dev/null

app() {  # app <name> <replicas> [readiness port]: an agnhost Deployment on port 8080 (named http)
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: $2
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
            httpGet: {path: /, port: ${3:-8080}}
            periodSeconds: 2
YAML
}
service() {  # service <name> [selector app] [targetPort]
  cat <<YAML
---
apiVersion: v1
kind: Service
metadata:
  name: $1
spec:
  selector: {app: ${2:-$1}}
  ports:
    - port: 80
      targetPort: ${3:-8080}
YAML
}
shell() {  # shell <name> [node]: a netshoot Pod
  cat <<YAML
---
apiVersion: v1
kind: Pod
metadata:
  name: $1
  labels: {app: $1}
spec:
  ${2:+nodeName: ${2}}
  terminationGracePeriodSeconds: 0
  containers:
    - name: $1
      image: ${NETSHOOT_IMAGE}
      command: ["sleep", "infinity"]
YAML
}

# Questions 1 to 3, and the default backend of question 7
kubectl -n p7-store apply -f - >/dev/null <<YAML
$(app store 2)
$(service store)
$(app inventory 2)
$(service inventory)
$(shell client)
YAML
# Question 4 (api never becomes ready), and question 7's /search backend
kubectl -n p7-api apply -f - >/dev/null <<YAML
$(app api 3 9090)
$(service api)
$(app search 1)
$(service search)
YAML
# Question 5
kubectl -n p7-node apply -f - >/dev/null <<YAML
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: node-agent
spec:
  selector:
    matchLabels: {app: node-agent}
  template:
    metadata:
      labels: {app: node-agent}
    spec:
      terminationGracePeriodSeconds: 0
      tolerations:
        - {key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}
      containers:
        - name: node-agent
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
$(service node-agent)
$(shell client "${CLUSTER_NAME}-worker2")
YAML
# Question 6: the partner's DNS server, on the cluster's CoreDNS image
img="$(kubectl -n kube-system get deployment coredns -o jsonpath='{.spec.template.spec.containers[0].image}')"
kubectl -n p7-dns apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: partner-dns
data:
  Corefile: |
    partner.example:53 {
        hosts {
            192.0.2.70 api.partner.example
            192.0.2.71 www.partner.example
        }
        errors
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: partner-dns
spec:
  replicas: 1
  selector:
    matchLabels: {app: partner-dns}
  template:
    metadata:
      labels: {app: partner-dns}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: coredns
          image: ${img}
          args: ["-conf", "/etc/coredns/Corefile"]
          volumeMounts: [{name: conf, mountPath: /etc/coredns}]
      volumes:
        - name: conf
          configMap: {name: partner-dns}
---
apiVersion: v1
kind: Service
metadata:
  name: partner-dns
spec:
  selector: {app: partner-dns}
  ports:
    - {name: dns, port: 53, protocol: UDP}
    - {name: dns-tcp, port: 53, protocol: TCP}
YAML
# Question 7: addresses for Gateways in p7-gw only, announced on the kind network
kubectl apply -f - >/dev/null <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: p7-gw-pool
spec:
  blocks:
    - cidr: 172.18.70.16/28
  serviceSelector:
    matchLabels:
      io.kubernetes.service.namespace: p7-gw
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: p7-l2
spec:
  interfaces: ["^eth0$"]
  loadBalancerIPs: true
YAML
# Question 8: checkout with three faults (selector, targetPort, and policy)
kubectl -n p7-shop apply -f - >/dev/null <<YAML
$(app checkout 2)
$(service checkout chekout 9090)
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: checkout-ingress
spec:
  podSelector:
    matchLabels: {app: checkout}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {role: frontend}
      ports:
        - {protocol: TCP, port: 8080}
$(shell client)
$(shell stranger)
YAML

docker run -d --name p7-outside --label kubestronaut.io/lab=outside --network kind \
  "$NETSHOOT_IMAGE" sleep infinity >/dev/null
for d in p7-store/store p7-store/inventory p7-api/search p7-dns/partner-dns p7-shop/checkout; do
  kubectl -n "${d%/*}" rollout status "deployment/${d#*/}" --timeout=300s >/dev/null
done
kubectl -n p7-node rollout status daemonset/node-agent --timeout=300s >/dev/null
api_running() {
  [[ "$(kubectl -n p7-api get pods -l app=api --field-selector=status.phase=Running -o name | wc -l)" -eq 3 ]]
}
wait_for "the api Pods to run" 180 api_running
for ns in p7-store p7-node p7-shop; do
  kubectl -n "$ns" wait --for=condition=Ready pod -l 'app in (client,stranger)' --timeout=180s >/dev/null
done

date +%s > "${STATE}/start"       # the clock starts when setup ends
info "Exam ready. You have ${EXAM_MINUTES} minutes; the pass mark is ${EXAM_PASS_PERCENT}%."
info "Questions: mock-exams/part7/part7.md. Score with: make mock-score EXAM=part7"
