#!/usr/bin/env bash
# Solve every question of the second CKNE simulator, the way solutions.md
# describes it. The answers of Questions 1, 4, and 15 to 17 are read from the
# clusters (a capture, Jaeger, the sidecar's metrics, Hubble), never from what
# setup chose.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
require_cluster2
for q in 1 4 15 16 17; do mkdir -p "${COURSE}/${q}"; done

# --- Question 1: whose address is it? ------------------------------------
addr="$(k1 -n "$CORE" get configmap ticket -o jsonpath='{.data.address}')"
owner=""
for c in "$C1" "$C2"; do
  owner="$(kc "$c" get pods -A -o jsonpath='{range .items[*]}{.status.podIP}{" "}{.spec.nodeName}{" "}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' |
    awk -v a="$addr" '$1 == a {print $2, $3}')"
  [[ -z "$owner" ]] || break
done
[[ -n "$owner" ]] || die "no Pod has the address ${addr}"
echo "${owner% *}" >"${COURSE}/1/node"
echo "${owner#* }" >"${COURSE}/1/pod"
# --cluster-cidr is a /16 and every node gets a /24 of it: 2^(24-16) nodes.
echo 256 >"${COURSE}/1/room"

# --- Question 2: ten addresses instead of two ----------------------------
nad=network-attachment-definitions.k8s.cni.cncf.io
conf="$(k1 -n "$PLANT" get "$nad" meters -o jsonpath='{.spec.config}')"
k1 -n "$PLANT" patch "$nad" meters --type merge -p "$(python3 -c '
import json, sys
print(json.dumps({"spec": {"config": sys.argv[1].replace("\"rangeEnd\": \"192.168.80.11\"", "\"rangeEnd\": \"" + sys.argv[2] + "\"")}}))' "$conf" "$METERS_LAST")" >/dev/null

# --- Question 3: the rule for port 8080 goes, the one for 9090 stays -----
k2 -n "$STORE" patch deployment uploader --type json -p '[{"op": "replace", "path": "/spec/template/spec/initContainers/0/command",
  "value": ["sh", "-c", "iptables -A OUTPUT -p tcp --dport 9090 -j REJECT --reject-with tcp-reset"]}]' >/dev/null
k2 -n "$STORE" rollout status deployment/uploader --timeout=300s >/dev/null

# --- Question 4: what probe's packets to echo carry ----------------------
# wire <context>: where the first SYN of probe's request to echo goes, as it leaves the Pod
wire() {
  # shellcheck disable=SC2016 # expanded by the Pod's shell
  kc "$1" -n "$CORE" exec deploy/probe -c shell -- sh -c '
    rm -f /tmp/syn
    tcpdump -ni eth0 -c 1 --immediate-mode "tcp[tcpflags] == tcp-syn and not port 53" >/tmp/syn 2>/dev/null &
    i=0
    while [ ! -s /tmp/syn ] && [ "$i" -lt 15 ]; do curl -s -o /dev/null -m 3 http://echo/hostname; i=$((i + 1)); done
    cat /tmp/syn' </dev/null | sed -n 's/.* > \([0-9.]*\)\.\([0-9]*\): Flags.*/\1:\2/p' | head -n 1
}
wire "$C1" >"${COURSE}/4/wire-a"
wire "$C2" >"${COURSE}/4/wire-b"
coverage "$C1" >"${COURSE}/4/coverage-a"
coverage "$C2" >"${COURSE}/4/coverage-b"

# --- Question 5: names for members that are not ready yet ----------------
k2 -n "$QUORUM" patch service quorum -p '{"spec": {"publishNotReadyAddresses": true}}' >/dev/null

# --- Question 6: one Route, three rules ----------------------------------
k1 -n "$WEB" apply -f - >/dev/null <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: shop
spec:
  parentRefs:
    - {name: front, namespace: ${EDGE}}
  hostnames: [shop.c2.test]
  rules:
    - matches:
        - path: {type: PathPrefix, value: /api}
      filters:
        - type: URLRewrite
          urlRewrite:
            path: {type: ReplacePrefixMatch, replacePrefixMatch: /}
      backendRefs:
        - {name: api, port: 80}
    - matches:
        - path: {type: Exact, value: /old}
      filters:
        - type: RequestRedirect
          requestRedirect:
            path: {type: ReplaceFullPath, replaceFullPath: /new}
            statusCode: 301
    - backendRefs:
        - {name: site, port: 80}
YAML

