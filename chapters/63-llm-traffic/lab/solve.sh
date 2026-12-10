#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

# Task 1: the InferencePool chat.
kubectl -n "$NS" apply -f - >/dev/null <<'YAML'
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata:
  name: chat
spec:
  selector:
    matchLabels:
      app: chat
  targetPorts:
    - number: 8000
  endpointPickerRef:
    name: chat-epp
    port:
      number: 9002
YAML
# Task 4: chat-v2 keeps serving while its picker is down.
kubectl -n "$NS" patch inferencepool chat-v2 --type=merge -p '{"spec": {"endpointPickerRef": {"failureMode": "FailOpen"}}}' >/dev/null
# Tasks 2, 3, and 5: the route to the pools, 120 s, three to one.
kubectl -n "$NS" apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: chat
spec:
  parentRefs:
    - name: llm-gw
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /v1
      timeouts:
        request: 120s
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: chat
          weight: 3
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: chat-v2
          weight: 1
YAML
both() { [[ "$(answers 40 | awk '{print $2}' | xargs)" == "chat chat-v2" ]]; }
v2() { [[ "$(ask -H 'x-model-version: v2')" =~ ^chat-v2-.*\ 200$ ]]; }
wait_for "requests with x-model-version: v2 to reach chat-v2" 120 v2
wait_for "the route to split between both pools" 180 both
