#!/usr/bin/env bash
# Score the Part IX simulator. Read-only. One check per question (all or
# nothing), then the weighted score against the pass mark.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

C=$COURSE
PARTNER_URL="http://${PARTNER_IP}:8080/hostname"
METADATA_URL="http://${METADATA_IP}/hostname"
ok() { [[ "$(status "$@")" == 200 ]]; }
none() { [[ "$(status "$@")" == 000 ]]; }
code() { local want=$1; shift; [[ "$(status "$@")" == "$want" ]]; }

q1() {
  [[ -n "$(kubectl -n p9-shop get networkpolicies -o name 2>/dev/null)" ]] || return 1
  [[ -z "$(kubectl -n p9-shop get ciliumnetworkpolicies -o name 2>/dev/null)" ]] || return 1
  ok p9-shop/web http://api.p9-shop/hostname || return 1
  ok p9-shop/api http://db.p9-shop/hostname || return 1
  none p9-shop/web http://db.p9-shop/hostname || return 1
  none p9-shop/db http://api.p9-shop/hostname || return 1
  none p9-dev/tester http://api.p9-shop/hostname || return 1
  resolves p9-shop/web kubernetes.default.svc.cluster.local || return 1
  resolves p9-shop/db kubernetes.default.svc.cluster.local || return 1
  none p9-shop/web "$PARTNER_URL" || return 1
  none p9-shop/api "$PARTNER_URL"
}
q2() {
  [[ "$(kubectl -n p9-pay get networkpolicies -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)" == ledger-ingress ]] || return 1
  [[ "$(kubectl get namespace p9-ops -o jsonpath='{.metadata.labels.team}' 2>/dev/null)" == operations ]] || return 1
  ok p9-ops/monitor http://ledger.p9-pay/hostname || return 1
  none p9-ops/backup http://ledger.p9-pay/hostname || return 1
  none p9-dev/tester http://ledger.p9-pay/hostname
}
q3() {
  kubectl -n p9-web get ciliumnetworkpolicy catalog >/dev/null 2>&1 || return 1
  ok p9-web/frontend http://catalog.p9-web/hostname || return 1
  ok p9-web/frontend http://catalog.p9-web/clientip || return 1
  code 403 p9-web/frontend http://catalog.p9-web/hostname -X POST || return 1
  code 403 p9-web/frontend 'http://catalog.p9-web/echo?msg=p9' || return 1
  none p9-web/scraper http://catalog.p9-web/hostname
}
q4() {
  kubectl get ciliumclusterwidenetworkpolicy block-metadata -o json 2>/dev/null | python3 -c '
import json, sys
sel = json.dumps(json.load(sys.stdin)["spec"].get("endpointSelector") or {})
sys.exit(0 if "namespace.labels.trust" in sel and "low" in sel else 1)' || return 1
  none p9-dev/tester "$METADATA_URL" || return 1
  none p9-guest/guest "$METADATA_URL" || return 1
  ok p9-dev/tester "$PARTNER_URL" || return 1
  ok p9-guest/guest "$PARTNER_URL" || return 1
  resolves p9-guest/guest kubernetes.default.svc.cluster.local || return 1
  ok p9-ops/monitor "$METADATA_URL"
}
all_agents_wireguard() {
  local p n=0
  for p in $(kubectl -n kube-system get pods -l k8s-app=cilium -o name); do
    [[ "$(kubectl -n kube-system exec "$p" -c cilium-agent -- cilium-dbg encrypt status 2>/dev/null | head -1)" == *Wireguard* ]] || return 1
    n=$((n + 1))
  done
  ((n == 3))
}
q5() {
  local key
  all_agents_wireguard || return 1
  key="$(kubectl get ciliumnode "$W2" -o jsonpath='{.metadata.annotations.network\.cilium\.io/wg-pub-key}' 2>/dev/null)"
  [[ -n "$key" && "$(tr -d '[:space:]' <"${C}/5/peer-key" 2>/dev/null)" == "$key" ]]
}
# in_mesh <namespace> <app>: every Pod of the Deployment runs Istio's sidecar and is Ready.
in_mesh() {
  kubectl -n "$1" get pods -l app="$2" -o json 2>/dev/null | python3 -c '
import json, sys
pods = [p for p in json.load(sys.stdin)["items"] if not p["metadata"].get("deletionTimestamp")]
assert pods
for p in pods:
    names = [c["name"] for c in p["spec"].get("containers", []) + p["spec"].get("initContainers", [])]
    assert "istio-proxy" in names
    assert any(c["type"] == "Ready" and c["status"] == "True" for c in p["status"].get("conditions", []))' 2>/dev/null
}
q6() {
  in_mesh p9-bank teller && in_mesh p9-bank ledger || return 1
  kubectl -n p9-bank get peerauthentications -o json 2>/dev/null | python3 -c '
import json, sys
ok = [p for p in json.load(sys.stdin)["items"]
      if not (p["spec"].get("selector") or {}).get("matchLabels")
      and (p["spec"].get("mtls") or {}).get("mode") == "STRICT"]
sys.exit(0 if ok else 1)' || return 1
  ok p9-bank/teller http://ledger.p9-bank/hostname || return 1
  none p9-dev/tester http://ledger.p9-bank/hostname
}
store_addr() { kubectl -n p9-store get gateway store -o jsonpath='{.status.addresses[0].value}' 2>/dev/null; }
# served_hours <address>: the validity of the certificate the Gateway sends for store.p9.test, in hours
served_hours() {
  docker exec "$CLIENT" sh -c "openssl s_client -connect $1:443 -servername store.p9.test </dev/null 2>/dev/null |
    openssl x509 -noout -startdate -enddate" 2>/dev/null | python3 -c '
import sys, datetime
d = dict(l.strip().split("=", 1) for l in sys.stdin if "=" in l)
f = "%b %d %H:%M:%S %Y %Z"
a, b = (datetime.datetime.strptime(d[k], f) for k in ("notBefore", "notAfter"))
print(round((b - a).total_seconds() / 3600))' 2>/dev/null
}
q7() {
  local addr body served secret
  kubectl -n p9-store get certificates -o json 2>/dev/null | python3 -c '
import json, sys
ok = [c for c in json.load(sys.stdin)["items"] if c["spec"].get("secretName") == "store-tls"
      and c["spec"]["issuerRef"].get("kind") == "ClusterIssuer" and c["spec"]["issuerRef"]["name"] == "p9-ca"]
sys.exit(0 if ok else 1)' || return 1
  addr="$(store_addr)"
  [[ -n "$addr" ]] || return 1
  body="$(docker exec "$CLIENT" curl -sf -m 5 --cacert /tmp/ca.crt --resolve "store.p9.test:443:${addr}" https://store.p9.test/hostname 2>/dev/null)"
  [[ "$body" == web-* ]] || return 1
  body="$(docker exec "$CLIENT" curl -sf -m 5 -H 'Host: store.p9.test' "http://${addr}/hostname" 2>/dev/null)"
  [[ "$body" == web-* ]] || return 1
  [[ "$(served_hours "$addr")" == 1440 ]] || return 1
  served="$(docker exec "$CLIENT" sh -c "openssl s_client -connect ${addr}:443 -servername store.p9.test </dev/null 2>/dev/null | openssl x509 -noout -serial" 2>/dev/null)"
  secret="$(kubectl -n p9-store get secret store-tls -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d 2>/dev/null | openssl x509 -noout -serial 2>/dev/null)"
  [[ -n "$served" && "$served" == "$secret" ]]
}
token() { tr -d '[:space:]' <"${C}/8/$1.jwt"; }
q8() {
  local u=http://payroll.p9-hr/hostname
  ok p9-hr/portal "$u" || return 1
  code 403 p9-hr/portal "$u" -X POST || return 1
  code 403 p9-hr/intern "$u" || return 1
  code 403 p9-dev/tester "$u" || return 1
  ok p9-dev/tester "$u" -H "Authorization: Bearer $(token finance)" || return 1
  ok p9-dev/tester "$u" -X POST -H "Authorization: Bearer $(token finance)" || return 1
  code 403 p9-dev/tester "$u" -H "Authorization: Bearer $(token staff)" || return 1
  code 401 p9-dev/tester "$u" -H "Authorization: Bearer $(token forged)" || return 1
  code 401 p9-dev/tester "$u" -H "Authorization: Bearer $(token expired)"
}

