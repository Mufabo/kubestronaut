#!/usr/bin/env bash
# Reference solution for the Chapter 71 lab (used by the test loop).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

# Task 2, before the agents restart and forget their flows: who is denied, and
# whose connections legacy-access allows.
# It reads to the end (no early exit): with pipefail, a broken pipe would fail it.
client_of() { python3 -c '
import json, sys
found = ""
for line in sys.stdin:
    f = json.loads(line).get("flow", {})
    app = [l[8:] for l in f.get("source", {}).get("labels", []) if l.startswith("k8s:app=")]
    names = [p.get("name") for p in f.get("ingress_allowed_by", [])]
    if app and (sys.argv[1] == "" or sys.argv[1] in names):
        found = app[0]
print(found)' "$1"; }
denied() { flows --to-pod "${BANK}/db" --verdict DROPPED --last 10 | client_of "" | grep . >"${LAB_ANSWERS}/denied"; }
legacy() { flows --to-pod "${BANK}/db" --type policy-verdict --verdict FORWARDED --last 100 | client_of legacy-access | grep . >"${LAB_ANSWERS}/legacy"; }
wait_for "a denied connection to db" 90 denied
wait_for "a connection that legacy-access allows" 90 legacy

# Tasks 1 and 3: the export and the redaction, both in Cilium's Helm values, so
# that a later upgrade keeps them.
values="$(mktemp)"
cat >"$values" <<'YAML'
hubble:
  redact:
    enabled: true
    http:
      urlQuery: true
  export:
    dynamic:
      enabled: true
      config:
        content:
          - name: denied
            filePath: /var/run/cilium/hubble/denied.log
            fieldMask:
              - time
              - verdict
              - drop_reason_desc
              - source.namespace
              - source.pod_name
              - destination.namespace
              - destination.pod_name
              - l4.TCP.destination_port
            includeFilters:
              - verdict: [DROPPED]
                destination_pod: ["ch71-bank/"]
YAML
helm upgrade cilium "${CHART[@]}" --reuse-values -f "$values" --timeout 10m >/dev/null
rm -f "$values"
kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null

# Task 4: access logs for failed requests, and the flags of the three services.
telemetry() {
  kubectl -n "$SHOP" apply -f - <<'YAML'
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata: {name: access-logs}
spec:
  accessLogging:
    - providers: [{name: envoy}]
      filter: {expression: "response.code >= 500"}
YAML
}
wait_for "istiod to accept the Telemetry" 60 telemetry
flags() {
  kubectl -n "$SHOP" logs deploy/loadgen -c istio-proxy --since=60s | python3 -c '
import json, sys
got = {}
for line in sys.stdin:
    if line.startswith("{"):
        r = json.loads(line)
        got[r["authority"]] = r["response_flags"]
assert set(got) == {"pay", "mail", "search"}
for k, v in sorted(got.items()):
    print(k, v)' >"${LAB_ANSWERS}/flags" 2>/dev/null
}
wait_for "a failed request to each of the three services" 120 flags

# Task 5: CoreDNS logs what fails; the client address leads to the Pod.
new="$(mktemp)"
corefile | python3 -c '
import sys
s = sys.stdin.read()
print(s.replace("    errors\n", "    errors\n    log . {\n        class denial error\n    }\n", 1), end="")' >"$new"
set_corefile "$new"
rm -f "$new"
tunnel() {
  local ip
  ip="$(kubectl -n kube-system logs -l k8s-app=kube-dns --tail=400 | sed -n 's/^\[INFO\] \([0-9.]*\):.*exfil\.example\..*/\1/p' | tail -1)"
  [[ -n "$ip" ]] || return 1
  kubectl -n "$BANK" get pods -o json | IP="$ip" python3 -c '
import json, os, sys
for p in json.load(sys.stdin)["items"]:
    if p["status"].get("podIP") == os.environ["IP"]:
        print(p["metadata"]["labels"]["app"])' | grep . >"${LAB_ANSWERS}/tunnel"
}
wait_for "a tunnel query in CoreDNS's log" 90 tunnel

all() { t1 && t2 && t3 && t4 && t5; }
wait_for "every task to pass" 240 all
