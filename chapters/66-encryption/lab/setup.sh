#!/usr/bin/env bash
# Chapter 66 lab: two nodes that talk in plain text, and a namespace that is
# not in the mesh yet (see common.sh for what runs where).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

require_cmd helm
cluster_require "$LAB_PROFILE"
if ipsec_traces; then
  info "IPsec has been on in this cluster; building a new one (its xfrm policies would block WireGuard)"
  cluster_fresh "$LAB_PROFILE"
fi
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
encryption_on && encryption_off
install_istio
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE"
lab_course_reset "$LAB_ANSWERS" .
for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done

kubectl -n "$ENC" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: server, labels: {app: server}}
spec:
  nodeName: ${W2}
  terminationGracePeriodSeconds: 0
  containers:
    - name: server
      image: ${AGNHOST_IMAGE}
      args: ["netexec", "--http-port=8080"]
---
apiVersion: v1
kind: Pod
metadata: {name: client, labels: {app: client}}
spec:
  nodeName: ${W1}
  terminationGracePeriodSeconds: 0
  containers:
    - name: client
      image: ${NETSHOOT_IMAGE}
      command: ["sleep", "infinity"]
---
apiVersion: v1
kind: Pod
metadata: {name: node-server}
spec:
  nodeName: ${W2}
  hostNetwork: true
  terminationGracePeriodSeconds: 0
  containers:
    - name: server
      image: ${AGNHOST_IMAGE}
      args: ["netexec", "--http-port=${NODE_PORT}", "--udp-port=9067"]
---
apiVersion: v1
kind: Pod
metadata: {name: sniffer}
spec:
  nodeName: ${W1}
  hostNetwork: true
  terminationGracePeriodSeconds: 0
  containers:
    - name: sniffer
      image: ${NETSHOOT_IMAGE}
      command: ["sleep", "infinity"]
      securityContext:
        capabilities:
          add: ["NET_ADMIN", "NET_RAW"]
YAML

app() {  # app <name> <image> <node> [args...]
  local name=$1 image=$2 node=$3; shift 3
  cat <<YAML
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
      nodeSelector: {kubernetes.io/hostname: ${node}}
      terminationGracePeriodSeconds: 0
      containers:
        - name: ${name}
          image: ${image}
YAML
  if (($#)); then
    printf '          args: [%s]\n' "$(printf '"%s", ' "$@" | sed 's/, $//')"
    printf '          ports: [{containerPort: 8080}]\n'
  else
    printf '          command: ["sleep", "infinity"]\n'
  fi
}
service() {
  cat <<YAML
---
apiVersion: v1
kind: Service
metadata: {name: $1}
spec:
  selector: {app: $1}
  ports: [{name: http, port: 80, targetPort: 8080}]
YAML
}
{
  app client "$NETSHOOT_IMAGE" "$W1"
  app accounts "$AGNHOST_IMAGE" "$W2" netexec --http-port=8080
  app ledger "$AGNHOST_IMAGE" "$W2" netexec --http-port=8080
  service accounts
  service ledger
} | kubectl -n "$BANK" apply -f - >/dev/null
# Someone switched mTLS off on ledger's port while debugging, and forgot it.
ledger_exception() {
  kubectl -n "$BANK" apply -f - <<'YAML'
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: ledger
spec:
  selector:
    matchLabels:
      app: ledger
  mtls:
    mode: STRICT
  portLevelMtls:
    8080:
      mode: DISABLE
YAML
}
# Istio's validating webhook can be out of reach for a moment after the Cilium
# agents restart, so the apply is retried until istiod answers.
wait_for "istiod's webhook to accept the PeerAuthentication" 180 ledger_exception
app outsider "$NETSHOOT_IMAGE" "$W1" | kubectl -n "$DEV" apply -f - >/dev/null

kubectl -n "$ENC" wait --for=condition=Ready pod --all --timeout=300s >/dev/null
for ns in "$BANK" "$DEV"; do kubectl -n "$ns" rollout status deployment --timeout=300s >/dev/null; done
plain_answers() { wire eth0 "${ENC}/client" "$(server_url)"; ((WIRE_OK == 1)); }
wait_for "Pod traffic between the nodes" 180 plain_answers
info "ready: start with Task 1"
