#!/usr/bin/env bash
# Reference solution for the CKNE simulator.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
require_cmd helm python3
C=$COURSE

# 1 and 13: both are settings of the Helm release, so one upgrade and one
# restart of the agents do for the two questions.
helm upgrade cilium "${CHART[@]}" --reuse-values --set MTU=1400 \
  --set encryption.enabled=true --set encryption.type=wireguard --set encryption.nodeEncryption=true \
  --timeout 10m >/dev/null
k -n kube-system rollout restart daemonset/cilium >/dev/null
k -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null

# 2: one datagram as it leaves the Pod (any interface, by the Pod's address),
# then the same datagram on eth0, where it has the node's address.
beacon_ip="$(k -n "$CORE" get pod beacon -o jsonpath='{.status.podIP}')"
sniff() { k -n "$CORE" exec sniffer -- timeout 15 tcpdump -nn -l --immediate-mode -c 1 "$@" 2>/dev/null </dev/null; }
# "... IP 10.244.2.7.40811 > 172.18.120.11.23456: UDP, length 5": address.port on each side of ">"
endpoint() { # src|dst: prints "address port"
  awk -v side="$1" '{
    for (i = 2; i < NF; i++) if ($i == ">") {
      x = (side == "src") ? $(i - 1) : $(i + 1)
      sub(/:$/, "", x)
      n = split(x, a, ".")
      printf "%s.%s.%s.%s %s\n", a[1], a[2], a[3], a[4], a[n]
      exit
    }
  }'
}
destination() {
  read -r dst_ip dst_port < <(sniff -i any "udp and src host ${beacon_ip}" | endpoint dst)
  [[ -n "${dst_ip:-}" && -n "${dst_port:-}" ]]
}
wait_for "a datagram from beacon" 60 destination
echo "${dst_ip}:${dst_port}" >"${C}/2/destination"
source_seen() {
  read -r src_ip _ < <(sniff -i eth0 "udp and dst host ${dst_ip} and dst port ${dst_port}" | endpoint src)
  [[ -n "${src_ip:-}" ]]
}
wait_for "the datagram on eth0" 60 source_seen
echo "$src_ip" >"${C}/2/source"

# 3: the name db is pinned to an old address in the Pod's /etc/hosts.
k -n "$CORE" patch deployment report --type=merge \
  -p '{"spec": {"template": {"spec": {"hostAliases": null}}}}' >/dev/null
# Right after their restart the agents are slow to wire a new Pod; give it time.
k -n "$CORE" rollout status deployment/report --timeout=300s >/dev/null

# 4: a Service without a selector, and its EndpointSlice.
k -n "$SHOP" apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: Service
metadata:
  name: warehouse
spec:
  ports:
    - name: http
      port: 80
      targetPort: 8080
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: warehouse-1
  labels:
    kubernetes.io/service-name: warehouse
addressType: IPv4
ports:
  - name: http
    port: 8080
    protocol: TCP
endpoints:
  - addresses: ["172.18.120.20"]
YAML

# 5: the selector tier=backend also matches audit.
k -n "$SHOP" patch service quotes --type=json \
  -p '[{"op": "replace", "path": "/spec/selector", "value": {"app": "quotes"}}]' >/dev/null

# 6: forward to corp-dns where it is now, and answer one name before forwarding.
corp_ip="$(k -n "$DNSNS" get service corp-dns -o jsonpath='{.spec.clusterIP}')"
new="$(mktemp)"
corefile | CORP="$corp_ip" python3 -c '
import os, re, sys
text = sys.stdin.read()
hosts = "    hosts {\n        192.0.2.99 vpn.corp.test\n        fallthrough\n    }\n"
text, n = re.subn(r"(corp\.test:53 \{\n(?:.*\n)*?)    forward \. \S+\n", lambda m: m.group(1) + hosts + "    forward . " + os.environ["CORP"] + "\n", text)
assert n == 1
sys.stdout.write(text)' >"$new"
k -n kube-system create configmap coredns --from-file=Corefile="$new" --dry-run=client -o yaml | k replace -f - >/dev/null
rm -f "$new"
# CoreDNS reloads the file by itself within a minute or two; a restart is faster.
k -n kube-system rollout restart deployment coredns >/dev/null
k -n kube-system rollout status deployment coredns --timeout=180s >/dev/null

