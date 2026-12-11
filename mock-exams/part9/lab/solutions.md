# Part IX simulator: solutions

Read these after scoring. Every answer starts with
`kubectl config use-context p9-a`.

## Question 1 | Three tiers, nothing else

A default deny for both directions, DNS for every Pod, and an allow at both
ends of each connection. The ports are the Pods' (8080), not the Services'
(80): NetworkPolicy sees the packet after the Service has been translated
(Chapter 64).

```bash
kubectl -n p9-shop apply -f - <<'YAML'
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
kubectl -n p9-shop exec deploy/web -c shell -- curl -s -m 3 http://api/hostname
kubectl -n p9-shop exec deploy/web -c shell -- curl -s -m 3 http://db/hostname; echo "exit $?"
```

The second request must time out (exit 28). Forgetting the egress allow for
DNS is the classic mistake: every name lookup then times out, and `curl`
reports that it could not resolve the host.

## Question 2 | The ledger's visitors

Two faults. The `namespaceSelector` asks for `team: ops`, but `p9-ops` is
labelled `team=operations`. And the port is the Service's (80); the policy
must name the Pod's port (8080).

```bash
kubectl get namespace p9-ops --show-labels
kubectl -n p9-pay get pods -l app=ledger -o jsonpath='{.items[0].spec.containers[0].ports}'; echo
kubectl -n p9-pay patch networkpolicy ledger-ingress --type=json -p '[
  {"op": "replace", "path": "/spec/ingress/0/from/0/namespaceSelector/matchLabels", "value": {"team": "operations"}},
  {"op": "replace", "path": "/spec/ingress/0/ports/0/port", "value": 8080}]'
kubectl -n p9-ops exec deploy/monitor -c shell -- curl -s -m 3 http://ledger.p9-pay/hostname
```

Keep `namespaceSelector` and `podSelector` in the same `from` entry: that
means "monitor Pods in `p9-ops`". As two entries they would let in every Pod
of `p9-ops` (including `backup`) and every `monitor` Pod in `p9-pay`.

## Question 3 | Read-only catalog

An HTTP rule sends the matching traffic through Cilium's proxy, which answers
`403` for any request no rule allows. A Pod that no rule names (`scraper`) is
dropped before the proxy, so it gets no answer at all. The proxy compares
`path` with the whole path, query string included, so `/echo?msg=p9` is
refused even if you allowed `/echo` (Chapter 65).

```bash
kubectl -n p9-web apply -f - <<'YAML'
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
kubectl -n p9-web exec deploy/frontend -c shell -- curl -s -o /dev/null -w '%{http_code}\n' -X POST http://catalog/hostname
```

## Question 4 | No metadata for the untrusted

Cilium gives every Pod its namespace's labels as
`io.cilium.k8s.namespace.labels.<key>`, so one cluster-wide policy can select
by namespace label. A policy that selects a Pod normally puts that direction
into default deny; `enableDefaultDeny: {egress: false}` keeps everything else
open, and `egressDeny` takes away only the one address.

```bash
kubectl apply -f - <<'YAML'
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
        - 172.18.90.254/32
YAML
kubectl -n p9-guest exec deploy/guest -c shell -- curl -s -m 3 http://172.18.90.254/hostname; echo "exit $?"
kubectl -n p9-guest exec deploy/guest -c shell -- curl -s -m 3 http://172.18.90.10:8080/hostname
```

Without `enableDefaultDeny: {egress: false}`, the guests lose DNS and the
partner too.

## Question 5 | Encrypt the wire

```bash
helm -n kube-system list
helm upgrade cilium cilium --repo https://helm.cilium.io --version 1.20.5 -n kube-system \
  --reuse-values --set encryption.enabled=true --set encryption.type=wireguard
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg encrypt status
kubectl get ciliumnode kbook-worker2 -o jsonpath='{.metadata.annotations.network\.cilium\.io/wg-pub-key}' > /tmp/kbook/part9/5/peer-key
```

`--reuse-values` keeps every other setting of the release; without it, Helm
falls back to the chart's defaults and kube-proxy replacement, LB-IPAM, and
Gateway API would be switched off. The agents read the new setting only after
they restart. The key could also be read from `cilium-dbg encrypt status` on
another node's agent, which lists its peers.

## Question 6 | The bank speaks only mTLS

The injection webhook acts only when a Pod is created, so the running Pods
need a restart. Then require mutual TLS for the namespace.

```bash
kubectl -n p9-bank rollout restart deployment
kubectl -n p9-bank rollout status deployment
kubectl -n p9-bank apply -f - <<'YAML'
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
spec:
  mtls:
    mode: STRICT
YAML
kubectl -n p9-bank exec deploy/teller -c shell -- curl -s -m 3 http://ledger/hostname
kubectl -n p9-dev exec deploy/tester -c shell -- curl -s -m 3 http://ledger.p9-bank/hostname; echo "exit $?"
```

The tester's plain-text connection is reset by `ledger`'s sidecar (curl exit
56). Applying the PeerAuthentication before the restart cuts `teller` off for
as long as it has no sidecar.

## Question 7 | HTTPS for the store

cert-manager's Gateway support reads two annotations on the Gateway and
creates a Certificate for every HTTPS listener with a `hostname` and a
`certificateRefs` entry: the Certificate is named after the Secret.

```bash
kubectl -n p9-store annotate gateway store cert-manager.io/cluster-issuer=p9-ca cert-manager.io/duration=1440h
kubectl -n p9-store patch gateway store --type=json -p '[{"op": "add", "path": "/spec/listeners/-", "value":
  {"name": "https", "protocol": "HTTPS", "port": 443, "hostname": "store.p9.test",
   "tls": {"mode": "Terminate", "certificateRefs": [{"name": "store-tls"}]}}}]'
kubectl -n p9-store get certificate store-tls
addr=$(kubectl -n p9-store get gateway store -o jsonpath='{.status.addresses[0].value}')
docker exec p9-client curl -s --cacert /tmp/ca.crt --resolve "store.p9.test:443:${addr}" https://store.p9.test/hostname
```

The HTTPRoute `store` names the Gateway without a `sectionName`, so it is
attached to the new listener as well. Annotate before (or together with) the
listener. A certificate issued without a duration (90 days) is not reissued
when you add the annotation afterwards; delete the Secret to get a new one.
(Changing a duration that was already set does reissue: cert-manager compares
it with its last CertificateRequest.)

## Question 8 | Who may see the payroll

`RequestAuthentication` checks a token only when there is one: a bad token
gets `401`, no token passes. The `AuthorizationPolicy` then decides: an
`ALLOW` policy lets through only what one of its rules matches, so the two
rules below leave everything else at `403` (Chapter 68).

```bash
kubectl -n p9-hr apply -f - <<YAML
apiVersion: security.istio.io/v1
kind: RequestAuthentication
metadata:
  name: payroll
spec:
  selector:
    matchLabels: {app: payroll}
  jwtRules:
    - issuer: https://auth.p9.test
      jwks: '$(cat /tmp/kbook/part9/8/jwks.json)'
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
            requestPrincipals: ["https://auth.p9.test/*"]
      when:
        - key: request.auth.claims[groups]
          values: ["finance"]
YAML
t=$(cat /tmp/kbook/part9/8/finance.jwt)
kubectl -n p9-dev exec deploy/tester -c shell -- curl -s -o /dev/null -w '%{http_code}\n' -X POST -H "Authorization: Bearer $t" http://payroll.p9-hr/hostname
```

Test each case twice: a connection a sidecar opened before the change can
answer once more under the old rules.
