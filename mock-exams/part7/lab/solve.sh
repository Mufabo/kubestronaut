#!/usr/bin/env bash
# Reference solution for the Part VII simulator.
set -euo pipefail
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

# 1 and 2: a NodePort Service, an address pool, and a LoadBalancer Service.
k apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: Service
metadata:
  name: store-np
  namespace: p7-store
spec:
  type: NodePort
  selector: {app: store}
  ports:
    - {port: 80, targetPort: 8080, nodePort: 30070}
---
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: p7-pool
spec:
  blocks:
    - cidr: 172.18.70.0/29
---
apiVersion: v1
kind: Service
metadata:
  name: store-lb
  namespace: p7-store
spec:
  type: LoadBalancer
  selector: {app: store}
  ports:
    - {port: 80, targetPort: 8080}
YAML
lb_ip() { k -n p7-store get service store-lb -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null; }
wait_for "store-lb's address" 60 lb_ip
lb_ip > "${C}/2/ip"

# 3: no kube-proxy; Cilium's own table on kbook-worker.
k -n kube-system get pods -l k8s-app=kube-proxy -o name | wc -l > "${C}/3/kube-proxy"
agent="$(k -n kube-system get pods -l k8s-app=cilium --field-selector "spec.nodeName=${CLUSTER_NAME}-worker" -o name)"
ip="$(k -n p7-store get service inventory -o jsonpath='{.spec.clusterIP}')"
# A frontend line is "ID FRONTEND TYPE 1 => BACKEND (active)"; further
# backends follow on lines of their own ("2 => BACKEND (active)").
k -n kube-system exec "$agent" -c cilium-agent -- cilium-dbg service list |
  python3 -c '
import sys
fe, on = sys.argv[1], False
for line in sys.stdin:
    f = line.split()
    if len(f) > 1 and f[0].isdigit() and f[1] != "=>":
        on = f[1] == fe
    if on and "=>" in f:
        print(f[f.index("=>") + 1].split("/")[0])' "${ip}:80/TCP" > "${C}/3/backends"

# 4: the probe checked port 9090; the server listens on 8080.
k -n p7-api patch deployment api --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/port","value":8080}]' >/dev/null

# 5
k -n p7-node patch service node-agent -p '{"spec":{"internalTrafficPolicy":"Local"}}' >/dev/null

# 6: a stub domain and a host entry in the cluster's Corefile, then a restart.
partner="$(k -n p7-dns get service partner-dns -o jsonpath='{.spec.clusterIP}')"
new="$(mktemp)"
trap 'rm -f "$new"' EXIT
corefile | PARTNER="$partner" python3 -c '
import os, sys
out = []
for line in sys.stdin.read().rstrip("\n").splitlines():
    out.append(line)
    if line.strip() == "ready":
        out += ["    hosts {", "       10.70.0.10 legacy.p7.internal", "       fallthrough", "    }"]
out += ["partner.example:53 {", "    errors", "    cache 30", "    forward . %s" % os.environ["PARTNER"], "}"]
print("\n".join(out))' > "$new"
k -n kube-system create configmap coredns --from-file=Corefile="$new" --dry-run=client -o yaml | k replace -f - >/dev/null
k -n kube-system rollout restart deployment coredns >/dev/null
k -n kube-system rollout status deployment coredns --timeout=180s >/dev/null

# 7: the Gateway, the Route, and grants in both backend namespaces.
k apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: edge
  namespace: p7-gw
spec:
  gatewayClassName: cilium
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: All
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: shop
  namespace: p7-gw
spec:
  parentRefs:
    - name: edge
  hostnames: ["shop.p7.example"]
  rules:
    - matches:
        - path: {type: PathPrefix, value: /search}
      filters:
        - type: URLRewrite
          urlRewrite:
            path: {type: ReplacePrefixMatch, replacePrefixMatch: /}
      backendRefs:
        - {name: search, namespace: p7-api, port: 80}
    - backendRefs:
        - {name: store, namespace: p7-store, port: 80}
---
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: routes-from-p7-gw
  namespace: p7-api
spec:
  from:
    - {group: gateway.networking.k8s.io, kind: HTTPRoute, namespace: p7-gw}
  to:
    - {group: "", kind: Service}
---
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: routes-from-p7-gw
  namespace: p7-store
spec:
  from:
    - {group: gateway.networking.k8s.io, kind: HTTPRoute, namespace: p7-gw}
  to:
    - {group: "", kind: Service}
YAML

# 8: selector typo, wrong targetPort, and a policy that lets only frontends in.
k -n p7-shop patch service checkout --type=json -p '[
  {"op":"replace","path":"/spec/selector","value":{"app":"checkout"}},
  {"op":"replace","path":"/spec/ports/0/targetPort","value":"http"}]' >/dev/null
k -n p7-shop patch networkpolicy checkout-ingress --type=json -p '[{"op":"add","path":"/spec/ingress/-","value":
  {"from":[{"podSelector":{"matchLabels":{"app":"client"}}}],"ports":[{"protocol":"TCP","port":8080}]}}]' >/dev/null

# Wait until everything has settled, so scoring sees the final state.
k -n p7-api rollout status deployment/api --timeout=180s >/dev/null
no_old() {
  [[ -z "$(k -n p7-api get pods -l app=api -o jsonpath='{range .items[?(@.metadata.deletionTimestamp)]}{.metadata.name}{end}')" ]] &&
    [[ "$(coredns_pods | wc -l)" -eq "$(k -n kube-system get pods -l k8s-app=kube-dns -o name | wc -l)" ]]
}
wait_for "old Pods to be gone" 120 no_old
programmed() { [[ "$(k -n p7-gw get gateway edge -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)" == True ]]; }
wait_for "the Gateway edge to be Programmed" 120 programmed
serves() {
  local addr; addr="$(k -n p7-gw get gateway edge -o jsonpath='{.status.addresses[0].value}')"
  [[ "$(docker exec p7-outside curl -s -m 3 -H 'Host: shop.p7.example' "http://${addr}/search/hostname")" == search-* ]] &&
    [[ "$(k -n p7-shop exec client -- curl -s -m 3 http://checkout/hostname)" == checkout-* ]]
}
wait_for "the Gateway and checkout to answer" 120 serves
