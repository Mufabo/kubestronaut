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

t1() {
  [[ "$(http_status ch65-shop/web http://api/hostname)" == 200 ]] &&
    [[ "$(http_status ch65-shop/web 'http://api/echo?msg=hi')" == 200 ]] &&
    [[ "$(http_status ch65-shop/web http://api/clientip)" == 403 ]] &&
    [[ "$(http_status ch65-shop/web -X POST http://api/echo)" == 403 ]] &&
    ! answers ch65-shop/stranger http://api/hostname
}
t2() {
  answers ch65-shop/api http://api.partner.example:8080/hostname &&
    ! answers ch65-shop/api http://other.partner.example:8080/hostname &&
    ! answers ch65-shop/api "http://${METADATA_IP}:8080/hostname" &&
    resolves ch65-shop/api kubernetes.default.svc.cluster.local
}
t3() {
  local out
  out="$(kubectl -n ch65-ops exec deploy/backup -c shell -- curl -sk --max-time 3 https://kubernetes.default.svc/version 2>/dev/null)"
  [[ "$out" == *'"gitVersion"'* ]] && ! answers ch65-ops/backup "http://${PARTNER_IP}:8080/hostname"
}
t4() {
  kubectl get ciliumclusterwidenetworkpolicy block-metadata >/dev/null 2>&1 &&
    ! answers ch65-ops/monitor "http://${METADATA_IP}:8080/hostname" &&
    answers ch65-ops/monitor "http://${PARTNER_IP}:8080/hostname" &&
    ! answers ch65-shop/stranger "http://${METADATA_IP}:8080/hostname" &&
    answers ch65-shop/stranger "http://${PARTNER_IP}:8080/hostname" &&
    answers ch65-dev/tester "http://${METADATA_IP}:8080/hostname"
}
t5() {
  kubectl -n ch65-ops get ciliumnetworkpolicy reports-egress -o json 2>/dev/null | python3 -c '
import json, sys
rules = json.load(sys.stdin)["spec"].get("egress", [])
assert any(f.get("matchName") == "files.partner.example" for r in rules for f in r.get("toFQDNs", []))
assert not any(r.get("toCIDR") or r.get("toCIDRSet") or r.get("toEntities") for r in rules)' 2>/dev/null &&
    answers ch65-ops/reports http://files.partner.example:8080/hostname &&
    ! answers ch65-ops/reports http://other.partner.example:8080/hostname
}

check 1 "web may only GET /hostname and /echo on api (others get 403); stranger gets no answer" \
  "a CiliumNetworkPolicy with toPorts rules.http; a path is a regular expression matched against the path and its query string" t1
check 2 "api reaches api.partner.example:8080 by name and nothing else outside; it still resolves cluster names" \
  "toFQDNs matchName, plus a dns rule on the CoreDNS port so that the lookups go through the DNS proxy" t2
check 3 "backup reaches the Kubernetes API server, but not 172.18.65.10" \
  "toEntities: kube-apiserver on port 6443 (an address rule never matches it), plus DNS" t3
check 4 "block-metadata denies 172.18.65.254 to ch65-shop and ch65-ops without isolating them; ch65-dev is unaffected" \
  "a CiliumClusterwideNetworkPolicy with egressDeny, enableDefaultDeny.egress false, and a namespace selector" t4
check 5 "reports reaches files.partner.example:8080 through reports-egress, by name only, and not other.partner.example" \
  "hubble observe --from-pod ch65-ops/reports --type l7 shows no DNS lookups: they never pass the DNS proxy" t5
finish_checks
