#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster
ns=ch58-shop
relay="$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')"

# Task 1: the selector had a typo (catalogue).
kubectl -n "$ns" patch service catalog -p '{"spec":{"selector":{"app":"catalog"}}}' >/dev/null
# Task 2: the Pods listen on 8080 (named http), not 9090.
kubectl -n "$ns" patch service cart --type=json \
  -p '[{"op":"replace","path":"/spec/ports/0/targetPort","value":"http"}]' >/dev/null
# Task 3: HTTP needs TCP.
kubectl -n "$ns" patch service orders --type=json \
  -p '[{"op":"replace","path":"/spec/ports/0/protocol","value":"TCP"}]' >/dev/null
# Task 4: one more ingress rule, for client only.
kubectl -n "$ns" patch networkpolicy payments-ingress --type=json -p '[{"op":"add","path":"/spec/ingress/-","value":
  {"from":[{"podSelector":{"matchLabels":{"app":"client"}}}],"ports":[{"protocol":"TCP","port":8080}]}}]' >/dev/null
# Task 5: a name in ch58-shop for the Service in ch58-reviews.
kubectl -n "$ns" create service externalname reviews \
  --external-name reviews.ch58-reviews.svc.cluster.local >/dev/null

# Task 6: Hubble shows which job's calls to ledger are dropped.
dropped_source() {
  kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server "${relay}:80" \
    --to-pod "${ns}/ledger" --verdict DROPPED --last 5 -o json 2>/dev/null |
    python3 -c '
import json, sys
names = {json.loads(l)["flow"]["source"].get("pod_name", "") for l in sys.stdin if l.strip()}
names.discard("")
print(" ".join(sorted(names)))'
}
one_drop() { [[ "$(dropped_source | wc -w)" -eq 1 ]]; }
wait_for "Hubble to show the dropped calls to ledger" 60 one_drop
dropped_source > "${LAB_ANSWERS}/dropped"

served() {
  local s
  for s in catalog cart orders payments reviews; do
    [[ "$(kubectl -n "$ns" exec client -- curl -s -m 3 "http://${s}/hostname" 2>/dev/null)" == "${s}"-* ]] || return 1
  done
}
wait_for "client to reach every Service" 60 served