# 7: the listener admits namespaces with a label; then a second Route.
k label namespace "$SHOP" edge-access=granted --overwrite >/dev/null
k -n "$SHOP" apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: preview
spec:
  parentRefs:
    - name: edge
      namespace: ckne-gw
  hostnames: ["preview.ckne.test"]
  rules:
    - filters:
        - type: RequestHeaderModifier
          requestHeaderModifier:
            set:
              - name: x-preview
                value: "true"
      backendRefs:
        - name: preview
          port: 80
YAML

# 8: the router expects AS 65120, and the peer config asks for advertise=ckne.
k patch ciliumbgpclusterconfigs.cilium.io ckne --type=json \
  -p "[{\"op\": \"replace\", \"path\": \"/spec/bgpInstances/0/localASN\", \"value\": ${CLUSTER_ASN}}]" >/dev/null
k label ciliumbgpadvertisements.cilium.io ckne-pods advertise=ckne --overwrite >/dev/null

# 9: the nodes' interface is eth0, and only kbook-worker2 may answer.
k patch ciliuml2announcementpolicies.cilium.io ckne-lan --type=merge -p "{\"spec\": {\"interfaces\": [\"^eth0\$\"],
  \"nodeSelector\": {\"matchExpressions\": null, \"matchLabels\": {\"kubernetes.io/hostname\": \"${W2}\"}}}}" >/dev/null

# 10: the gateway node, and a policy for the whole namespace.
k label node "$W2" egress-gateway=true --overwrite >/dev/null
k apply -f - >/dev/null <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumEgressGatewayPolicy
metadata:
  name: pay-egress
spec:
  selectors:
    - podSelector:
        matchLabels:
          io.kubernetes.pod.namespace: ckne-pay
  destinationCIDRs: ["172.18.120.96/28"]
  excludedCIDRs: ["172.18.120.110/32"]
  egressGateway:
    nodeSelector:
      matchLabels:
        egress-gateway: "true"
    egressIP: 172.18.120.50
YAML

# 11: one policy, both directions.
k -n "$LEDGER" apply -f - >/dev/null <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ledger
spec:
  podSelector:
    matchLabels:
      app: ledger
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: clerk
      ports:
        - {protocol: TCP, port: 8080}
    - from:
        - namespaceSelector:
            matchLabels:
              team: ops
          podSelector:
            matchLabels:
              app: monitor
      ports:
        - {protocol: TCP, port: 9090}
  egress:
    - to:
        - ipBlock:
            cidr: 172.18.120.100/32
      ports:
        - {protocol: TCP, port: 8080}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
YAML

# 12: DNS through Cilium's proxy, the partner by name, and the namespace itself.
k -n "$SYNC" apply -f - >/dev/null <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: sync-egress
spec:
  endpointSelector:
    matchLabels:
      app: sync
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: kube-dns
      toPorts:
        - ports:
            - {port: "53", protocol: ANY}
          rules:
            dns:
              - matchPattern: "*"
    - toFQDNs:
        - matchName: api.partner.test
      toPorts:
        - ports:
            - {port: "8080", protocol: TCP}
    - toEndpoints:
        - {}
YAML

# 14: an HTTPS listener with the Secret of ckne-certs, a grant for it there,
# and one Route per listener.
k -n "$PORTAL" patch gateway portal --type=json -p '[{"op": "add", "path": "/spec/listeners/-", "value":
  {"name": "https", "protocol": "HTTPS", "port": 443, "hostname": "portal.ckne.test",
   "tls": {"mode": "Terminate", "certificateRefs": [{"name": "portal-tls", "namespace": "ckne-certs"}]}}}]' >/dev/null
k apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1beta1
kind: ReferenceGrant
metadata:
  name: portal-tls
  namespace: ckne-certs
spec:
  from:
    - group: gateway.networking.k8s.io
      kind: Gateway
      namespace: ckne-portal
  to:
    - group: ""
      kind: Secret
      name: portal-tls
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: portal
  namespace: ckne-portal
spec:
  parentRefs:
    - name: portal
      sectionName: https
  hostnames: ["portal.ckne.test"]
  rules:
    - backendRefs:
        - name: portal
          port: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: portal-redirect
  namespace: ckne-portal
spec:
  parentRefs:
    - name: portal
      sectionName: http
  hostnames: ["portal.ckne.test"]
  rules:
    - filters:
        - type: RequestRedirect
          requestRedirect:
            scheme: https
            statusCode: 301
YAML

# 15: the requests with a 5xx status in Hubble's HTTP metrics, from every node.
errors() {
  local n
  for n in $(kind_nodes); do node_exec "$n" curl -s -m 5 localhost:9965/metrics </dev/null; done |
    python3 -c '
import re, sys
best = None
for line in sys.stdin:
    if not line.startswith("hubble_http_requests_total{"):
        continue
    labels = dict(re.findall(r"(\w+)=\"([^\"]*)\"", line))
    if labels.get("destination_namespace") == "ckne-apps" and labels.get("status", "").startswith("5"):
        value = float(line.rsplit(" ", 1)[1])
        if best is None or value > best[0]:
            best = (value, labels)
assert best
print(best[1]["destination_workload"], best[1]["status"], best[1]["source_app"])'
}
read_errors() { read -r workload status caller < <(errors) && [[ -n "${caller:-}" ]]; }
wait_for "5xx responses in Hubble's metrics" 180 read_errors
echo "$workload" >"${C}/15/workload"
echo "$status" >"${C}/15/status"
echo "$caller" >"${C}/15/client"

# 16 and 17: Hubble's flows, from every node through the Relay. After the
# agents' restart it takes a minute until flows carry the policies' names.
relay="$(k -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')"
flows() { k -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server "${relay}:80" "$@" 2>/dev/null </dev/null; }
app_of() { python3 -c '
import json, sys
for line in sys.stdin:
    try:
        f = json.loads(line)["flow"]
    except (ValueError, KeyError):
        continue
    app = [l.split("=", 1)[1] for l in f.get("source", {}).get("labels", []) if l.startswith("k8s:app=")]
    if app and eval(sys.argv[1]):
        print(app[0], eval(sys.argv[2]))
        break' "$@"; }
deleter() {
  read -r who path < <(flows --namespace "$APPS" --protocol http --http-method DELETE --last 50 -o json |
    app_of 'f.get("l7", {}).get("type") == "REQUEST"' 'f["l7"]["http"]["url"].split("/", 3)[3]')
  [[ -n "${path:-}" ]]
}
wait_for "a DELETE request in Hubble's flows" 180 deleter
echo "$who" >"${C}/16/client"
echo "/${path}" >"${C}/16/path"
legacy() {
  read -r who port < <(flows --namespace "$APPS" --type policy-verdict --to-label app=archive --last 500 -o json |
    app_of 'any(p.get("name") == "legacy-access" for p in f.get("ingress_allowed_by", []))' 'f["l4"]["TCP"]["destination_port"]')
  [[ -n "${port:-}" ]]
}
wait_for "a connection that legacy-access allows" 240 legacy
echo "$who" >"${C}/17/client"
echo "$port" >"${C}/17/port"

for q in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17; do wait_for "Question ${q} to pass" 240 "q${q}"; done
info "Solved. Score it with: make mock-score EXAM=ckne"
