#!/usr/bin/env bash
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster

ns=ch57-gateway
in_cidr() { python3 -c 'import ipaddress,sys; sys.exit(ipaddress.ip_address(sys.argv[1]) not in ipaddress.ip_network(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
gw_addr() { kubectl -n "$ns" get gateway shop -o jsonpath='{.status.addresses[0].value}' 2>/dev/null; }
# get <host> <path> [curl options...]   the body the Gateway answers for the host and path, from outside
get() {
  local host=$1 path=$2 addr; shift 2
  addr="$(gw_addr)"
  [[ -n "$addr" ]] || return 1
  docker exec ch57-outside curl -s --max-time 3 -H "Host: ${host}" "$@" "http://${addr}${path}" 2>/dev/null
}
# route_ok <kind> <name>   the route is accepted by the Gateway shop and all its references resolve
route_ok() {
  local c
  c="$(kubectl -n "$ns" get "$1" "$2" -o jsonpath='{range .status.parents[?(@.parentRef.name=="shop")].conditions[*]}{.type}={.status} {end}' 2>/dev/null)"
  [[ "$c" == *"Accepted=True"* && "$c" == *"ResolvedRefs=True"* ]]
}
# weights   "name:weight" of the backends of the storefront rule without matches, sorted
weights() {
  kubectl -n "$ns" get httproute storefront -o json 2>/dev/null | python3 -c '
import json, sys
for rule in json.load(sys.stdin)["spec"].get("rules", []):
    matches = rule.get("matches") or []
    plain = all(set(m) <= {"path"} and m.get("path", {"type": "PathPrefix", "value": "/"}) == {"type": "PathPrefix", "value": "/"} for m in matches)
    if plain:
        print(" ".join(sorted("%s:%s" % (b["name"], b.get("weight", 1)) for b in rule.get("backendRefs", []))))'
}

t1() {
  local spec addr
  spec="$(kubectl -n "$ns" get gateway shop -o jsonpath='{.spec.gatewayClassName} {.spec.listeners[*].name} {.spec.listeners[0].protocol} {.spec.listeners[0].port} {.spec.listeners[0].allowedRoutes.namespaces.from}' 2>/dev/null)"
  [[ "$spec" == "cilium http HTTP 80 All" ]] || return 1
  [[ "$(kubectl -n "$ns" get gateway shop -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)" == True ]] || return 1
  addr="$(gw_addr)"
  [[ -n "$addr" ]] && in_cidr "$addr" 172.18.57.16/28
}
t2() {
  local _ got v1=0
  route_ok httproute storefront || return 1
  [[ " $(kubectl -n "$ns" get httproute storefront -o jsonpath='{.spec.hostnames[*]}' 2>/dev/null) " == *" shop.example "* ]] || return 1
  [[ "$(weights)" == *"web-v1:90 web-v2:10"* ]] || return 1
  for _ in 1 2 3 4 5; do [[ "$(get shop.example /hostname -H 'x-canary: yes')" == web-v2-* ]] || return 1; done
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    got="$(get shop.example /hostname)"
    [[ "$got" == web-v1-* || "$got" == web-v2-* ]] || return 1
    [[ "$got" == web-v1-* ]] && v1=$((v1 + 1))
  done
  ((v1 > 0))
}
t3() {
  [[ "$(get shop.example /beta/hostname)" == web-v2-* ]] && [[ "$(get shop.example '/beta/echo?msg=rewritten')" == rewritten ]]
}
t4() {
  local head
  route_ok httproute legacy || return 1
  head="$(get old.shop.example /cart -i | tr -d '\r')"
  [[ "$(head -1 <<<"$head")" == "HTTP/1.1 301"* ]] &&
    [[ "$(sed -n 's/^location: //Ip' <<<"$head")" =~ ^http://shop\.example(:80)?/cart$ ]]
}
t5() {
  route_ok httproute api &&
    [[ "$(kubectl -n "$ns" get httproute api -o jsonpath='{.spec.rules[*].backendRefs[*].namespace}/{.spec.rules[*].backendRefs[*].name}' 2>/dev/null)" == ch57-backend/api ]] &&
    [[ "$(get api.shop.example /hostname)" == api-* ]]
}
t6() {
  local addr out
  route_ok grpcroute health || return 1
  addr="$(gw_addr)"
  [[ -n "$addr" ]] || return 1
  out="$(docker exec ch57-outside grpcurl -plaintext -max-time 3 -import-path /tmp -proto health.proto \
    -authority grpc.shop.example "${addr}:80" grpc.health.v1.Health/Check 2>/dev/null)"
  [[ "$out" == *'"status": "SERVING"'* ]]
}

check 1 "Gateway shop (class cilium) has one HTTP listener http on port 80 for Routes from all namespaces, is Programmed, and has an address from 172.18.57.16/28" \
  "gatewayClassName: cilium; listeners: [{name: http, protocol: HTTP, port: 80, allowedRoutes: {namespaces: {from: All}}}]" t1
check 2 "HTTPRoute storefront (shop.example) sends x-canary: yes to web-v2, and everything else to web-v1 (weight 90) and web-v2 (weight 10)" \
  "One rule with matches: [{headers: [{name: x-canary, value: \"yes\"}]}], and one without matches with two weighted backendRefs" t2
check 3 "shop.example/beta/... reaches web-v2 with /beta removed from the path" \
  "A rule matching PathPrefix /beta with a URLRewrite filter: path {type: ReplacePrefixMatch, replacePrefixMatch: /}" t3
check 4 "HTTPRoute legacy answers old.shop.example with a 301 redirect to shop.example, same path" \
  "A rule with a RequestRedirect filter: {hostname: shop.example, statusCode: 301}" t4
check 5 "HTTPRoute api (api.shop.example) in ch57-gateway sends traffic to the Service api in ch57-backend" \
  "A backendRef with namespace: ch57-backend needs a ReferenceGrant in ch57-backend; see the route's ResolvedRefs condition" t5
check 6 "GRPCRoute health (grpc.shop.example) sends grpc.health.v1.Health calls to the Service grpc (port 5000) in ch57-backend, which answers SERVING" \
  "matches: [{method: {service: grpc.health.v1.Health}}]; the ReferenceGrant must allow GRPCRoutes too" t6
finish_checks
