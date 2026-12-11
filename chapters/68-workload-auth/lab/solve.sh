#!/usr/bin/env bash
# Chapter 68 reference solution.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

# Task 1: the default deny for ch68-shop.
kubectl -n "$SHOP" apply -f - >/dev/null <<'YAML'
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: allow-nothing
spec: {}
YAML

# Task 2: api, for web's GETs on two paths.
kubectl -n "$SHOP" apply -f - >/dev/null <<YAML
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: api
spec:
  selector:
    matchLabels:
      app: api
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/${SHOP}/sa/web"]
      to:
        - operation:
            methods: ["GET"]
            paths: ["/hostname", "/echo"]
YAML

# Task 3: orders' container listens on 8080.
kubectl -n "$SHOP" patch authorizationpolicy orders --type=json \
  -p '[{"op": "replace", "path": "/spec/rules/0/to/0/operation/ports", "value": ["8080"]}]' >/dev/null

# Task 4: the issuer's keys, and the claim reports requires.
kubectl -n "$SHOP" apply -f - >/dev/null <<YAML
apiVersion: security.istio.io/v1
kind: RequestAuthentication
metadata:
  name: reports
spec:
  selector:
    matchLabels:
      app: reports
  jwtRules:
    - issuer: ${ISSUER}
      jwks: '$(tr -d '\n' <"${LAB_ANSWERS}/jwks.json")'
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: reports
spec:
  selector:
    matchLabels:
      app: reports
  action: ALLOW
  rules:
    - from:
        - source:
            requestPrincipals: ["${ISSUER}/*"]
      when:
        - key: request.auth.claims[groups]
          values: ["finance"]
YAML

# Task 5: teller's rule requires mutual authentication.
kubectl -n "$VAULT" patch ciliumnetworkpolicy vault --type=json \
  -p '[{"op": "add", "path": "/spec/ingress/0/authentication", "value": {"mode": "required"}}]' >/dev/null

# A sidecar can still hold connections opened before a policy changed; each
# answers once more under the old policy. Two clean passes in a row mean they
# are used up.
all_tasks() { t1 && t2 && t3 && t4 && t5; }
twice() { all_tasks && all_tasks; }
wait_for "every task to take effect" 300 twice
