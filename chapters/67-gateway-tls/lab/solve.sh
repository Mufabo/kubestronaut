#!/usr/bin/env bash
# Chapter 67 reference solution.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

# Task 1: the Gateway asks cert-manager for a 30-day certificate, renewed 10
# days before it expires. The Secret does not exist yet, so the first
# certificate already has those dates.
kubectl -n "$SHOP" annotate gateway shop --overwrite cert-manager.io/cluster-issuer="$CA" \
  cert-manager.io/duration=720h cert-manager.io/renew-before=240h >/dev/null

# Task 2: ch67-certs lets Gateways from ch67-shop use the one Secret.
kubectl -n "$CERTS" apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: shop-gateways
spec:
  from:
    - group: gateway.networking.k8s.io
      kind: Gateway
      namespace: ch67-shop
  to:
    - group: ""
      kind: Secret
      name: admin-tls
YAML

# Task 3: a passthrough listener and a TLSRoute for vault.
kubectl -n "$SHOP" patch gateway shop --type=json -p '[{"op": "add", "path": "/spec/listeners/-", "value":
  {"name": "vault", "protocol": "TLS", "port": 443, "hostname": "vault.example.test", "tls": {"mode": "Passthrough"}}}]' >/dev/null
kubectl -n "$SHOP" apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: TLSRoute
metadata:
  name: vault
spec:
  parentRefs:
    - name: shop
      sectionName: vault
  hostnames: ["vault.example.test"]
  rules:
    - backendRefs:
        - name: vault
          port: 443
YAML

# Task 4: the lab CA in a ConfigMap, and TLS to ledger checked against it.
kubectl -n "$API" create configmap lab-ca \
  --from-literal=ca.crt="$(kubectl -n "$API" get secret ledger-tls -o jsonpath='{.data.ca\.crt}' | base64 -d)" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$API" apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata:
  name: ledger
spec:
  targetRefs:
    - group: ""
      kind: Service
      name: ledger
      sectionName: https
  validation:
    caCertificateRefs:
      - group: ""
        kind: ConfigMap
        name: lab-ca
    hostname: ledger.ch67-api.svc.cluster.local
YAML

# Task 5: old-tls expired because its Certificate asks an issuer that lost its
# key pair; point it at the lab CA, and cert-manager reissues.
kubectl -n "$LEGACY" patch certificate old-tls --type=merge \
  -p "{\"spec\": {\"issuerRef\": {\"group\": \"cert-manager.io\", \"kind\": \"ClusterIssuer\", \"name\": \"${CA}\"}}}" >/dev/null

wait_for "shop.example.test with its 30-day certificate" 180 t1
wait_for "admin.example.test with the Secret from ch67-certs" 120 t2
wait_for "vault.example.test passed through to vault" 120 t3
wait_for "api.example.test to reach ledger over TLS" 120 t4
wait_for "old.example.test with a renewed certificate" 180 t5
