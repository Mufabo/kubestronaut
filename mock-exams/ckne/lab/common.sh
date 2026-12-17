# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # variables come from the sourcing script and lab.env
# Shared helpers and checks for the CKNE simulator. Sourced by the lab scripts.
# Everything is Cilium here (no mesh): the second simulator, ckne2, has Istio.
#   ckne-core    web (one Pod per worker), probe, beacon, db and report, and two
#                Pods in the nodes' own network: sniffer (kbook-worker) and
#                hostweb (kbook-worker2, port 9120)
#   ckne-shop    client, quotes and audit, storefront and preview
#   ckne-dns     corp-dns and partner-dns, the DNS servers of corp.test and partner.test
#   ckne-gw      the Gateway edge;  ckne-portal  the Gateway portal and its app
#   ckne-certs   the Secret portal-tls
#   ckne-edge    dash (reached over BGP) and kiosk (a LoadBalancer on the LAN)
#   ckne-pay     teller, batch, and export, which call the bank
#   ckne-ledger  ledger (ports 8080 and 9090) and clerk;  ckne-ops  monitor, stranger
#   ckne-sync    sync and queue
#   ckne-apps    orders, stock, prices (HTTP policy), archive, and three clients
# Outside the cluster, on the kind network: a router (FRR), a client behind
# it, a warehouse, a partner and another host, a bank, and a monitor.

