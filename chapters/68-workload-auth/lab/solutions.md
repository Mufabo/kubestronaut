# Chapter 68 lab: solutions

The lab runs on the `cilium-kpr` profile, with Istio (sidecars in
`ch68-shop` and `ch68-dev`) and Cilium's mutual authentication. A helper for
testing:

```bash
call() {  # call <namespace>/<deployment> <method> <url> [curl options]
  kubectl -n "${1%%/*}" exec deploy/"${1#*/}" -- curl -s -m 5 -X "$2" "${@:4}" -w ' (HTTP %{http_code})\n' "$3"
}
```

## Task 1: Deny by default

An AuthorizationPolicy without `selector` applies to every workload in its
namespace; without `action` it is ALLOW; without `rules` it matches nothing.
Once an ALLOW policy selects a workload, every request no ALLOW rule matches
is denied:

```bash
kubectl apply -f - <<'YAML'
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: allow-nothing
  namespace: ch68-shop
spec: {}
YAML
call ch68-shop/web GET http://catalog.ch68-shop/hostname
call ch68-dev/tester GET http://catalog.ch68-shop/hostname
```

Both get `RBAC: access denied (HTTP 403)`. The policy takes a few seconds to
reach the sidecars. A DENY policy for everything would also refuse
`catalog`'s callers, but DENY wins over every ALLOW, so Tasks 2 to 4 could
never open anything.

## Task 2: api for web

`web` runs as the ServiceAccount `web`, so its identity is
`cluster.local/ns/ch68-shop/sa/web`:

```bash
kubectl apply -f - <<'YAML'
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: api
  namespace: ch68-shop
spec:
  selector:
    matchLabels:
      app: api
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/ch68-shop/sa/web"]
      to:
        - operation:
            methods: ["GET"]
            paths: ["/hostname", "/echo"]
YAML
call ch68-shop/web GET 'http://api.ch68-shop/echo?msg=hi'
call ch68-shop/web POST 'http://api.ch68-shop/echo?msg=hi'
call ch68-shop/checkout GET http://api.ch68-shop/hostname
```

Paths are matched without the query string, so `/echo` covers
`/echo?msg=hi`. `methods` and `paths` in one `operation` must both match.

## Task 3: Fix orders

```bash
kubectl -n ch68-shop get authorizationpolicy orders -o yaml
kubectl -n ch68-shop get pod -l app=orders -o jsonpath='{.items[0].spec.containers[0].ports}'
```

The policy allows `checkout`'s POSTs on port 80, the Service's port. The
sidecar of `orders` sees the connection after the Service has sent it to the
container port, 8080, so the rule never matches and `checkout` gets 403 like
everyone else. To see it, turn on the RBAC log of the sidecar
(`istioctl proxy-config log deploy/orders -n ch68-shop --level rbac:debug`,
then `kubectl -n ch68-shop logs deploy/orders -c istio-proxy`): `enforced
denied, matched policy none`. Change the port:

```bash
kubectl -n ch68-shop patch authorizationpolicy orders --type=json \
  -p '[{"op": "replace", "path": "/spec/rules/0/to/0/operation/ports", "value": ["8080"]}]'
call ch68-shop/checkout POST 'http://orders.ch68-shop/echo?msg=hi'
call ch68-shop/web POST 'http://orders.ch68-shop/echo?msg=hi'
```

Removing `ports` works too. Deleting the policy does not: with Task 1's
default deny, nobody could reach `orders`, and without it, everybody could.

## Task 4: Tokens for reports

RequestAuthentication checks the tokens that come in; an AuthorizationPolicy
requires one, with the claim:

```bash
kubectl apply -f - <<YAML
apiVersion: security.istio.io/v1
kind: RequestAuthentication
metadata:
  name: reports
  namespace: ch68-shop
spec:
  selector:
    matchLabels:
      app: reports
  jwtRules:
    - issuer: https://auth.ch68.test
      jwks: '$(tr -d '\n' </tmp/kbook/ch68/jwks.json)'
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: reports
  namespace: ch68-shop
spec:
  selector:
    matchLabels:
      app: reports
  action: ALLOW
  rules:
    - from:
        - source:
            requestPrincipals: ["https://auth.ch68.test/*"]
      when:
        - key: request.auth.claims[groups]
          values: ["finance"]
YAML
for t in finance staff expired forged; do
  printf '%-8s ' $t; call ch68-legacy/outsider GET http://reports.ch68-shop/hostname -H "Authorization: Bearer $(cat /tmp/kbook/ch68/$t.jwt)"
done
call ch68-legacy/outsider GET http://reports.ch68-shop/hostname
```

`finance` gets 200; `staff` and no token get 403 (`RBAC: access denied`);
`expired` gets `Jwt is expired` and `forged` `Jwt verification fails`, both
401. `outsider` has no sidecar, so its requests have no peer identity: the
rule must not name a principal or a namespace. `groups` is a list in the
token; the condition matches when any element is `finance`.

## Task 5: Authenticated identities for vault

```bash
kubectl -n ch68-vault get ciliumnetworkpolicy vault -o yaml
kubectl -n ch68-vault patch ciliumnetworkpolicy vault --type=json \
  -p '[{"op": "add", "path": "/spec/ingress/0/authentication", "value": {"mode": "required"}}]'
V=$(kubectl -n ch68-vault get pod vault -o jsonpath='{.status.podIP}')
kubectl -n ch68-vault exec teller -- curl -s -m 5 -w ' (HTTP %{http_code}, %{time_total} s)\n' http://$V:8080/hostname
kubectl -n ch68-vault exec intruder -- curl -s -m 3 -w ' (HTTP %{http_code})\n' http://$V:8080/hostname
agent=$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=kbook-worker2 -o name)
kubectl -n kube-system exec $agent -c cilium-agent -- cilium-dbg bpf auth list
kubectl -n ch68-vault get ciliumendpoints
```

The first request takes about a second longer: its first SYN is dropped
(`Authentication required`), the two agents authenticate the identities with
their SPIRE certificates, and the retransmission gets through. The auth
table on kbook-worker2 lists vault's identity as the source and teller's as
the destination, with the type `spire`; compare the numbers with the
CiliumEndpoints. `intruder` is still dropped by the policy.
