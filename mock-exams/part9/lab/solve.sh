#!/usr/bin/env bash
# Reference solution for the Part IX simulator (used by the test loop).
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

# Question 5 first: it restarts the Cilium agents.
helm upgrade cilium "${CHART[@]}" --reuse-values --set encryption.enabled=true --set encryption.type=wireguard \
  --wait --timeout 10m >/dev/null
kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
key() { kubectl get ciliumnode "$W2" -o jsonpath='{.metadata.annotations.network\.cilium\.io/wg-pub-key}'; }
has_key() { [[ -n "$(key)" ]]; }
wait_for "kbook-worker2's WireGuard key" 120 has_key
key >"${C}/5/peer-key"

# Question 1: default deny, DNS, and web -> api -> db on 8080.
kubectl -n p9-shop apply -f - >/dev/null <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: dns
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {port: 53, protocol: UDP}
        - {port: 53, protocol: TCP}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: web
spec:
  podSelector:
    matchLabels: {app: web}
  policyTypes: [Egress]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: api}
      ports:
        - {port: 8080, protocol: TCP}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: api
spec:
  podSelector:
    matchLabels: {app: api}
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: web}
      ports:
        - {port: 8080, protocol: TCP}
  egress:
    - to:
        - podSelector:
            matchLabels: {app: db}
      ports:
        - {port: 8080, protocol: TCP}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: db
spec:
  podSelector:
    matchLabels: {app: db}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: api}
      ports:
        - {port: 8080, protocol: TCP}
YAML

# Question 2: the namespace's real label, and ledger's container port.
kubectl -n p9-pay patch networkpolicy ledger-ingress --type=json -p '[
  {"op": "replace", "path": "/spec/ingress/0/from/0/namespaceSelector/matchLabels", "value": {"team": "operations"}},
  {"op": "replace", "path": "/spec/ingress/0/ports/0/port", "value": 8080}]' >/dev/null

# Question 3: HTTP rules for frontend.
kubectl -n p9-web apply -f - >/dev/null <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: catalog
spec:
  endpointSelector:
    matchLabels: {app: catalog}
  ingress:
    - fromEndpoints:
        - matchLabels: {app: frontend}
      toPorts:
        - ports:
            - {port: "8080", protocol: TCP}
          rules:
            http:
              - {method: GET, path: /hostname}
              - {method: GET, path: /clientip}
YAML

# Question 4: deny one address for the low-trust namespaces, and nothing else.
kubectl apply -f - >/dev/null <<YAML
apiVersion: cilium.io/v2
kind: CiliumClusterwideNetworkPolicy
metadata:
  name: block-metadata
spec:
  endpointSelector:
    matchLabels:
      io.cilium.k8s.namespace.labels.trust: low
  enableDefaultDeny:
    egress: false
  egressDeny:
    - toCIDR:
        - ${METADATA_IP}/32
YAML

# Question 6: sidecars, then mutual TLS only.
kubectl -n p9-bank rollout restart deployment >/dev/null
kubectl -n p9-bank rollout status deployment --timeout=300s >/dev/null
strict() {
  kubectl -n p9-bank apply -f - <<'YAML'
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
spec:
  mtls:
    mode: STRICT
YAML
}
wait_for "istiod's webhook to accept the PeerAuthentication" 180 strict

# Question 7: an HTTPS listener whose certificate cert-manager issues.
kubectl -n p9-store annotate gateway store cert-manager.io/cluster-issuer=p9-ca cert-manager.io/duration=1440h --overwrite >/dev/null
kubectl -n p9-store patch gateway store --type=json -p '[{"op": "add", "path": "/spec/listeners/-", "value":
  {"name": "https", "protocol": "HTTPS", "port": 443, "hostname": "store.p9.test",
   "tls": {"mode": "Terminate", "certificateRefs": [{"name": "store-tls"}]}}}]' >/dev/null

# Question 8: tokens checked, and two ways in. Retried: istiod's webhook can be
# unreachable for a moment after the Cilium agents restart.
hr_policies() {
  kubectl -n p9-hr apply -f - <<YAML
apiVersion: security.istio.io/v1
kind: RequestAuthentication
metadata:
  name: payroll
spec:
  selector:
    matchLabels: {app: payroll}
  jwtRules:
    - issuer: ${ISSUER}
      jwks: '$(tr -d '\n' <"${C}/8/jwks.json")'
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: payroll
spec:
  selector:
    matchLabels: {app: payroll}
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/p9-hr/sa/portal"]
      to:
        - operation:
            methods: ["GET"]
    - from:
        - source:
            requestPrincipals: ["${ISSUER}/*"]
      when:
        - key: request.auth.claims[groups]
          values: ["finance"]
YAML
}
wait_for "istiod's webhook to accept the payroll policies" 180 hr_policies

# A sidecar can still hold connections opened before a policy changed; each
# answers once more under the old policy. Two clean passes in a row.
all_pass() { KBOOK_REQUIRE_ALL=1 bash "${here}/verify.sh" >/dev/null 2>&1; }
twice() { all_pass && all_pass; }
wait_for "every question to take effect" 420 twice
