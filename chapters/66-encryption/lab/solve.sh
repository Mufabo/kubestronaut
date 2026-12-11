#!/usr/bin/env bash
# Chapter 66 reference solution.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
require_cmd helm

# Tasks 1 and 2: WireGuard for Pod traffic and for the nodes' own traffic.
helm upgrade cilium "${CHART[@]}" --reuse-values --set encryption.enabled=true --set encryption.type=wireguard \
  --set encryption.nodeEncryption=true --wait --timeout 10m >/dev/null
kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
both() { t1 && t2; }
wait_for "WireGuard to carry Pod and node traffic" 300 both

# Task 3: the evidence.
wire eth0 "${ENC}/client" "$(server_url)" "${LAB_ANSWERS}/wire.txt"
kubectl get ciliumnode "$W2" -o jsonpath='{.metadata.annotations.network\.cilium\.io/wg-pub-key}' >"${LAB_ANSWERS}/peer-key"

# Task 4: sidecars, and mutual TLS required in the whole namespace.
kubectl label namespace "$BANK" istio-injection=enabled --overwrite >/dev/null
kubectl -n "$BANK" rollout restart deployment >/dev/null
kubectl -n "$BANK" rollout status deployment --timeout=300s >/dev/null
kubectl -n "$BANK" apply -f - >/dev/null <<'YAML'
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
spec:
  mtls:
    mode: STRICT
YAML
# Task 5: ledger's port exception overrides the namespace; remove it.
kubectl -n "$BANK" delete peerauthentication ledger >/dev/null
mesh() { t4 && t5; }
wait_for "mutual TLS to take effect" 90 mesh
