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

# policy <name> <python>   run the python on the NetworkPolicy's JSON (as s = its spec)
policy() {
  kubectl -n ch64-shop get networkpolicy "$1" -o json 2>/dev/null | python3 -c "import json, sys
s = json.load(sys.stdin)['spec']
$2" 2>/dev/null
}

t1() {
  local d
  policy default-deny '
assert not s["podSelector"].get("matchLabels") and not s["podSelector"].get("matchExpressions")
assert sorted(s["policyTypes"]) == ["Egress", "Ingress"]
assert not s.get("ingress") and not s.get("egress")' || return 1
  policy allow-dns '
assert not s["podSelector"].get("matchLabels") and not s["podSelector"].get("matchExpressions")
assert s["policyTypes"] == ["Egress"]
r, = s["egress"]
assert r["to"] and all(p.get("namespaceSelector") == {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}}
                       and p.get("podSelector") == {"matchLabels": {"k8s-app": "kube-dns"}} for p in r["to"])
assert sorted((p.get("protocol", "TCP"), p.get("port")) for p in r["ports"]) == [("TCP", 53), ("UDP", 53)]' || return 1
  for d in web api db stranger; do resolves "ch64-shop/$d" kubernetes.default.svc.cluster.local || return 1; done
  ! reach ch64-shop/stranger web
}
t2() {
  reach ch64-shop/web api && reach ch64-shop/api db &&
    ! reach ch64-shop/web db && ! reach ch64-shop/stranger api && ! reach ch64-shop/stranger db
}
t3() {
  local s
  for s in web api db; do
    reach ch64-ops/monitor "$s" && ! reach ch64-ops/intruder "$s" && ! reach ch64-dev/monitor "$s" || return 1
  done
}
t4() {
  reach_url ch64-shop/api "http://${PARTNER_IP}:8080/" && ! reach_url ch64-shop/api "http://${OTHER_IP}:8080/"
}
t5() {
  kubectl -n ch64-shop get networkpolicy api-reports >/dev/null 2>&1 || return 1
  [[ "$(kubectl get namespace ch64-ops -o jsonpath='{.metadata.labels}' 2>/dev/null)" == '{"kubernetes.io/metadata.name":"ch64-ops"}' ]] || return 1
  reach ch64-ops/reports api && ! reach ch64-ops/intruder api
}

check 1 "default-deny isolates every ch64-shop Pod both ways; allow-dns lets them query CoreDNS on 53 (UDP and TCP) only; every Pod resolves names; stranger cannot reach web" \
  "podSelector: {} with policyTypes [Ingress, Egress]; a to entry with namespaceSelector kube-system AND podSelector k8s-app=kube-dns" t1
check 2 "web reaches api and api reaches db; web does not reach db; stranger reaches neither" \
  "two policies per flow: egress on the caller, ingress on the callee, on the Pods' ports" t2
check 3 "the monitor in ch64-ops reaches web, api, and db; intruder in ch64-ops and the monitor in ch64-dev reach none" \
  "one from entry with namespaceSelector and podSelector together; port: http is 8080 on web and api, 5432 on db" t3
check 4 "api reaches 172.18.64.10:8080 but not 172.18.64.20:8080" \
  "an egress rule with ipBlock cidr 172.18.64.0/24, except [172.18.64.20/32], port 8080" t4
check 5 "reports in ch64-ops reaches api, intruder still does not; api-reports still exists and ch64-ops keeps its labels" \
  "kubectl get namespace ch64-ops --show-labels; a policy port is the Pod's port, not the Service's" t5
finish_checks
