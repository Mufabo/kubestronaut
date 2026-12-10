#!/usr/bin/env bash
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

# rule <route>   the route's rule for /v1 without header matches, as JSON (python3 reads it)
q() { kubectl -n "$NS" get "$1" "$2" -o json 2>/dev/null | python3 -c "import json, sys; d = json.load(sys.stdin); $3"; }
V1RULE='r = [r for r in d["spec"].get("rules", []) if any(m.get("path", {}).get("value") == "/v1" and m.get("path", {}).get("type", "PathPrefix") == "PathPrefix" and not m.get("headers") for m in r.get("matches", []))]; assert len(r) == 1; r = r[0]'
POOL='p = lambda b: b.get("group") == "inference.networking.k8s.io" and b.get("kind") == "InferencePool"'

t1() {
  q inferencepool chat 's = d["spec"]; e = s["endpointPickerRef"]
assert s["selector"]["matchLabels"] == {"app": "chat"}
assert [t["number"] for t in s["targetPorts"]] == [8000]
assert e["name"] == "chat-epp" and e["port"]["number"] == 9002 and e.get("kind", "Service") == "Service"'
}
t2() {
  q httproute chat "${V1RULE}; ${POOL}; b = r[\"backendRefs\"]
assert all(p(x) for x in b) and any(x[\"name\"] == \"chat\" for x in b)
c = {x[\"type\"]: x[\"status\"] for s in d[\"status\"][\"parents\"] if s[\"parentRef\"][\"name\"] == \"llm-gw\" for x in s[\"conditions\"]}
assert c.get(\"Accepted\") == \"True\" and c.get(\"ResolvedRefs\") == \"True\"" || return 1
  local seen
  seen="$(answers 10 | awk '{print $2}')"
  grep -qx chat <<<"$seen"
}
t3() {
  local out i
  q httproute chat "${V1RULE}; t = r.get(\"timeouts\", {}).get(\"request\"); assert t in (\"120s\", \"2m\")" || return 1
  # A request routed to chat-v2 before Task 4 is done fails fast with 500; try again.
  for i in 1 2 3 4 5 6; do
    out="$(TOKENS=100 MAXTIME=30 PROMPT="long $i" ask)"
    [[ "${out#* }" == 200 ]] && return 0
    [[ "${out#* }" == 500 ]] || return 1
  done
  return 1
}
t4() {
  q inferencepool chat-v2 'assert d["spec"]["endpointPickerRef"]["failureMode"] == "FailOpen"' || return 1
  [[ "$(kubectl -n "$NS" get deployment chat-v2-epp -o jsonpath='{.spec.replicas}' 2>/dev/null)" == 0 ]] || return 1
  [[ "$(ask -H 'x-model-version: v2')" =~ ^chat-v2-.*\ 200$ ]]
}
t5() {
  local seen
  q httproute chat "${V1RULE}; ${POOL}; w = {x[\"name\"]: x.get(\"weight\", 1) for x in r[\"backendRefs\"] if p(x)}
assert len(r[\"backendRefs\"]) == 2 and w == {\"chat\": 3, \"chat-v2\": 1}" || return 1
  seen="$(answers 40 | awk '{print $2}' | xargs)"
  [[ "$seen" == "chat chat-v2" ]]
}

check 1 "InferencePool chat in ${NS} selects app: chat on port 8000, with the endpoint picker chat-epp on port 9002" \
  "kubectl -n ${NS} get inferencepool chat -o yaml; the picker's Service is chat-epp" t1
check 2 "HTTPRoute chat sends /v1 to the InferencePool chat (not the Service chat-svc), and requests through llm-gw reach the chat Pods" \
  "backendRefs: [{group: inference.networking.k8s.io, kind: InferencePool, name: chat}]" t2
check 3 "HTTPRoute chat allows requests of up to 120 seconds, and a 100-token completion through llm-gw succeeds" \
  "timeouts: {request: 120s} on the /v1 rule; test with max_tokens 100 (about 5 seconds)" t3
check 4 "Requests with x-model-version: v2 reach chat-v2 while its endpoint picker stays at 0 replicas" \
  "kubectl -n ${NS} get inferencepool chat-v2 -o yaml: what does the pool do when its picker does not answer?" t4
check 5 "HTTPRoute chat sends a quarter of /v1 requests to the InferencePool chat-v2 (weights 3 and 1), and both pools answer" \
  "two backendRefs on the /v1 rule: InferencePool chat (weight 3) and InferencePool chat-v2 (weight 1)" t5
finish_checks
