#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster
shop=ch61-shop
amb=ch61-amb

# Task 1: sidecars for every Pod in ch61-shop (new Pods get them).
kubectl label namespace "$shop" istio-injection=enabled --overwrite >/dev/null
kubectl -n "$shop" rollout restart deployment >/dev/null
for d in web-v1 web-v2 flaky-good flaky-bad client; do
  kubectl -n "$shop" rollout status "deployment/${d}" --timeout=300s >/dev/null
done
only_new() { [[ "$(kubectl -n "$shop" get pods -o name | wc -l)" -eq 5 ]]; }
wait_for "the old ch61-shop Pods to be gone" 120 only_new

# Tasks 2 to 5: traffic rules for web and flaky.
kubectl -n "$shop" apply -f - >/dev/null <<'YAML'
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: web
spec:
  host: web
  subsets:
    - name: v1
      labels: {version: v1}
    - name: v2
      labels: {version: v2}
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: web
spec:
  hosts: [web]
  http:
    - timeout: 1s
      route:
        - destination: {host: web, subset: v1}
          weight: 80
        - destination: {host: web, subset: v2}
          weight: 20
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: flaky
spec:
  hosts: [flaky]
  http:
    - retries:
        attempts: 3
        retryOn: 5xx
      route:
        - destination: {host: flaky}
---
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: flaky
spec:
  host: flaky
  trafficPolicy:
    outlierDetection:
      consecutive5xxErrors: 2
      interval: 1s
      baseEjectionTime: 60s
      maxEjectionPercent: 50
YAML

# Task 6: ambient mode, a waypoint for the namespace, and a layer 7 timeout.
kubectl label namespace "$amb" istio.io/dataplane-mode=ambient --overwrite >/dev/null
istioctl waypoint apply -n "$amb" --enroll-namespace --wait >/dev/null
kubectl -n "$amb" apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: web
spec:
  parentRefs:
    - group: ""
      kind: Service
      name: web
      port: 80
  rules:
    - timeouts:
        request: 1s
      backendRefs:
        - name: web
          port: 80
YAML
kubectl -n "$amb" rollout status deployment/waypoint --timeout=180s >/dev/null

cut_short() {
  local ns out
  for ns in "$shop" "$amb"; do
    out="$(kubectl -n "$ns" exec deploy/client -c main -- curl -s -m 5 -o /dev/null -w '%{http_code}' 'http://web/shell?cmd=sleep%203' 2>/dev/null)"
    [[ "$out" == 504 ]] || return 1
  done
}
wait_for "both timeouts to take effect" 120 cut_short
retried() { [[ "$(kubectl -n "$shop" exec deploy/client -c main -- curl -s -m 5 -o /dev/null -w '%{http_code}' http://flaky/hostname)" == 200 ]]; }
wait_for "the retries to take effect" 60 retried
