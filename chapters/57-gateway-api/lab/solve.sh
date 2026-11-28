#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster

programmed() { [[ "$(kubectl -n ch57-gateway get gateway shop -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)" == True ]]; }
route_ok() {
  local c
  c="$(kubectl -n ch57-gateway get "$1" "$2" -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} {end}' 2>/dev/null)"
  [[ "$c" == *"Accepted=True"* && "$c" == *"ResolvedRefs=True"* ]]
}
routes_ok() { route_ok httproute storefront && route_ok httproute legacy && route_ok httproute api && route_ok grpcroute health; }
serving() {
  local addr; addr="$(kubectl -n ch57-gateway get gateway shop -o jsonpath='{.status.addresses[0].value}')"
  [[ "$(docker exec ch57-outside grpcurl -plaintext -max-time 3 -import-path /tmp -proto health.proto \
    -authority grpc.shop.example "${addr}:80" grpc.health.v1.Health/Check 2>/dev/null)" == *SERVING* ]] &&
    [[ "$(docker exec ch57-outside curl -s --max-time 3 -H 'Host: shop.example' "http://${addr}/beta/hostname")" == web-v2-* ]]
}

kubectl apply -f - >/dev/null <<'YAML'
# Task 1: the Gateway, open to Routes from every namespace
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: shop
  namespace: ch57-gateway
spec:
  gatewayClassName: cilium
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: All
---
# Tasks 2 and 3: canary header, path rewrite, and a 90/10 split
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: storefront
  namespace: ch57-gateway
spec:
  parentRefs:
    - name: shop
  hostnames: ["shop.example"]
  rules:
    - matches:
        - path: {type: PathPrefix, value: /beta}
      filters:
        - type: URLRewrite
          urlRewrite:
            path: {type: ReplacePrefixMatch, replacePrefixMatch: /}
      backendRefs:
        - {name: web-v2, port: 80}
    - matches:
        - headers:
            - {name: x-canary, value: "yes"}
      backendRefs:
        - {name: web-v2, port: 80}
    - backendRefs:
        - {name: web-v1, port: 80, weight: 90}
        - {name: web-v2, port: 80, weight: 10}
---
# Task 4: the old host name redirects
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: legacy
  namespace: ch57-gateway
spec:
  parentRefs:
    - name: shop
  hostnames: ["old.shop.example"]
  rules:
    - filters:
        - type: RequestRedirect
          requestRedirect: {hostname: shop.example, statusCode: 301}
---
# Tasks 5 and 6: Routes in ch57-gateway with backends in ch57-backend ...
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: api
  namespace: ch57-gateway
spec:
  parentRefs:
    - name: shop
  hostnames: ["api.shop.example"]
  rules:
    - backendRefs:
        - {name: api, namespace: ch57-backend, port: 80}
---
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata:
  name: health
  namespace: ch57-gateway
spec:
  parentRefs:
    - name: shop
  hostnames: ["grpc.shop.example"]
  rules:
    - matches:
        - method: {service: grpc.health.v1.Health}
      backendRefs:
        - {name: grpc, namespace: ch57-backend, port: 5000}
---
# ... which ch57-backend allows
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: routes-from-gateway
  namespace: ch57-backend
spec:
  from:
    - {group: gateway.networking.k8s.io, kind: HTTPRoute, namespace: ch57-gateway}
    - {group: gateway.networking.k8s.io, kind: GRPCRoute, namespace: ch57-gateway}
  to:
    - {group: "", kind: Service}
YAML
wait_for "the Gateway shop to be Programmed" 120 programmed
wait_for "every Route to be accepted with resolved references" 120 routes_ok
wait_for "the Gateway to serve the new routes" 120 serving