STATE="${here}/.state"
CTX_A=ckne-a
CTX_B=ckne-b
CORE=ckne-core SHOP=ckne-shop DNSNS=ckne-dns GW=ckne-gw EDGE=ckne-edge PAY=ckne-pay
LEDGER=ckne-ledger OPS=ckne-ops SYNC=ckne-sync PORTAL=ckne-portal CERTS=ckne-certs APPS=ckne-apps
NAMESPACES=("$CORE" "$SHOP" "$DNSNS" "$GW" "$EDGE" "$PAY" "$LEDGER" "$OPS" "$SYNC" "$PORTAL" "$CERTS" "$APPS")
CP="${CLUSTER_NAME}-control-plane"
W1="${CLUSTER_NAME}-worker"
W2="${CLUSTER_NAME}-worker2"
ROUTER=ckne-router     ROUTER_IP=172.18.120.254
CLIENT=ckne-client     CLIENT_IP=172.18.120.251
# The partner's names are in the zone of partner-dns (ckne-dns), not in Docker's DNS.
PARTNER=ckne-partner   PARTNER_IP=172.18.120.10   PARTNER_NAME=api.partner.test
OTHER=ckne-other       OTHER_IP=172.18.120.11     OTHER_NAME=other.partner.test
WAREHOUSE=ckne-warehouse WAREHOUSE_IP=172.18.120.20
BANK=ckne-bank         BANK_IP=172.18.120.100
MONITOR=ckne-monitor   MONITOR_IP=172.18.120.110
OUTSIDE=("$ROUTER" "$CLIENT" "$PARTNER" "$OTHER" "$WAREHOUSE" "$BANK" "$MONITOR")
EGRESS_IP=172.18.120.50
EGRESS_CIDR=172.18.120.96/28
GW_POOL=172.18.120.64/28
LAN_POOL=172.18.120.80/28
ROUTER_ASN=65000
CLUSTER_ASN=65120
HOST_PORT=9120
COREFILE_ORIG="${STATE}/Corefile.orig"
COREFILE_EXAM="${STATE}/Corefile.exam"
CHART=(cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" --namespace kube-system)
# Hubble's metrics during the exam (Question 15 reads them).
HUBBLE_METRICS='["httpV2:labelsContext=source_namespace,source_app,destination_namespace,destination_workload","drop:labelsContext=source_namespace,source_app,destination_namespace,destination_workload"]'

k() { kubectl --context "kind-${CLUSTER_NAME}" "$@"; }
cilium_cfg() { k -n kube-system get configmap cilium-config -o jsonpath="{.data.$1}" 2>/dev/null; }
node_ip() { k get node "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null; }
router() { docker exec "$ROUTER" vtysh -c "$1" 2>/dev/null; }
# eventually <seconds> <command...>: like wait_for, but false instead of an exit
eventually() { (wait_for "it" "$@") >/dev/null 2>&1; }
# is_state <answer file> <state file>: the answer is what setup chose
is_state() {
  local want
  want="$(cat "${STATE}/$2" 2>/dev/null)"
  [[ -n "$want" ]] && answer_is "${COURSE}/$1" "$want"
}
# pick <word>...: one of them, at random
pick() { local a=("$@"); echo "${a[RANDOM % ${#a[@]}]}"; }

# cilium_exam: Cilium as the exam starts: the profile's settings, no MTU of its
# own, no encryption, and Hubble's HTTP and drop metrics. cilium_orig: the same
# without the metrics, as the profile installs it. Both restart the agents,
# and only when something has to change.
cilium_is() { # <hubble-metrics value>
  [[ -z "$(cilium_cfg mtu)" && "$(cilium_cfg enable-wireguard)" != true && "$(cilium_cfg encrypt-node)" != true ]] &&
    [[ "$(cilium_cfg hubble-metrics | xargs)" == "$1" ]]
}
cilium_set() { # <JSON list of Hubble metrics>
  require_cmd helm
  helm upgrade cilium "${CHART[@]}" --reuse-values --set MTU=0 --set encryption.enabled=false \
    --set encryption.nodeEncryption=false --set-json "hubble.metrics.enabled=$1" --timeout 10m >/dev/null 2>&1 ||
    die "helm upgrade cilium failed; run it by hand to see why"
  kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
  kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
}
cilium_exam() {
  local want
  want="$(python3 -c 'import json, sys; print(" ".join(json.loads(sys.argv[1])))' "$HUBBLE_METRICS")"
  cilium_is "$want" && return 0
  info "setting Cilium for the exam: Hubble's HTTP and drop metrics, no encryption (Helm upgrade, then the agents restart)"
  cilium_set "$HUBBLE_METRICS"
}
cilium_orig() {
  cilium_is "" && return 0
  info "putting Cilium's MTU, encryption, and Hubble metrics back (Helm upgrade, then the agents restart)"
  cilium_set '[]'
}

corefile() { k -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null; }
set_corefile() { # <file>
  kubectl -n kube-system create configmap coredns --from-file=Corefile="$1" --dry-run=client -o yaml | kubectl replace -f - >/dev/null
  kubectl -n kube-system rollout restart deployment coredns >/dev/null
  kubectl -n kube-system rollout status deployment coredns --timeout=180s >/dev/null
  wait_for "the old CoreDNS Pods to be gone" 120 coredns_settled
}
save_corefile() {
  mkdir -p "$STATE"
  [[ -s "$COREFILE_ORIG" ]] || corefile >"$COREFILE_ORIG"
  [[ -s "$COREFILE_ORIG" ]] || die "could not read the Corefile from kube-system/coredns"
}
restore_corefile() {
  [[ -s "$COREFILE_ORIG" ]] || return 0
  if [[ "$(corefile)" != "$(cat "$COREFILE_ORIG")" ]]; then
    info "restoring the cluster's original Corefile"
    set_corefile "$COREFILE_ORIG"
  fi
}
# coredns_pods: "name ip" of every CoreDNS Pod that runs and is not shutting down
coredns_pods() {
  k -n kube-system get pods -l k8s-app=kube-dns -o json 2>/dev/null | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    if not p["metadata"].get("deletionTimestamp") and p["status"].get("phase") == "Running":
        print(p["metadata"]["name"], p["status"].get("podIP", ""))'
}
coredns_settled() { [[ "$(coredns_pods | wc -l)" -eq "$(k -n kube-system get pods -l k8s-app=kube-dns -o name | wc -l)" ]]; }

# remove_cluster_objects: everything outside the namespaces that the exam or the candidate creates
remove_cluster_objects() {
  local n
  docker rm -f "${OUTSIDE[@]}" >/dev/null 2>&1 || true
  kubectl delete ciliumbgpclusterconfigs.cilium.io ckne --ignore-not-found >/dev/null
  kubectl delete ciliumbgppeerconfigs.cilium.io ckne --ignore-not-found >/dev/null
  kubectl delete ciliumbgpadvertisements.cilium.io ckne-pods --ignore-not-found >/dev/null
  kubectl delete ciliumbgpadvertisements.cilium.io -l advertise=ckne --ignore-not-found >/dev/null
  kubectl delete ciliumloadbalancerippools.cilium.io ckne-gw-pool ckne-lan-pool --ignore-not-found >/dev/null
  kubectl delete ciliuml2announcementpolicies.cilium.io ckne-gw ckne-lan --ignore-not-found >/dev/null
  kubectl delete ciliumegressgatewaypolicies.cilium.io pay-egress --ignore-not-found >/dev/null
  for n in $(kind_nodes); do kubectl label node "$n" egress-gateway- >/dev/null 2>&1 || true; done
  # Cilium leaves the leases of announced Services behind.
  for n in $(kubectl -n kube-system get leases.coordination.k8s.io -o name | grep '/cilium-l2announce-ckne-' || true); do
    kubectl -n kube-system delete "$n" --ignore-not-found >/dev/null
  done
  node_exec "$W2" ip address del "${EGRESS_IP}/16" dev eth0 </dev/null 2>/dev/null || true
}

# --- what the checks use -------------------------------------------------
# json <args...> -- <python>: run the python on the JSON of a kubectl get (as d); the exit status is the result
json() {
  local args=() code
  while [[ $1 != -- ]]; do args+=("$1"); shift; done
  code=$2
  k get "${args[@]}" -o json 2>/dev/null | python3 -c "import json, sys
d = json.load(sys.stdin)
$code" 2>/dev/null
}
in_cidr() { python3 -c 'import ipaddress,sys; sys.exit(ipaddress.ip_address(sys.argv[1]) not in ipaddress.ip_network(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
# sh_in <ns> <deployment> <command...>: run a command in that Deployment's shell container
sh_in() {
  local ns=$1 d=$2
  shift 2
  k -n "$ns" exec "deploy/${d}" -c shell -- "$@" 2>/dev/null </dev/null
}
# body <ns> <deployment> <url> [curl options...]: what a request from there gets (3 seconds at most)
body() {
  local ns=$1 d=$2
  shift 2
  sh_in "$ns" "$d" curl -s -m 3 "$@"
}
# codes <ns> <deployment> <url>...: the HTTP status of each URL from there; 000 when nothing answers in 2 seconds
codes() {
  local ns=$1 d=$2
  shift 2
  # shellcheck disable=SC2016 # expanded by the Pod's shell
  sh_in "$ns" "$d" sh -c 'for u in "$@"; do curl -s -o /dev/null -m 2 -w "%{http_code} " "$u"; done' sh "$@" | xargs
}
# resolves <ns> <deployment> <name>: a lookup from that Pod returns an address
resolves() { [[ "$(sh_in "$1" "$2" dig +short +time=2 +tries=1 "$3")" =~ [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ ]]; }
outside() { docker exec "$CLIENT" curl -s -m 3 "$@" 2>/dev/null; }
lb_ip() { k -n "$1" get service "$2" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null; }
gw_addr() { k -n "$1" get gateway "$2" -o jsonpath='{.status.addresses[0].value}' 2>/dev/null; }
pod_ip() { k -n "$1" get pods -l "$2" -o jsonpath='{.items[0].status.podIP}' 2>/dev/null; }
node_of() { k -n "$1" get pods -l "$2" -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null; }
settings_kept() {
  local key
  for key in kube-proxy-replacement enable-gateway-api enable-l2-announcements enable-bgp-control-plane enable-egress-gateway; do
    [[ "$(cilium_cfg "$key")" == true ]] || return 1
  done
}

# Question 1: Cilium's MTU is 1400, on every node and in the web Pods, which still answer.
q1() {
  local n p ip count=0
  [[ "$(cilium_cfg mtu)" == 1400 ]] && settings_kept || return 1
  for n in $(kind_nodes); do
    [[ "$(node_exec "$n" cat /sys/class/net/cilium_vxlan/mtu 2>/dev/null </dev/null)" == 1400 ]] || return 1
  done
  for p in $(k -n "$CORE" get pods -l app=web -o name 2>/dev/null); do
    [[ "$(k -n "$CORE" exec "$p" -- cat /sys/class/net/eth0/mtu 2>/dev/null </dev/null)" == 1400 ]] || return 1
    ip="$(k -n "$CORE" get "$p" -o jsonpath='{.status.podIP}' 2>/dev/null)"
    [[ "$(body "$CORE" probe "http://${ip}:8080/hostname")" == web-* ]] || return 1
    count=$((count + 1))
  done
  ((count == 2))
}

# Question 2: where beacon's datagrams go, and the address they leave the node with.
q2() {
  local want
  want="$(k -n "$CORE" exec beacon -- cat /run/beacon 2>/dev/null </dev/null)"
  [[ "$want" =~ ^[0-9.]+:[0-9]+$ ]] && answer_is "${COURSE}/2/destination" "$want" &&
    answer_is "${COURSE}/2/source" "$(node_ip "$W1")"
}

# Question 3: report reaches db by name, through the cluster's DNS.
q3() {
  json -n "$CORE" deployment db -- 'assert d["metadata"]["generation"] == 1' || return 1
  json -n "$CORE" service db -- '
s = d["spec"]
assert s["selector"] == {"app": "db"} and [(p["port"], p["targetPort"]) for p in s["ports"]] == [(8080, 8080)]' || return 1
  # shellcheck disable=SC2016 # awk's own variables
  sh_in "$CORE" report awk '$1 !~ /^#/ { for (i = 2; i <= NF; i++) if ($i == "db") found = 1 } END { exit found }' /etc/hosts || return 1
  [[ "$(body "$CORE" report http://db:8080/hostname)" == db-* ]]
}

# Question 4: a Service without a selector, with the warehouse as its only endpoint.
q4() {
  json -n "$SHOP" service warehouse -- '
s = d["spec"]
assert s["type"] == "ClusterIP" and s["clusterIP"] != "None" and not s.get("selector")
assert [p["port"] for p in s["ports"]] == [80]' || return 1
  json -n "$SHOP" endpointslices.discovery.k8s.io -l kubernetes.io/service-name=warehouse -- '
eps = sorted((a, p.get("port")) for s in d["items"] for e in s.get("endpoints") or [] for a in e["addresses"] for p in s.get("ports") or [])
assert eps == [("172.18.120.20", 8080)]' || return 1
  [[ "$(body "$SHOP" client http://warehouse/hostname)" == "$WAREHOUSE" ]]
}

# Question 5: only the quotes Pods are behind the Service quotes.
q5() {
  local out
  json -n "$SHOP" deployment quotes -- 'assert d["metadata"]["generation"] == 1 and d["status"].get("readyReplicas") == 3' || return 1
  json -n "$SHOP" deployment audit -- 'assert d["metadata"]["generation"] == 1 and d["status"].get("readyReplicas") == 1' || return 1
  json -n "$SHOP" endpointslices.discovery.k8s.io -l kubernetes.io/service-name=quotes -- '
names = [e["targetRef"]["name"] for s in d["items"] for e in s.get("endpoints") or [] if e.get("conditions", {}).get("ready")]
assert len(names) == 3 and all(n.startswith("quotes-") for n in names)' || return 1
  # shellcheck disable=SC2016 # expanded by the Pod's shell
  out="$(sh_in "$SHOP" client sh -c 'for i in $(seq 20); do curl -s -m 3 http://quotes/hostname; echo; done')"
  [[ "$(grep -c '^quotes-' <<<"$out")" == 20 ]]
}

# Question 6: every CoreDNS replica answers the zone corp.test through corp-dns,
# and one more name of its own.
dig_at() { sh_in "$SHOP" client dig +short +tries=1 +time=2 "$@"; }
corp_zone() {
  local name ip probe api n=0
  probe="$(cat "${STATE}/dns-probe" 2>/dev/null)"
  api="$(k -n default get service kubernetes -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
  [[ -n "$probe" && -n "$api" ]] || return 1
  while read -r name ip; do
    [[ "$(dig_at "@${ip}" api.corp.test A)" == 192.0.2.20 ]] || return 1
    [[ "$(dig_at "@${ip}" intranet.corp.test A)" == 192.0.2.21 ]] || return 1
    [[ "$(dig_at "@${ip}" "${probe% *}" A)" == "${probe#* }" ]] || return 1
    [[ "$(dig_at "@${ip}" vpn.corp.test A)" == 192.0.2.99 ]] || return 1
    [[ "$(dig_at "@${ip}" kubernetes.default.svc.cluster.local A)" == "$api" ]] || return 1
    n=$((n + 1))
  done < <(coredns_pods)
  ((n >= 1))
}
q6() {
  local ip
  [[ -s "$COREFILE_EXAM" && "$(corefile)" != "$(cat "$COREFILE_EXAM")" ]] || return 1
  ip="$(k -n "$DNSNS" get service corp-dns -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
  [[ -n "$ip" && "$(dig_at "@${ip}" api.corp.test A)" == 192.0.2.20 && -z "$(dig_at "@${ip}" vpn.corp.test A)" ]] || return 1
  eventually 60 corp_zone
}

# Question 7: the Route shop is admitted by the namespace's label, and a Route
# preview adds a header.
edge() { # <host> <path>: a request through the Gateway edge from outside the cluster
  local a
  a="$(gw_addr "$GW" edge)"
  [[ -n "$a" ]] && outside -H "Host: $1" "http://${a}$2"
}
q7() {
  json -n "$GW" gateway edge -- '
l, = d["spec"]["listeners"]
ns = l["allowedRoutes"]["namespaces"]
assert l["protocol"] == "HTTP" and l["port"] == 80
assert ns["from"] == "Selector" and ns["selector"] == {"matchLabels": {"edge-access": "granted"}}' || return 1
  json -n "$SHOP" httproute preview -- '
assert any(p["name"] == "edge" and p.get("namespace") == "ckne-gw" for p in d["spec"]["parentRefs"])
assert "preview.ckne.test" in d["spec"]["hostnames"]' || return 1
  [[ "$(edge shop.ckne.test /hostname)" == storefront-* ]] || return 1
  [[ "$(edge preview.ckne.test /hostname)" == preview-* ]] || return 1
  [[ "$(edge preview.ckne.test '/header?key=x-preview')" == true ]] || return 1
  [[ "$(edge shop.ckne.test '/header?key=x-preview')" != true ]]
}

# Question 8: every node peers with the router, which learns the Pod CIDRs.
sessions() { # the addresses of the router's Established peers, sorted
  router 'show bgp summary json' | python3 -c '
import json, sys
peers = json.load(sys.stdin).get("ipv4Unicast", {}).get("peers", {})
print("\n".join(a for a, p in peers.items() if p.get("state") == "Established"))' 2>/dev/null | sort | xargs
}
q8() {
  local n cidr ip want
  [[ "$(router 'show running-config')" == *"neighbor CLUSTER remote-as ${CLUSTER_ASN}"* ]] || return 1
  want="$(for n in $(kind_nodes); do printf '%s\n' "$(node_ip "$n")"; done | sort | xargs)"
  [[ -n "$want" && "$(sessions)" == "$want" ]] || return 1
  for n in $(kind_nodes); do
    cidr="$(k get node "$n" -o jsonpath='{.spec.podCIDR}' 2>/dev/null)"
    [[ -n "$cidr" && "$(docker exec "$ROUTER" ip route show "$cidr" 2>/dev/null)" == *"via $(node_ip "$n") "* ]] || return 1
  done
  ip="$(pod_ip "$EDGE" app=dash)"
  [[ -n "$ip" && "$(outside "http://${ip}:8080/hostname")" == dash-* ]]
}

# Question 9: kbook-worker2, and only it, answers ARP for kiosk's address.
# l2_nodes: the nodes the policy ckne-lan selects, sorted
l2_nodes() {
  { k get ciliuml2announcementpolicies.cilium.io ckne-lan -o json && k get nodes -o json; } 2>/dev/null | python3 -c '
import json, sys
text = sys.stdin.read()
policy, end = json.JSONDecoder().raw_decode(text)
nodes = json.loads(text[end:])
sel = policy["spec"].get("nodeSelector") or {}
def selected(labels):
    for key, value in (sel.get("matchLabels") or {}).items():
        if labels.get(key) != value:
            return False
    for e in sel.get("matchExpressions") or []:
        key, op, values = e["key"], e["operator"], e.get("values") or []
        if op == "In" and labels.get(key) not in values:
            return False
        if op == "NotIn" and labels.get(key) in values:
            return False
        if op == "Exists" and key not in labels:
            return False
        if op == "DoesNotExist" and key in labels:
            return False
    return True
print(" ".join(sorted(n["metadata"]["name"] for n in nodes["items"] if selected(n["metadata"].get("labels") or {}))))' 2>/dev/null
}
# arp_answers <address>: the MAC addresses that answer ckne-client's ARP requests for it (lower case, sorted)
arp_answers() {
  docker exec "$CLIENT" arping -c 3 -w 4 -I eth0 "$1" 2>/dev/null |
    python3 -c 'import re, sys; print(" ".join(sorted({m.lower() for m in re.findall(r"\[([0-9A-Fa-f:]{17})\]", sys.stdin.read())})))'
}
q9() {
  local ip mac
  json ciliuml2announcementpolicies.cilium.io ckne-lan -- '
s = d["spec"]
assert s["serviceSelector"] == {"matchLabels": {"exposure": "lan"}} and s.get("loadBalancerIPs") is True' || return 1
  [[ "$(l2_nodes)" == "$W2" ]] || return 1
  ip="$(lb_ip "$EDGE" kiosk)"
  [[ -n "$ip" ]] && in_cidr "$ip" "$LAN_POOL" || return 1
  mac="$(node_exec "$W2" cat /sys/class/net/eth0/address 2>/dev/null </dev/null)"
  [[ -n "$mac" && "$(arp_answers "$ip")" == "$mac" ]] || return 1
  [[ "$(outside "http://${ip}/hostname")" == kiosk-* ]]
}

# Question 10: every Pod of ckne-pay leaves for the clearing house with the
# egress address, except to the monitor.
q10() {
  local d
  [[ "$(k get nodes -l egress-gateway=true -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)" == "$W2" ]] || return 1
  json ciliumegressgatewaypolicies.cilium.io pay-egress -- '
s = d["spec"]
assert s["destinationCIDRs"] == ["172.18.120.96/28"] and s.get("excludedCIDRs") == ["172.18.120.110/32"]
g = s["egressGateway"]
assert g["nodeSelector"]["matchLabels"] == {"egress-gateway": "true"} and g["egressIP"] == "172.18.120.50"' || return 1
  for d in teller batch export; do
    [[ "$(body "$PAY" "$d" "http://${BANK_IP}:8080/clientip")" == "${EGRESS_IP}:"* ]] || return 1
    [[ "$(body "$PAY" "$d" "http://${MONITOR_IP}:8080/clientip")" == "$(node_ip "$(node_of "$PAY" "app=${d}")"):"* ]] || return 1
  done
  [[ "$(body "$SHOP" client "http://${BANK_IP}:8080/clientip")" == "$(node_ip "$(node_of "$SHOP" app=client)"):"* ]]
}

# Question 11: one NetworkPolicy around ledger.
q11() {
  json -n "$LEDGER" networkpolicies.networking.k8s.io -- '
p, = d["items"]
assert p["metadata"]["name"] == "ledger" and set(p["spec"]["policyTypes"]) == {"Ingress", "Egress"}' || return 1
  [[ -z "$(k -n "$LEDGER" get ciliumnetworkpolicies.cilium.io -o name 2>/dev/null)" ]] || return 1
  [[ "$(codes "$LEDGER" clerk http://ledger:8080/hostname http://ledger:9090/hostname)" == "200 000" ]] || return 1
  [[ "$(codes "$OPS" monitor "http://ledger.${LEDGER}:9090/hostname" "http://ledger.${LEDGER}:8080/hostname")" == "200 000" ]] || return 1
  [[ "$(codes "$OPS" stranger "http://ledger.${LEDGER}:8080/hostname" "http://ledger.${LEDGER}:9090/hostname")" == "000 000" ]] || return 1
  resolves "$LEDGER" ledger kubernetes.default.svc.cluster.local || return 1
  [[ "$(codes "$LEDGER" ledger "http://${BANK_IP}:8080/hostname" "http://${MONITOR_IP}:8080/hostname" "http://storefront.${SHOP}/hostname")" == "200 000 000" ]]
}

# Question 12: sync reaches the partner by name, its own namespace, and DNS.
q12() {
  json -n "$SYNC" ciliumnetworkpolicies.cilium.io sync-egress -- '
rules = d["spec"].get("egress") or []
assert any(r.get("toFQDNs") for r in rules)
assert not any(r.get("toCIDR") or r.get("toCIDRSet") or "world" in (r.get("toEntities") or []) or "all" in (r.get("toEntities") or []) for r in rules)' || return 1
  resolves "$SYNC" sync kubernetes.default.svc.cluster.local || return 1
  [[ "$(codes "$SYNC" sync "http://${PARTNER_NAME}:8080/hostname" http://queue/hostname)" == "200 200" ]] || return 1
  [[ "$(codes "$SYNC" sync "http://${OTHER_NAME}:8080/hostname" "http://${OTHER_IP}:8080/hostname" "http://storefront.${SHOP}/hostname")" == "000 000 000" ]]
}

# Question 13: WireGuard between Pods and between the nodes themselves.
# wire <ns> <pod or deploy/name> <container> <url>: one request while tcpdump
# watches kbook-worker's eth0 for traffic with kbook-worker2 (health checks
# left out). Sets WIRE_OK (answered), WIRE_WG (WireGuard packets), and
# WIRE_SEEN (lines where the request's text is readable).
wire() {
  local peer cap err pid
  peer="$(node_ip "$W2")"
  cap="$(mktemp)" err="$(mktemp)"
  k -n "$CORE" exec sniffer -- timeout 8 tcpdump -i eth0 -nn -p -l --immediate-mode -A \
    "host ${peer} and not port 4240" >"$cap" 2>"$err" </dev/null &
  pid=$!
  eventually 15 grep -q 'listening on' "$err" || true
  WIRE_OK=0
  k -n "$1" exec "$2" -c "$3" -- curl -s -o /dev/null -m 3 "$4" >/dev/null 2>&1 </dev/null && WIRE_OK=1
  wait "$pid" || true
  # grep -c exits 1 when it counts nothing; that is a result here, not an error.
  WIRE_WG="$(grep -a -c -E '\.51871 > [0-9.]+\.51871: UDP' "$cap" || true)"
  WIRE_SEEN="$(grep -a -c 'ckne-marker' "$cap" || true)"
  rm -f "$cap" "$err"
}
encrypted() {
  wire "$@"
  ((WIRE_OK == 1 && WIRE_WG > 0 && WIRE_SEEN == 0))
}
agents_wireguard() {
  local p n=0
  for p in $(k -n kube-system get pods -l k8s-app=cilium -o name 2>/dev/null); do
    [[ "$(k -n kube-system exec "$p" -c cilium-agent -- cilium-dbg encrypt status 2>/dev/null </dev/null | head -1)" == *Wireguard* ]] || return 1
    n=$((n + 1))
  done
  ((n == 3))
}
web_on() { k -n "$CORE" get pods -l app=web --field-selector "spec.nodeName=$1" -o jsonpath='{.items[0].status.podIP}' 2>/dev/null; }
q13() {
  local ip
  [[ "$(cilium_cfg enable-wireguard)" == true && "$(cilium_cfg encrypt-node)" == true ]] && settings_kept || return 1
  agents_wireguard || return 1
  ip="$(web_on "$W2")"
  [[ -n "$ip" ]] && encrypted "$CORE" deploy/probe shell "http://${ip}:8080/echo?msg=ckne-marker-${RANDOM}" || return 1
  encrypted "$CORE" sniffer sniffer "http://$(node_ip "$W2"):${HOST_PORT}/echo?msg=ckne-marker-${RANDOM}"
}

# Question 14: HTTPS on the Gateway portal with the Secret of another
# namespace, and a redirect for plain HTTP.
q14() {
  local a
  a="$(gw_addr "$PORTAL" portal)"
  [[ -n "$a" ]] || return 1
  json -n "$PORTAL" gateway portal -- '
l, = [l for l in d["spec"]["listeners"] if l["protocol"] == "HTTPS"]
assert l["port"] == 443 and l.get("hostname") == "portal.ckne.test" and l["tls"].get("mode", "Terminate") == "Terminate"
r, = l["tls"]["certificateRefs"]
assert r["name"] == "portal-tls" and r.get("namespace") == "ckne-certs"' || return 1
  json -n "$CERTS" referencegrants.gateway.networking.k8s.io -- '
ok = False
for g in d["items"]:
    secrets = [t for t in g["spec"]["to"] if t["kind"] == "Secret"]
    assert all(t.get("name") == "portal-tls" for t in secrets)
    if secrets and any(f["kind"] == "Gateway" and f["namespace"] == "ckne-portal" for f in g["spec"]["from"]):
        ok = True
assert ok' || return 1
  [[ "$(docker exec "$CLIENT" curl -sf -m 5 --cacert /tmp/ca.crt --resolve "portal.ckne.test:443:${a}" https://portal.ckne.test/hostname 2>/dev/null)" == portal-* ]] || return 1
  [[ "$(docker exec "$CLIENT" curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' --resolve "portal.ckne.test:80:${a}" http://portal.ckne.test/hostname 2>/dev/null)" =~ ^301\ https://portal\.ckne\.test(:443)?/hostname$ ]]
}

# Questions 15 to 17: answers from Hubble's metrics and flows.
q15() { is_state 15/workload failing && is_state 15/status status && is_state 15/client errclient; }
q16() { is_state 16/client deleter && is_state 16/path delpath; }
q17() { is_state 17/client legacy && is_state 17/port legacy-port; }