# --- Question 7: a rewrite in kbook2's Corefile --------------------------
new="$(mktemp)"
corefile | python3 -c '
import sys
out, done = [], False
for line in sys.stdin.read().splitlines():
    out.append(line)
    if not done and line.rstrip().endswith("{"):      # the server block .:53
        out.append("    rewrite name suffix .legacy.corp ." + sys.argv[1] + ".svc.cluster.local answer auto")
        done = True
print("\n".join(out))' "$LEGACY" >"$new"
set_corefile "$new"
rm -f "$new"

# --- Question 8: the same port name, and kbook2 prefers its own ----------
k2 -n "$SHOP" patch service stock --type json -p '[{"op": "replace", "path": "/spec/ports/0/name", "value": "http"}]' >/dev/null
k2 -n "$SHOP" annotate service stock service.cilium.io/affinity=local --overwrite >/dev/null

# --- Question 9: export reports, and give kbook the namespace ------------
k1 get namespace "$DATA" >/dev/null 2>&1 || k1 create namespace "$DATA" >/dev/null
k2 -n "$DATA" apply -f - >/dev/null <<YAML
apiVersion: multicluster.x-k8s.io/v1alpha1
kind: ServiceExport
metadata:
  name: reports
YAML

# --- Question 10: repair the pool chat, then split the Route -------------
k1 -n "$LLM" patch inferencepools.inference.networking.k8s.io chat --type merge \
  -p '{"spec": {"selector": {"matchLabels": {"app": "chat"}}, "targetPorts": [{"number": 8000}]}}' >/dev/null
k1 -n "$LLM" apply -f - >/dev/null <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: chat
spec:
  parentRefs:
    - {name: llm-gw}
  rules:
    - matches:
        - path: {type: PathPrefix, value: /v1}
      backendRefs:
        - {group: inference.networking.k8s.io, kind: InferencePool, name: chat, weight: 4}
        - {group: inference.networking.k8s.io, kind: InferencePool, name: chat-v2, weight: 1}
YAML

# --- Question 11: who may ask records for what ---------------------------
k1 -n "$CLINIC" apply -f - >/dev/null <<YAML
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: records
spec:
  selector:
    matchLabels: {app: records}
  action: ALLOW
  rules:
    - from:
        - source: {principals: ["cluster.local/ns/${CLINIC}/sa/doctor"]}
      to:
        - operation: {methods: ["GET", "POST"], paths: ["/patients/*"]}
    - from:
        - source: {principals: ["cluster.local/ns/${CLINIC}/sa/nurse"]}
      to:
        - operation: {methods: ["GET"], paths: ["/patients/*"]}
    - from:
        - source: {namespaces: ["${AUDIT}"]}
      to:
        - operation: {methods: ["GET"], paths: ["/audit"]}
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: records-sealed
spec:
  selector:
    matchLabels: {app: records}
  action: DENY
  rules:
    - to:
        - operation: {paths: ["/patients/sealed/*"]}
YAML

# --- Question 12: the reporter of the other cluster ----------------------
k1 -n "$VAULT" apply -f - >/dev/null <<YAML
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: vault-${N2}
spec:
  endpointSelector:
    matchLabels: {app: vault}
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: reporter
            io.cilium.k8s.policy.cluster: ${N2}
      toPorts:
        - ports:
            - {port: "8080", protocol: TCP}
YAML

# --- Question 13: mutual TLS only, but for one port ----------------------
k1 -n "$PAY" delete destinationrules.networking.istio.io ledger --ignore-not-found >/dev/null
k1 -n "$PAY" apply -f - >/dev/null <<YAML
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
spec:
  mtls: {mode: STRICT}
---
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: ledger
spec:
  selector:
    matchLabels: {app: ledger}
  mtls: {mode: STRICT}
  portLevelMtls:
    9090: {mode: PERMISSIVE}
YAML

# --- Question 14: TLS from the Gateway to archive ------------------------
k1 -n "$ARCHIVE" apply -f - >/dev/null <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata:
  name: archive
spec:
  targetRefs:
    - {group: "", kind: Service, name: archive}
  validation:
    hostname: archive.c2.internal
    caCertificateRefs:
      - {group: "", kind: ConfigMap, name: archive-ca}
YAML

# --- Question 15: trace every request, then read a trace -----------------
k1 -n "$QUOTES" apply -f - >/dev/null <<YAML
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: tracing
spec:
  tracing:
    - providers:
        - name: ${PROVIDER}
      randomSamplingPercentage: 100
