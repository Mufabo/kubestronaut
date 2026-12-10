#!/usr/bin/env bash
# Score the Part VIII simulator. Read-only. One check per question (all or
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
k() { kubectl --context "kind-${CLUSTER_NAME}" "$@"; }
in_cidr() { python3 -c 'import ipaddress,sys; sys.exit(ipaddress.ip_address(sys.argv[1]) not in ipaddress.ip_network(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
outside() { docker exec "$CLIENT" curl -s -m 3 "$1" 2>/dev/null; }
node_ip() { k get node "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null; }
lb_ip() { k -n "$1" get service "$2" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null; }
labelled() { k get nodes -l "$1" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null; }
# json <args...> -- <python>   run the python on the JSON of a kubectl get (as d); exit status is the result
json() {
  local args=() code
  while [[ $1 != -- ]]; do args+=("$1"); shift; done
  code=$2
  k get "${args[@]}" -o json 2>/dev/null | python3 -c "import json, sys
d = json.load(sys.stdin)
$code" 2>/dev/null
}
# sessions   the addresses of the router's Established BGP peers, sorted
sessions() {
  router 'show bgp summary json' | python3 -c '
import json, sys
peers = json.load(sys.stdin).get("ipv4Unicast", {}).get("peers", {})
print(" ".join(sorted(a for a, p in peers.items() if p.get("state") == "Established")))' 2>/dev/null
}
mesh() { k -n p8-mesh exec deploy/client -c main -- curl -s -m 5 "$@" 2>/dev/null; }
# slow_cut   a 3-second request to web ends with 504 in under 2.5 seconds
slow_cut() {
  local out
  out="$(mesh 'http://web/shell?cmd=sleep%203' -o /dev/null -w '%{http_code} %{time_total}')"
  [[ "${out% *}" == 504 ]] && python3 -c 'import sys; sys.exit(float(sys.argv[1]) >= 2.5)' "${out#* }" 2>/dev/null
}

q1() {
  local ip workers
  workers="$(node_ip "${CLUSTER_NAME}-worker") $(node_ip "${CLUSTER_NAME}-worker2")"
  [[ "$(labelled p8-bgp=peer)" == "${CLUSTER_NAME}-worker ${CLUSTER_NAME}-worker2" ]] || return 1
  json ciliumbgpclusterconfigs.cilium.io p8 -- '
s = d["spec"]
assert s["nodeSelector"]["matchLabels"] == {"p8-bgp": "peer"}
i, = s["bgpInstances"]
p, = i["peers"]
assert i["localASN"] == 65080 and p["peerAddress"] == "172.18.80.254" and p["peerASN"] == 65000 and p["peerConfigRef"]["name"] == "p8"' || return 1
  json ciliumbgppeerconfigs.cilium.io p8 -- '
assert any(f["afi"] == "ipv4" and f["safi"] == "unicast" and f.get("advertisements", {}).get("matchLabels") == {"advertise": "p8"} for f in d["spec"]["families"])' || return 1
  json ciliumloadbalancerippools.cilium.io p8-bgp-pool -- '
s = d["spec"]
assert [b.get("cidr") for b in s["blocks"]] == ["10.80.0.0/24"] and s["serviceSelector"]["matchLabels"] == {"exposure": "bgp"}' || return 1
  json -n p8-edge service shop-lb -- '
assert d["metadata"]["labels"]["exposure"] == "bgp" and d["spec"]["type"] == "LoadBalancer"
assert d["spec"]["selector"] == {"app": "shop"} and [p["port"] for p in d["spec"]["ports"]] == [80]' || return 1
  [[ "$(sessions)" == "$(tr ' ' '\n' <<<"$workers" | sort | xargs)" ]] || return 1
  ip="$(lb_ip p8-edge shop-lb)"
  [[ -n "$ip" ]] && in_cidr "$ip" 10.80.0.0/24 && answer_is "${C}/1/ip" "$ip" || return 1
  [[ "$(docker exec "$ROUTER" ip route show "$ip" 2>/dev/null)" == *"$(node_ip "${CLUSTER_NAME}-worker")"* ]] || return 1
  [[ "$(docker exec "$ROUTER" ip route show "$ip" 2>/dev/null)" == *"$(node_ip "${CLUSTER_NAME}-worker2")"* ]] || return 1
  [[ "$(outside "http://${ip}/hostname")" == shop-* ]]
}
q2() {
  local ip
  json ciliumloadbalancerippools.cilium.io p8-l2-pool -- '
s = d["spec"]
assert [b.get("cidr") for b in s["blocks"]] == ["172.18.80.0/28"]
assert s["serviceSelector"]["matchLabels"] == {"io.kubernetes.service.namespace": "p8-lan"}' || return 1
  [[ "$(k get ciliuml2announcementpolicies.cilium.io p8-l2 -o jsonpath='{.spec.loadBalancerIPs}' 2>/dev/null)" == true ]] || return 1
  json -n p8-lan service kiosk -- '
assert d["spec"]["type"] == "LoadBalancer" and d["spec"]["selector"] == {"app": "kiosk"} and [p["port"] for p in d["spec"]["ports"]] == [80]' || return 1
  ip="$(lb_ip p8-lan kiosk)"
  [[ -n "$ip" ]] && in_cidr "$ip" 172.18.80.0/28 && [[ "$(outside "http://${ip}/hostname")" == kiosk-* ]] || return 1
  answer_is "${C}/2/node" "$(k -n kube-system get lease cilium-l2announce-p8-lan.kiosk -o jsonpath='{.spec.holderIdentity}' 2>/dev/null)"
}
q3() {
  local p n=0
  [[ "$(labelled egress-gateway=true)" == "$GW_NODE" ]] || return 1
  json ciliumegressgatewaypolicies.cilium.io payments-egress -- '
s = d["spec"]
assert s["destinationCIDRs"] == ["172.18.80.100/32"] and s["egressGateway"]["egressIP"] == "172.18.80.50"' || return 1
  for p in $(k -n p8-pay get pods -l app=payments -o name 2>/dev/null); do
    [[ "$(k -n p8-pay exec "$p" -- curl -s -m 3 "http://${BANK_IP}:8080/clientip" 2>/dev/null)" == "${EGRESS_IP}:"* ]] || return 1
    n=$((n + 1))
  done
  ((n == 2))
}
q4() {
  local p n=0
  for p in $(k -n p8-mesh get pods -o name 2>/dev/null); do
    [[ " $(k -n p8-mesh get "$p" -o jsonpath='{.spec.containers[*].name} {.spec.initContainers[*].name}' 2>/dev/null) " == *" istio-proxy "* ]] || return 1
    [[ "$(k -n p8-mesh get "$p" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == True ]] || return 1
    n=$((n + 1))
  done
  ((n >= 6)) && [[ "$(mesh http://orders/hostname)" == orders-* ]]
}
q5() {
  json -n p8-mesh destinationrules.networking.istio.io web -- '
s = d["spec"]
assert s["host"] in ("web", "web.p8-mesh.svc.cluster.local")
assert {x["name"]: x.get("labels") for x in s["subsets"]} == {"v1": {"version": "v1"}, "v2": {"version": "v2"}}' || return 1
  json -n p8-mesh virtualservices.networking.istio.io web -- '
s = d["spec"]
assert set(s["hosts"]) & {"web", "web.p8-mesh.svc.cluster.local"}
h, = s["http"]
assert h["timeout"] == "1s"
assert sorted((r["destination"].get("subset"), r.get("weight", 0)) for r in h["route"]) == [("v1", 75), ("v2", 25)]' || return 1
  [[ "$(mesh http://web/hostname)" == web-v* ]] && slow_cut
}
q6() {
  local _
  json -n p8-mesh virtualservices.networking.istio.io flaky -- '
s = d["spec"]
assert set(s["hosts"]) & {"flaky", "flaky.p8-mesh.svc.cluster.local"}
r = s["http"][0]["retries"]
assert r["attempts"] == 3 and "5xx" in r["retryOn"].split(",")' || return 1
  for _ in 1 2 3 4 5 6 7 8 9 10; do [[ "$(mesh http://flaky/hostname -o /dev/null -w '%{http_code}')" == 200 ]] || return 1; done
}
q7() {
  local out
  json -n p8-llm inferencepools.inference.networking.k8s.io chat -- '
s = d["spec"]; e = s["endpointPickerRef"]
assert s["selector"]["matchLabels"] == {"app": "chat"} and [t["number"] for t in s["targetPorts"]] == [8000]
assert e["name"] == "chat-epp" and e["port"]["number"] == 9002 and e.get("kind", "Service") == "Service"' || return 1
  json -n p8-llm httproutes.gateway.networking.k8s.io chat -- '
s = d["spec"]
assert [p["name"] for p in s["parentRefs"]] == ["llm-gw"]
r, = s["rules"]
assert [(m.get("path", {}).get("type"), m.get("path", {}).get("value"), m.get("headers")) for m in r["matches"]] == [("PathPrefix", "/v1", None)]
assert [(b.get("group"), b.get("kind"), b["name"]) for b in r["backendRefs"]] == [("inference.networking.k8s.io", "InferencePool", "chat")]
assert r.get("timeouts", {}).get("request") in ("120s", "2m")
c = {x["type"]: x["status"] for p in d["status"]["parents"] if p["parentRef"]["name"] == "llm-gw" for x in p["conditions"]}
assert c.get("Accepted") == "True" and c.get("ResolvedRefs") == "True"' || return 1
  out="$(TOKENS=100 MAXTIME=30 PROMPT="long answer" llm_ask)"
  [[ "$out" =~ ^chat-[a-z0-9]+-[a-z0-9]+\ picked\ 200$ ]]
}
q8() {
  local _
  [[ "$(k -n p8-llm get inferencepool chat-v2 -o jsonpath='{.spec.endpointPickerRef.failureMode}' 2>/dev/null)" == FailClose ]] || return 1
  for _ in 1 2 3; do [[ "$(llm_ask -H 'x-model-version: v2')" =~ ^chat-v2-.*\ picked\ 200$ ]] || return 1; done
}

check_weighted 1 16 "workers (only) labelled p8-bgp=peer peer with p8-router from AS 65080 (p8, p8); shop-lb (p8-edge, bgp pool 10.80.0.0/24) is advertised by both, answers p8-client, and its address is in ${C}/1/ip" \
  "CiliumBGPClusterConfig with nodeSelector, a CiliumBGPAdvertisement labelled advertise=p8 for the LoadBalancer IPs of Services labelled exposure=bgp" q1
check_weighted 2 10 "kiosk (p8-lan, LoadBalancer, port 80) has an address from p8-l2-pool (172.18.80.0/28), announced by p8-l2, answers p8-client; ${C}/2/node names the announcing node" \
  "serviceSelector io.kubernetes.service.namespace: p8-lan; kubectl -n kube-system get leases | grep l2announce" q2
check_weighted 3 14 "only kbook-worker2 is labelled egress-gateway=true, and the bank sees 172.18.80.50 for both payments Pods (policy payments-egress)" \
  "compare the policy's podSelector with the Pods' labels, and its nodeSelector with the nodes' labels" q3
check_weighted 4 8 "every Pod in p8-mesh runs with an istio-proxy sidecar and is ready, and client reaches orders" \
  "kubectl -n p8-mesh get deployment orders -o yaml | grep -A2 annotations" q4
check_weighted 5 14 "(p8-mesh) DestinationRule web: subsets v1, v2 by version; VirtualService web: 75/25, timeout 1s (a 3-second request gets 504 quickly)" \
  "route weights on subsets, and http[0].timeout" q5
check_weighted 6 10 "(p8-mesh) VirtualService flaky retries 3 times on 5xx, and client never sees an error from flaky" \
  "retries: {attempts: 3, retryOn: 5xx}" q6
check_weighted 7 16 "(p8-llm) InferencePool chat (app: chat, 8000, picker chat-epp:9002); HTTPRoute chat: /v1 on llm-gw to it, 120s timeout; a 100-token answer comes from a chat Pod through the picker" \
  "backendRefs: [{group: inference.networking.k8s.io, kind: InferencePool, name: chat}]; timeouts: {request: 120s}" q7
check_weighted 8 12 "(p8-llm) requests with x-model-version: v2 are answered by chat-v2, chosen by its picker; the pool still fails closed" \
  "kubectl -n p8-llm get inferencepool chat-v2 -o yaml, and the Service chat-v2-epp's port" q8

echo
report_elapsed "${STATE}/start" "$EXAM_MINUTES"
KBOOK_PASS_PERCENT=$EXAM_PASS_PERCENT finish_checks
