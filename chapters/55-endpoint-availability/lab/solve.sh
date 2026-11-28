#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster
ns=$LAB_NS

# no_terminating <app>   no Pod of the app is shutting down (so verify's
# read-only snapshot does not see one disappear)
no_terminating() {
  [[ -z "$(kubectl -n "$ns" get pods -l "app=$1" -o jsonpath='{range .items[?(@.metadata.deletionTimestamp)]}{.metadata.name}{end}' 2>/dev/null)" ]]
}
db_resolves() {
  local got
  got="$(kubectl -n "$ns" exec client -- dig +short +time=2 +tries=1 "db.${ns}.svc.cluster.local" 2>/dev/null | wc -l)"
  [[ "$got" -eq 3 ]] && [[ -n "$(kubectl -n "$ns" exec client -- dig +short +time=2 +tries=1 "db-0.db.${ns}.svc.cluster.local" 2>/dev/null)" ]]
}
cache_hinted() {
  [[ "$(kubectl -n "$ns" get endpointslices -l kubernetes.io/service-name=cache \
    -o jsonpath='{range .items[*].endpoints[*]}{.hints.forNodes[0].name}{" "}{end}' 2>/dev/null | wc -w)" -eq 3 ]]
}

# Task 1: the probe checked port 9090; the server listens on 8080 (named http).
kubectl -n "$ns" patch deployment api --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/port","value":8080}]' >/dev/null
kubectl -n "$ns" rollout status deployment/api --timeout=180s >/dev/null
wait_for "the old api Pods to be gone" 120 no_terminating api

# Task 2: publish the db Pods in DNS before they are ready.
kubectl -n "$ns" patch service db -p '{"spec":{"publishNotReadyAddresses":true}}' >/dev/null
wait_for "db and db-0.db to resolve" 90 db_resolves

# Task 3: keep the client's address; only the node that runs web answers.
kubectl -n "$ns" patch service web-np -p '{"spec":{"externalTrafficPolicy":"Local"}}' >/dev/null

# Task 4: in-cluster traffic only to the agent on the client's own node.
kubectl -n "$ns" patch service agent -p '{"spec":{"internalTrafficPolicy":"Local"}}' >/dev/null

# Task 5: prefer the cache Pod on the same node.
kubectl -n "$ns" patch service cache -p '{"spec":{"trafficDistribution":"PreferSameNode"}}' >/dev/null
wait_for "node hints on cache's endpoints" 60 cache_hinted

# Task 6: keep serving for 15 seconds after deletion, inside a 45-second grace period.
kubectl -n "$ns" patch deployment checkout --type=strategic -p '{"spec":{"template":{"spec":{
  "terminationGracePeriodSeconds":45,
  "containers":[{"name":"checkout","lifecycle":{"preStop":{"sleep":{"seconds":15}}}}]}}}}' >/dev/null
kubectl -n "$ns" rollout status deployment/checkout --timeout=180s >/dev/null
wait_for "the old checkout Pods to be gone" 120 no_terminating checkout