YAML
# rates_calls: "<caller> <calls>", the service whose spans are the parents of
# the most rates spans in one trace, once three traces agree on the number
rates_calls() {
  jaeger "rates.${QUOTES}" | python3 -c '
import collections, json, sys
spans = {}
for rs in json.load(sys.stdin)["result"]["resourceSpans"]:
    svc = next((a["value"].get("stringValue", "") for a in rs["resource"]["attributes"] if a["key"] == "service.name"), "")
    for ss in rs["scopeSpans"]:
        for s in ss["spans"]:
            spans[s["spanId"]] = (svc, s.get("parentSpanId"), s["traceId"])
calls = collections.Counter()
for svc, parent, trace in spans.values():
    if svc.startswith("rates.") and parent in spans and not spans[parent][0].startswith("rates."):
        calls[(trace, spans[parent][0])] += 1
most = max(calls.values())
top = [caller for (trace, caller), n in calls.items() if n == most]
assert most > 1 and len(top) >= 3 and len(set(top)) == 1
print(top[0].split(".")[0], most)' 2>/dev/null
}
wait_for "three traces in Jaeger that show who calls rates" 300 rates_calls
found="$(rates_calls)"
echo "${found% *}" >"${COURSE}/15/caller"
echo "${found#* }" >"${COURSE}/15/calls"

# --- Question 16: what fx's sidecar counts -------------------------------
# desks: "<busiest> <failing> <status>" from istio_requests_total, once the busiest desk has asked 30 times
desks() {
  local ip
  ip="$(k1 -n "$FX" get pods -l app=fx -o jsonpath='{.items[0].status.podIP}')"
  sh_in "$C1" "$CORE" probe curl -s -m 5 "http://${ip}:15020/stats/prometheus" | python3 -c '
import collections, re, sys
total, errors = collections.Counter(), {}
for line in sys.stdin:
    if not line.startswith("istio_requests_total{") or "reporter=\"destination\"" not in line:
        continue
    who = re.search(r"source_workload=\"([^\"]*)\"", line).group(1)
    code = re.search(r"response_code=\"([^\"]*)\"", line).group(1)
    if not who.startswith("desk-"):
        continue
    n = float(line.rsplit(" ", 1)[1])
    total[who] += n
    if code != "200":
        errors[who] = code
(busiest, n), = total.most_common(1)
(failing, code), = errors.items()
assert n >= 30
print(busiest, failing, code)' 2>/dev/null
}
wait_for "fx's sidecar to have counted the desks' requests" 300 desks
read -r busiest failing code <<<"$(desks)"
echo "$busiest" >"${COURSE}/16/busiest"
echo "$failing" >"${COURSE}/16/failing"
echo "$code" >"${COURSE}/16/status"

# --- Question 17: who knocks at vault, and where -------------------------
# knocker: "<namespace>/<deployment> <port>" of the refused flows to vault that are not for its HTTP port
knocker() {
  local pod node agent
  pod="$(k1 -n "$VAULT" get pods -l app=vault -o jsonpath='{.items[0].metadata.name}')"
  node="$(k1 -n "$VAULT" get pod "$pod" -o jsonpath='{.spec.nodeName}')"
  agent="$(k1 -n kube-system get pods -l k8s-app=cilium --field-selector "spec.nodeName=${node}" -o name)"
  k1 -n kube-system exec "$agent" -c cilium-agent -- hubble observe --to-pod "${VAULT}/${pod}" --verdict DROPPED \
    --last 500 -o json 2>/dev/null </dev/null | python3 -c '
import json, re, sys
found = set()
for line in sys.stdin:
    try:
        f = json.loads(line)["flow"]
    except (ValueError, KeyError):
        continue
    src, port = f.get("source", {}), f.get("l4", {}).get("TCP", {}).get("destination_port")
    if src.get("namespace") == sys.argv[1] and port and port != 8080:
        found.add((re.sub(r"-[a-z0-9]+-[a-z0-9]+$", "", src.get("pod_name", "")), port))
(name, port), = found
print(sys.argv[1] + "/" + name, port)' "$OPS" 2>/dev/null
}
wait_for "Hubble to show the refused flows to vault" 300 knocker
found="$(knocker)"
echo "${found% *}" >"${COURSE}/17/visitor"
echo "${found#* }" >"${COURSE}/17/port"

# --- wait until every question holds -------------------------------------
for q in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17; do
  wait_for "question ${q} to hold" 600 "q${q}"
done
info "Every question is solved. Score with: make mock-score EXAM=ckne2"