check_weighted 1 14 "p9-shop (NetworkPolicies only): web reaches api, api reaches db, nothing else between them or from p9-dev; web and db resolve names; web and api reach nothing outside" \
  "a default deny for both directions, DNS egress to kube-dns, and an allow at both ends of each connection, on port 8080" q1
check_weighted 2 10 "p9-pay: ledger-ingress (the only policy) lets p9-ops' monitor reach ledger, but not backup or p9-dev's tester; p9-ops keeps team=operations" \
  "compare the policy's namespaceSelector with p9-ops' labels, and its port with ledger's container port" q2
check_weighted 3 12 "p9-web: CiliumNetworkPolicy catalog lets frontend GET /hostname and /clientip (others 403); scraper gets no answer" \
  "toPorts with rules.http: method and path for each request; Cilium answers 403 for HTTP it refuses" q3
check_weighted 4 12 "block-metadata (selecting namespace label trust=low): Pods in those namespaces cannot reach ${METADATA_IP} but still reach the partner and DNS; p9-ops still reaches it" \
  "egressDeny with toCIDR, and enableDefaultDeny: {egress: false} so the rest stays open" q4
check_weighted 5 12 "every Cilium agent encrypts with WireGuard, and ${C}/5/peer-key holds kbook-worker2's public key" \
  "helm upgrade with encryption.enabled and encryption.type=wireguard, restart the agents; the key is an annotation on the CiliumNode" q5
check_weighted 6 10 "p9-bank: teller and ledger run sidecars, a namespace-wide PeerAuthentication is STRICT, teller reaches ledger, p9-dev's tester does not" \
  "restart the Deployments after the namespace label; PeerAuthentication without selector" q6
check_weighted 7 16 "p9-store: store.p9.test answers over HTTPS (trusted by p9-ca) and HTTP; the served certificate is store-tls, from a Certificate issued by ClusterIssuer p9-ca, valid 1440h" \
  "an HTTPS listener with certificateRefs store-tls, and cert-manager annotations (cluster-issuer, duration) on the Gateway" q7
check_weighted 8 14 "p9-hr: payroll answers portal's GETs and any request with a finance token; portal's POSTs, intern, staff.jwt, no token: 403; forged and expired tokens: 401" \
  "RequestAuthentication with the issuer and jwks.json, and an AuthorizationPolicy with two rules: principals + GET, and requestPrincipals + a when on groups" q8

echo
report_elapsed "${STATE}/start" "$EXAM_MINUTES"
KBOOK_PASS_PERCENT=$EXAM_PASS_PERCENT finish_checks
