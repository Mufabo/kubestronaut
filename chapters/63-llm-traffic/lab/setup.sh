#!/usr/bin/env bash
# Chapter 63 lab: Istio with the Gateway API Inference Extension, and in ch63-llm:
#   chat (3 simulated model servers, Service chat-svc), chat-epp (its endpoint picker)
#   chat-v2 (1 server), chat-v2-epp (its picker, scaled to 0), InferencePool chat-v2
#   Gateway llm-gw; HTTPRoute chat (/v1 to the Service chat-svc, 3 s timeout);
#   HTTPRoute chat-v2 (/v1 with x-model-version: v2 to the InferencePool chat-v2); client
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

cluster_require "$LAB_PROFILE"
install_stack
kind_preload "$LLMD_SIM_IMAGE" "$LLMD_EPP_IMAGE" "$NETSHOOT_IMAGE"
lab_teardown_ns "$NS"
lab_create_ns "$NS"

kubectl -n "$NS" apply -f - >/dev/null <<YAML
$(model_server chat 3)
$(model_server chat-v2 1)
$(picker chat-epp chat 1)
$(picker chat-v2-epp chat-v2 0)
---
apiVersion: v1
kind: Service
metadata: {name: chat-svc}
spec:
  selector: {app: chat}
  ports: [{name: http, port: 8000}]
---
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata: {name: chat-v2}
spec:
  selector: {matchLabels: {app: chat-v2}}
  targetPorts: [{number: 8000}]
  endpointPickerRef: {name: chat-v2-epp, port: {number: 9002}, failureMode: FailClose}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: llm-gw
  annotations: {networking.istio.io/service-type: ClusterIP}
spec:
  gatewayClassName: istio
  listeners: [{name: http, port: 80, protocol: HTTP}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: chat}
spec:
  parentRefs: [{name: llm-gw}]
  rules:
    - matches: [{path: {type: PathPrefix, value: /v1}}]
      backendRefs: [{name: chat-svc, port: 8000}]
      timeouts: {request: 3s}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: chat-v2}
spec:
  parentRefs: [{name: llm-gw}]
  rules:
    - matches: [{path: {type: PathPrefix, value: /v1}, headers: [{name: x-model-version, value: v2}]}]
      backendRefs: [{group: inference.networking.k8s.io, kind: InferencePool, name: chat-v2}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: client}
spec:
  replicas: 1
  selector:
    matchLabels: {app: client}
  template:
    metadata:
      labels: {app: client}
    spec:
      terminationGracePeriodSeconds: 0
      containers: [{name: main, image: ${NETSHOOT_IMAGE}, command: ["sleep", "infinity"]}]
YAML

# chat-epp stays not Ready until its InferencePool chat exists (Task 1).
kubectl -n "$NS" wait --for=condition=Available deployment chat chat-v2 client --timeout=300s >/dev/null
kubectl -n "$NS" wait --for=condition=Programmed gateway/llm-gw --timeout=300s >/dev/null
served() { [[ "$(ask)" == chat-* ]]; }
wait_for "the Gateway to serve /v1" 120 served
info "Lab ready in ${NS}. Ask the Gateway from the client, for example:"
info "kubectl -n ${NS} exec deploy/client -- curl -s ${GW}/v1/completions -H 'Content-Type: application/json' -d '{\"model\": \"kbook/chat-8b\", \"prompt\": \"Hello\", \"max_tokens\": 5}'"
