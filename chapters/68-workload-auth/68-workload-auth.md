# Chapter 68: Pod-level authentication and authorization

> **Exams:** CKNE · D4 Network Security and Policy (Implementing Pod-level Authentication and Authorization)
> **Difficulty:** Advanced
> **Time:** ~50 min reading, ~45 min lab
> **Lab tier:** 1 (kind, profile `cilium-kpr`; the lab installs Istio and turns on Cilium's mutual authentication itself)
> **Prerequisites:** Chapter 61 (service mesh), Chapter 65 (Cilium's policies), Chapter 66 (mutual TLS and PeerAuthentication)

## Learning objectives

After this chapter you can:

- Tell peer authentication (which workload is calling) from request authentication (which user the request is for), and say what proves each
- Read a workload's SPIFFE identity from its certificate, and write it as an Istio principal
- Write Istio AuthorizationPolicies that allow or deny by identity, namespace, method, path, and port, and predict which one decides a request
- Accept only requests that carry a valid JSON Web Token with the right claims, with RequestAuthentication and AuthorizationPolicy together
- Find out why a request was refused, from the response code and the sidecar's RBAC log
- Turn on Cilium's mutual authentication with SPIRE, require it in a CiliumNetworkPolicy, and see it in Hubble and the agent's auth table

## Concepts

### Three questions about every request

Chapter 64's NetworkPolicies decide by address and label: they know which Pod
sent a packet, but nothing proves it, and they cannot see a request's method
or path. Chapter 66 gave each mesh workload a certificate. This chapter uses
that certificate, and a token carried in the request, to answer three
questions:

| Question | Istio resource | What proves it | Available to policies as |
| --- | --- | --- | --- |
| Which workload is calling? (**peer authentication**) | PeerAuthentication (Chapter 66) | the client's mutual TLS certificate | `source.principal`, `source.namespace` |
| Which user is the request for? (**request authentication**) | RequestAuthentication | a JWT in the request, signed by an issuer you trust | `request.auth.principal`, `request.auth.claims[...]` |
| Is this caller allowed to do this? (**authorization**) | AuthorizationPolicy | the two answers above, plus the request itself | rules on sources, operations, and conditions |

Authentication without authorization only labels a request; authorization
without authentication decides on claims nobody checked. The sidecar of the
receiving workload answers all three, in that order, before the request
reaches the application.

### Workload identity

Every workload in the mesh has a SPIFFE identity (Chapter 61): istiod,
the mesh's CA, gives its sidecar a short-lived X.509 certificate whose
subject alternative name is
`spiffe://cluster.local/ns/<namespace>/sa/<service account>`. SPIFFE calls
such a certificate an **SVID** (SPIFFE Verifiable Identity Document), and
`cluster.local` is the **trust domain**: all identities one CA vouches for.

The identity comes from the ServiceAccount, not from the Pod's name or
labels. Two Deployments that run as the same ServiceAccount are the same
caller to every policy, and a Deployment that changes its ServiceAccount
becomes a different caller. Policies write an identity without the scheme, as
a **principal**: `cluster.local/ns/shop/sa/web`.

A principal exists only when the request arrived over Istio's mutual TLS.
A caller outside the mesh sends plain text (accepted while PeerAuthentication
is `PERMISSIVE`), and its requests have no principal and no source
namespace: every rule that names one fails for them.

### AuthorizationPolicy

An **AuthorizationPolicy** selects workloads (with `selector`, or the whole
namespace without one; in `istio-system`, the whole mesh) and has an
`action` and a list of `rules`. A rule matches a request when all of its
parts match:

- `from`: sources, by `principals`, `namespaces`, `ipBlocks`, or
  `requestPrincipals` (and `not...` versions of each).
- `to`: operations, by `methods`, `paths`, `ports`, or `hosts`.
- `when`: conditions on other attributes, such as
  `request.auth.claims[groups]` or `source.ip`.

Within a list the entries are alternatives (OR); within one entry, the fields
must all match (AND). Paths accept a `*` at the start or the end, and match
the path with its query string removed.

The sidecar evaluates the policies that select a workload in a fixed order:

1. `CUSTOM` policies (an external authorizer) can deny.
2. Any matching `DENY` policy denies.
3. If no `ALLOW` policy selects the workload, the request is allowed.
4. If any `ALLOW` policy matches, the request is allowed; otherwise it is
   denied.

So the first `ALLOW` policy on a workload changes its default from "allow
everything" to "deny what no rule allows", and a `DENY` always wins over an
`ALLOW`. A policy with an empty spec (`spec: {}`) is an `ALLOW` policy with
no rules: it selects every workload in its namespace and matches nothing,
so it denies everything there until other `ALLOW` policies open single paths.
That is the mesh's **default deny**. `AUDIT` policies only mark requests for
logging.

A refused HTTP request gets `403` with the body `RBAC: access denied`, from
the server's sidecar; a refused TCP connection is closed. Two details cause
most surprises:

- `ports` in a rule is the port the workload listens on (the container port),
  not the Service's port: the sidecar sees the connection after the Service
  has translated it.
- A `principals` or `namespaces` rule never matches a caller without a
  sidecar. Require mutual TLS (PeerAuthentication `STRICT`) if such callers
  must be refused outright, rather than reach the policy.
- A change reaches the sidecar within seconds, but a connection that the
  caller's sidecar opened before it can carry one more request under the old
  rules. Test a change twice.

### Request authentication with JWTs

A **JWT** (JSON Web Token) is three base64url parts joined by dots: a header
(the signing algorithm and key ID), a payload of **claims** (`iss` the
issuer, `sub` the subject, `exp` the expiry, `aud` the audience, and any
others, such as `groups`), and a signature over the first two. Anyone can
read a JWT; only the holder of the issuer's private key can make one whose
signature checks out. The issuer publishes its public keys as a **JWKS**
(JSON Web Key Set).

A **RequestAuthentication** tells a workload's sidecar which issuers to
trust (`jwtRules`: `issuer`, and the keys in `jwks` or at a `jwksUri`). The
sidecar then checks the token in the `Authorization: Bearer` header:

- A valid token sets the **request principal** `<iss>/<sub>` and makes its
  claims available to policies.
- An invalid token (bad signature, expired, wrong issuer) gets `401`, with a
  body such as `Jwt is expired` or `Jwt verification fails`.
- No token at all is accepted, with no request principal.

That last point is the classic mistake: RequestAuthentication alone does not
require a token. An AuthorizationPolicy does, with
`requestPrincipals: ["*"]` (or a specific issuer) in a rule's `from`, and
conditions on claims in `when`.

### Cilium's mutual authentication

Cilium offers its own, without a sidecar. Turn on
`authentication.mutual.spire` in its Helm values, and Cilium installs
**SPIRE** (the SPIFFE Runtime Environment): a server with its own CA, and an
agent on every node. The Cilium operator registers one SPIFFE ID per Cilium
security identity, `spiffe://spiffe.cilium/identity/<number>`.

A CiliumNetworkPolicy rule with `authentication: {mode: required}` then
allows traffic only once the two endpoints' identities have authenticated
each other. The first packet between a new pair of identities is dropped
(Hubble says `Authentication required`), the two Cilium agents complete a
mutual TLS handshake with the identities' SVIDs over their own port (4250),
and the result goes into the BPF **auth table**, valid until the
certificates expire. The client's TCP retransmission a second later goes
through, and so does everything after it.

This is **mutual authentication** of identities, not of connections: the
traffic itself is not encrypted (combine it with WireGuard, Chapter 66), and
the policy decides at layer 3 and 4, by identity and port. Cilium calls the
feature beta.

### Packet walk: a request with a token through the sidecar

```mermaid
sequenceDiagram
    participant C as client Pod (no sidecar)
    participant S as api's sidecar (Envoy)
    participant A as api container
    C->>S: GET /clientip, Authorization: Bearer <JWT>
    S->>S: PeerAuthentication PERMISSIVE: plain text accepted, no principal
    S->>S: RequestAuthentication: signature, issuer, expiry OK, request principal iss/sub
    S->>S: AuthorizationPolicy: no DENY matches; ALLOW rule with requestPrincipals and groups=admin matches
    S->>A: GET /clientip (localhost)
    A->>S: 200
    S->>C: 200
```

*Text description:* A client outside the mesh sends a request with a JWT in
its Authorization header to the api Pod. The api's sidecar accepts the plain
text because mutual TLS is permissive, so the request has no peer principal.
The sidecar checks the token's signature against the issuer's keys, and its
issuer and expiry, and records the request principal and claims. It then
evaluates the AuthorizationPolicies: no DENY policy matches, and an ALLOW
rule that requires a request principal and the claim `groups` = `admin`
does. Only then does it pass the request to the api container over
localhost, and return the answer to the client.

> **Why this matters for Kubernetes:** Addresses change with every Pod, and
> labels are whatever someone wrote. A certificate tied to a ServiceAccount
> and a token signed by an identity provider are evidence, so policies built
> on them still hold when an attacker controls a Pod's address or labels:
> that is the "never trust the network" part of zero trust.

## Guided walkthrough

The walkthrough runs on the `cilium-kpr` profile (`make cluster
PROFILE=cilium-kpr`) with `istioctl` and `helm` at the versions in
`versions.env`. Steps 1 to 7 use Istio; Step 8 turns on Cilium's mutual
authentication, which restarts the Cilium agents. Run it from the
repository's root, and clean up at the end.

### Step 1: A shop with three kinds of caller

Install Istio's control plane (istiod only, for sidecars), and the
workloads: `api` in the mesh namespace `shop`, with two callers there (`web`
and `checkout`), a caller in another mesh namespace (`dev/tester`), and one
outside the mesh (`legacy/tester`, no sidecar). Each workload in `shop` runs
as its own ServiceAccount.

```bash
istioctl install -y --set profile=minimal
kubectl apply -f chapters/68-workload-auth/manifests/shop.yaml -f chapters/68-workload-auth/manifests/callers.yaml
```

```text
✔ Istiod installed 🧠
- Pruning removed resources
✔ Installation complete
namespace/shop created
serviceaccount/api created
serviceaccount/web created
serviceaccount/checkout created
deployment.apps/api created
service/api created
deployment.apps/web created
deployment.apps/checkout created
namespace/dev created
namespace/legacy created
deployment.apps/tester created
deployment.apps/tester created
```

```bash
kubectl -n shop get pods
kubectl -n dev get pods
kubectl -n legacy get pods
```

```text
NAME                       READY   STATUS    RESTARTS   AGE
api-5574c767b6-pg77q       2/2     Running   0          17s
checkout-7c69894cd-qx89w   2/2     Running   0          17s
web-969dd9f4b-xhbcs        2/2     Running   0          17s
NAME                      READY   STATUS    RESTARTS   AGE
tester-86dffdd976-2h284   2/2     Running   0          16s
NAME                      READY   STATUS    RESTARTS   AGE
tester-86dffdd976-26wd7   1/1     Running   0          16s
```

`api` is agnhost behind a Service on port 80, with its container on 8080.
The function `call` sends a request from a caller to it and prints the body
and the status:

```bash
call() {  # call <namespace>/<deployment> <method> <path> [curl options]
  local w=$1 m=$2 p=$3; shift 3
  printf '%-14s %-4s %-12s ' "$w" "$m" "$p"
  kubectl -n "${w%%/*}" exec deploy/"${w#*/}" -- curl -s -m 3 -X "$m" "$@" -w ' (HTTP %{http_code})\n' "http://api.shop$p"
}
call shop/web GET /hostname
call shop/web POST '/echo?msg=hi'
call shop/checkout GET /hostname
call dev/tester GET /hostname
call legacy/tester GET /hostname
```

```text
shop/web       GET  /hostname    api-5574c767b6-pg77q (HTTP 200)
shop/web       POST /echo?msg=hi hi (HTTP 200)
shop/checkout  GET  /hostname    api-5574c767b6-pg77q (HTTP 200)
dev/tester     GET  /hostname    api-5574c767b6-pg77q (HTTP 200)
legacy/tester  GET  /hostname    api-5574c767b6-pg77q (HTTP 200)
```

Everyone gets in: no policy selects `api` yet. `legacy/tester` sends plain
text, which the default PeerAuthentication mode, PERMISSIVE, accepts.

### Step 2: A workload's identity

The sidecar's certificate carries the identity. `istioctl proxy-config
secret` lists the certificates a sidecar holds, and its JSON has them in
base64:

```bash
istioctl proxy-config secret deploy/web -n shop
istioctl proxy-config secret deploy/web -n shop -o json |
  jq -r '.dynamicActiveSecrets[] | select(.name=="default") | .secret.tlsCertificate.certificateChain.inlineBytes' |
  base64 -d | openssl x509 -noout -issuer -dates -ext subjectAltName
kubectl -n shop get pods -o custom-columns=POD:.metadata.name,SERVICEACCOUNT:.spec.serviceAccountName
```

```text
RESOURCE NAME     TYPE           STATUS     VALID CERT     SERIAL NUMBER                        NOT AFTER                NOT BEFORE
default           Cert Chain     ACTIVE     true           d92f3f4617a559d5f2bab1ee4981f8c8     2026-12-12T18:21:03Z     2026-12-11T18:19:03Z
ROOTCA            CA             ACTIVE     true           924fb06f5f4c622eeaec7b67318289c2     2036-12-08T18:05:06Z     2026-12-11T18:05:06Z
issuer=O = cluster.local
notBefore=Dec 11 18:19:03 2026 GMT
notAfter=Dec 12 18:21:03 2026 GMT
X509v3 Subject Alternative Name: critical
    URI:spiffe://cluster.local/ns/shop/sa/web
POD                        SERVICEACCOUNT
api-5574c767b6-pg77q       api
checkout-7c69894cd-qx89w   checkout
web-969dd9f4b-xhbcs        web
```

The certificate lives for a day (istiod renews it well before), has no
subject at all, and names the workload only in its SAN:
`spiffe://cluster.local/ns/shop/sa/web`, from the ServiceAccount `web`. In a
policy, that is the principal `cluster.local/ns/shop/sa/web`.

### Step 3: Deny by default

An AuthorizationPolicy with an empty spec selects every workload in its
namespace and allows nothing:

```bash
cat chapters/68-workload-auth/manifests/allow-nothing.yaml
kubectl apply -f chapters/68-workload-auth/manifests/allow-nothing.yaml
```

```yaml
# An ALLOW policy without rules for every workload in shop: the default deny.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: allow-nothing
  namespace: shop
spec: {}
```

```text
authorizationpolicy.security.istio.io/allow-nothing created
```

A few seconds later:

```bash
call shop/web GET /hostname
call shop/checkout GET /hostname
call dev/tester GET /hostname
call legacy/tester GET /hostname
kubectl -n shop exec deploy/api -- curl -s -m 3 -w ' (HTTP %{http_code})\n' http://localhost:8080/hostname
```

```text
shop/web       GET  /hostname    RBAC: access denied (HTTP 403)
shop/checkout  GET  /hostname    RBAC: access denied (HTTP 403)
dev/tester     GET  /hostname    RBAC: access denied (HTTP 403)
legacy/tester  GET  /hostname    RBAC: access denied (HTTP 403)
api-5574c767b6-pg77q (HTTP 200)
```

Every caller gets 403 from `api`'s sidecar, in the mesh or not. The last
request, from inside the `api` Pod to its own container, does not pass the
sidecar's inbound listener: authorization guards what comes in, not the
Pod's own loopback.

Not every caller sees a change at the same moment. istiod pushes the new
configuration to the sidecar within a second or two, and new connections get
it at once, but a connection the caller's sidecar opened earlier (sidecars
keep connections to each other open for reuse) answers once more under the
old configuration before Envoy closes it. In one run, right after this
policy, `checkout` and `dev/tester` still got 200 once. Test a change twice.

### Step 4: Open one path for one identity

```bash
cat chapters/68-workload-auth/manifests/api-allow.yaml
kubectl apply -f chapters/68-workload-auth/manifests/api-allow.yaml
```

```yaml
# api: web's identity may GET /hostname and /echo.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: api
  namespace: shop
spec:
  selector:
    matchLabels: {app: api}
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/shop/sa/web"]
      to:
        - operation:
            methods: ["GET"]
            paths: ["/hostname", "/echo"]
```

```text
authorizationpolicy.security.istio.io/api created
```

```bash
call shop/web GET /hostname
call shop/web GET '/echo?msg=hi'
call shop/web POST '/echo?msg=hi'
call shop/web GET /clientip
call shop/checkout GET /hostname
```

```text
shop/web       GET  /hostname    api-5574c767b6-pg77q (HTTP 200)
shop/web       GET  /echo?msg=hi hi (HTTP 200)
shop/web       POST /echo?msg=hi RBAC: access denied (HTTP 403)
shop/web       GET  /clientip    RBAC: access denied (HTTP 403)
shop/checkout  GET  /hostname    RBAC: access denied (HTTP 403)
```

The rule matches when the source *and* the operation match: `web`'s GETs on
the two paths. `/echo` matched `/echo?msg=hi`, because paths are compared
without the query string. A POST, another path, or another identity matches
no rule, and `allow-nothing` and `api` are both ALLOW policies, so those
requests are denied.

### Step 5: A namespace, a port, and a caller without identity

The next policy lets in anything from the namespace `dev`, on port 80, the
port the callers dial:

```bash
cat chapters/68-workload-auth/manifests/api-dev.yaml
kubectl apply -f chapters/68-workload-auth/manifests/api-dev.yaml
call dev/tester GET /hostname
```

```yaml
# api: anything from the namespace dev, on port 80.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: api-dev
  namespace: shop
spec:
  selector:
    matchLabels:
      app: api
  rules:
    - from:
        - source:
            namespaces: ["dev"]
      to:
        - operation:
            ports: ["80"]
```

```text
authorizationpolicy.security.istio.io/api-dev created
dev/tester     GET  /hostname    RBAC: access denied (HTTP 403)
```

Still 403. The sidecar's RBAC logger says why:

```bash
istioctl proxy-config log deploy/api -n shop --level rbac:debug | grep rbac
call dev/tester GET /hostname >/dev/null
kubectl -n shop logs deploy/api -c istio-proxy --since=5s | grep enforced
```

```text
  rbac: debug
2026-12-11T18:21:39.228857Z	debug	envoy rbac external/envoy/source/extensions/filters/http/rbac/rbac_filter.cc:233	enforced denied, matched policy none	thread=28
```

`matched policy none`: no rule matched. The request reached `api`'s sidecar
after the Service had sent it to the container port, 8080, and that is the
port the sidecar compares. Use the container port:

```bash
kubectl -n shop patch authorizationpolicy api-dev --type=json \
  -p '[{"op": "replace", "path": "/spec/rules/0/to/0/operation/ports", "value": ["8080"]}]'
call dev/tester GET /hostname
```

```text
authorizationpolicy.security.istio.io/api-dev patched
dev/tester     GET  /hostname    api-5574c767b6-pg77q (HTTP 200)
```

Now add `legacy` to the namespaces, and call from there:

```bash
kubectl -n shop patch authorizationpolicy api-dev --type=json \
  -p '[{"op": "add", "path": "/spec/rules/0/from/0/source/namespaces/-", "value": "legacy"}]'
call legacy/tester GET /hostname
kubectl -n shop logs deploy/api -c istio-proxy --since=30s | grep enforced | tail -1
```

```text
authorizationpolicy.security.istio.io/api-dev patched
legacy/tester  GET  /hostname    RBAC: access denied (HTTP 403)
2026-12-11T18:21:58.068987Z	debug	envoy rbac external/envoy/source/extensions/filters/http/rbac/rbac_filter.cc:233	enforced denied, matched policy none	thread=28
```

`legacy/tester` has no sidecar, so its request arrived in plain text, with
no certificate: it has no principal and no source namespace, and the rule
cannot match it. A namespace in a policy is a claim the client's certificate
proves, not where its address comes from.

### Step 6: DENY wins

```bash
cat chapters/68-workload-auth/manifests/no-echo.yaml
kubectl apply -f chapters/68-workload-auth/manifests/no-echo.yaml
```

```yaml
# api: nobody may call /echo.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: no-echo
  namespace: shop
spec:
  selector:
    matchLabels: {app: api}
  action: DENY
  rules:
    - to:
        - operation:
            paths: ["/echo"]
```

```text
Warning: configured AuthorizationPolicy will deny all traffic to TCP ports under its scope due to the use of only HTTP attributes in a DENY rule; it is recommended to explicitly specify the port
authorizationpolicy.security.istio.io/no-echo created
```

The warning is about plain TCP traffic: a DENY rule with HTTP attributes
cannot be checked on a TCP connection, so Istio denies the whole connection
there, to be safe. `api` speaks HTTP, so only `/echo` is affected:

```bash
call shop/web GET '/echo?msg=hi'
call dev/tester GET '/echo?msg=hi'
call shop/web GET /hostname
istioctl x authz check deploy/api -n shop
istioctl proxy-config log deploy/api -n shop --level rbac:warning | grep rbac
```

```text
shop/web       GET  /echo?msg=hi RBAC: access denied (HTTP 403)
dev/tester     GET  /echo?msg=hi RBAC: access denied (HTTP 403)
shop/web       GET  /hostname    api-5574c767b6-pg77q (HTTP 200)
ACTION   AuthorizationPolicy   RULES
DENY     no-echo.shop          1
ALLOW    allow-nothing.shop    1
ALLOW    api-dev.shop          1
ALLOW    api.shop              1
```

```text
  rbac: warning
```

Both `api` (for `web`) and `api-dev` (for `dev`) allow `/echo`, and the DENY
policy still refuses it: DENY policies are evaluated first. `istioctl x
authz check` lists the policies the sidecar has loaded, in that order. The
last command turns the RBAC log back down.

### Step 7: Tokens

A real issuer (an identity provider) publishes its keys at a URL; here, a
private key on your machine plays the issuer `https://auth.example.test`.
The JWKS holds its public key: the modulus `n` in base64url, and the
exponent `e` (65537, `AQAB`).

```bash
J=$(mktemp -d)
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
openssl genrsa -out "$J/key.pem" 2048 2>/dev/null
N=$(openssl rsa -in "$J/key.pem" -noout -modulus | cut -d= -f2 | xxd -r -p | b64url)
JWKS='{"keys": [{"kty": "RSA", "kid": "ch68", "alg": "RS256", "use": "sig", "e": "AQAB", "n": "'$N'"}]}'
jwt() {  # jwt <claims as JSON> [private key]: a token signed with RS256
  local h p
  h=$(printf '{"alg":"RS256","typ":"JWT","kid":"ch68"}' | b64url)
  p=$(printf '%s' "$1" | b64url)
  echo "$h.$p.$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "${2:-$J/key.pem}" | b64url)"
}
NOW=$(date +%s)
ADMIN=$(jwt '{"iss":"https://auth.example.test","sub":"alice","groups":["admin"],"exp":'$((NOW + 3600))'}')
STAFF=$(jwt '{"iss":"https://auth.example.test","sub":"bob","groups":["staff"],"exp":'$((NOW + 3600))'}')
EXPIRED=$(jwt '{"iss":"https://auth.example.test","sub":"alice","groups":["admin"],"exp":'$((NOW - 60))'}')
openssl genrsa -out "$J/other.pem" 2048 2>/dev/null
FORGED=$(jwt '{"iss":"https://auth.example.test","sub":"mallory","groups":["admin"],"exp":'$((NOW + 3600))'}' "$J/other.pem")
echo "$ADMIN" | cut -c1-100
echo "$ADMIN" | cut -d. -f2 | tr '_-' '/+' | base64 -d 2>/dev/null; echo
echo "$JWKS" | cut -c1-120
```

```text
eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6ImNoNjgifQ.eyJpc3MiOiJodHRwczovL2F1dGguZXhhbXBsZS50ZXN0I
{"iss":"https://auth.example.test","sub":"alice","groups":["admin"],"exp":1797016929}
{"keys": [{"kty": "RSA", "kid": "ch68", "alg": "RS256", "use": "sig", "e": "AQAB", "n": "40sG_YxBPEewibXsS_27zlU_FaRuPBX
```

Anyone can decode the payload, as the second line did; only the signature
needs the key. `FORGED` claims the same issuer but is signed with another
key. Tell `api`'s sidecar to trust the issuer:

```bash
kubectl apply -f - <<YAML
apiVersion: security.istio.io/v1
kind: RequestAuthentication
metadata:
  name: api
  namespace: shop
spec:
  selector:
    matchLabels: {app: api}
  jwtRules:
    - issuer: https://auth.example.test
      jwks: '$JWKS'
YAML
call shop/web GET /hostname -H "Authorization: Bearer $FORGED"
call shop/web GET /hostname -H "Authorization: Bearer $EXPIRED"
call shop/web GET /hostname -H "Authorization: Bearer $ADMIN"
call shop/web GET /hostname
```

```text
requestauthentication.security.istio.io/api created
shop/web       GET  /hostname    Jwt verification fails (HTTP 401)
shop/web       GET  /hostname    Jwt is expired (HTTP 401)
shop/web       GET  /hostname    api-5574c767b6-pg77q (HTTP 200)
shop/web       GET  /hostname    api-5574c767b6-pg77q (HTTP 200)
```

Bad tokens get 401, before authorization runs. The last request carried no
token at all and still got through: RequestAuthentication does not require
one. An AuthorizationPolicy does, with `requestPrincipals`, and its `when`
can test claims:

```bash
cat chapters/68-workload-auth/manifests/api-admin.yaml
kubectl apply -f chapters/68-workload-auth/manifests/api-admin.yaml
```

```yaml
# api: /clientip for requests with a valid token whose groups claim has admin.
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: api-admin
  namespace: shop
spec:
  selector:
    matchLabels: {app: api}
  rules:
    - from:
        - source:
            requestPrincipals: ["https://auth.example.test/*"]
      to:
        - operation:
            paths: ["/clientip"]
      when:
        - key: request.auth.claims[groups]
          values: ["admin"]
```

```text
authorizationpolicy.security.istio.io/api-admin created
```

This time from `legacy/tester`, which has no sidecar and so no peer
identity; the token is all it has:

```bash
call legacy/tester GET /clientip
call legacy/tester GET /clientip -H "Authorization: Bearer $STAFF"
call legacy/tester GET /clientip -H "Authorization: Bearer $ADMIN"
call legacy/tester GET /clientip -H "Authorization: Bearer $EXPIRED"
call legacy/tester GET /clientip -H "Authorization: Bearer $FORGED"
```

```text
legacy/tester  GET  /clientip    RBAC: access denied (HTTP 403)
legacy/tester  GET  /clientip    RBAC: access denied (HTTP 403)
legacy/tester  GET  /clientip    127.0.0.6:54535 (HTTP 200)
legacy/tester  GET  /clientip    Jwt is expired (HTTP 401)
legacy/tester  GET  /clientip    Jwt verification fails (HTTP 401)
```

No token and the `staff` token are valid requests that no rule allows: 403.
The `admin` token's request principal is `https://auth.example.test/alice`
and its `groups` claim (a list) contains `admin`: 200. The body is the
client address `api` saw, `127.0.0.6`: the sidecar's own address for
traffic it passes to the application.

### Step 8: Cilium's mutual authentication

Now Cilium, without sidecars. Turn on mutual authentication with the SPIRE
that Cilium's chart installs. The SPIRE server in Cilium 1.20.5's chart runs
as UID 1000 and cannot create its API socket in the root-owned host
directory the chart mounts, so it stops right after it starts; running it as
root avoids that. The operator and the agents restart to pick up the
setting.

```bash
helm upgrade cilium cilium --repo https://helm.cilium.io --version 1.20.5 --namespace kube-system --reuse-values \
  --set authentication.enabled=true --set authentication.mutual.spire.enabled=true \
  --set authentication.mutual.spire.install.enabled=true \
  --set authentication.mutual.spire.install.server.securityContext.runAsUser=0 \
  --set authentication.mutual.spire.install.server.securityContext.runAsGroup=0 | grep -E '^(Release|STATUS|REVISION)'
kubectl -n kube-system rollout restart deployment/cilium-operator daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium >/dev/null
kubectl -n cilium-spire rollout status statefulset/spire-server >/dev/null
kubectl -n cilium-spire rollout status daemonset/spire-agent >/dev/null
kubectl -n cilium-spire get pods
kubectl -n kube-system get configmap cilium-config -o yaml | grep -E 'mesh-auth-(enabled|mutual-enabled|mutual-listener-port|spiffe-trust-domain)'
```

```text
Release "cilium" has been upgraded. Happy Helming!
STATUS: deployed
REVISION: 11
deployment.apps/cilium-operator restarted
daemonset.apps/cilium restarted
NAME                READY   STATUS    RESTARTS   AGE
spire-agent-jb9cl   1/1     Running   0          2m13s
spire-agent-wmwq5   1/1     Running   0          2m13s
spire-agent-xzbcl   1/1     Running   0          2m13s
spire-server-0      2/2     Running   0          2m7s
  mesh-auth-enabled: "true"
  mesh-auth-mutual-enabled: "true"
  mesh-auth-mutual-listener-port: "4250"
  mesh-auth-spiffe-trust-domain: spiffe.cilium
```

That took a little over two minutes here. Three Pods in a namespace without
sidecars: `vault` on kbook-worker2, `teller` and `intruder` on kbook-worker.
The operator registers a SPIFFE ID in SPIRE for each Cilium identity:

```bash
kubectl apply -f chapters/68-workload-auth/manifests/vault.yaml
kubectl -n vault wait --for=condition=Ready pod --all --timeout=120s
kubectl -n vault get ciliumendpoints
kubectl -n cilium-spire exec spire-server-0 -c spire-server -- /opt/spire/bin/spire-server entry show \
  -spiffeID spiffe://spiffe.cilium/identity/$(kubectl -n vault get ciliumendpoint vault -o jsonpath='{.status.identity.id}')
```

```text
namespace/vault created
pod/vault created
pod/teller created
pod/intruder created
pod/intruder condition met
pod/teller condition met
pod/vault condition met
NAME       SECURITY IDENTITY   ENDPOINT STATE   IPV4           IPV6
intruder   20502               ready            10.244.2.106
teller     41107               ready            10.244.2.108
vault      11806               ready            10.244.1.2
Found 1 entry
Entry ID                : bffcfcc8-7cae-4670-930c-6a94270a634d
SPIFFE ID               : spiffe://spiffe.cilium/identity/11806
Parent ID               : spiffe://spiffe.cilium/cilium-operator
Revision                : 0
X509-SVID TTL           : default
JWT-SVID TTL            : default
Selector                : cilium:mutual-auth
```

If the entry is missing, the operator has not caught up yet; it was
restarted a moment ago. The policy lets `teller` in on 8080, and only once
the two identities have authenticated:

```bash
cat chapters/68-workload-auth/manifests/vault-policy.yaml
kubectl apply -f chapters/68-workload-auth/manifests/vault-policy.yaml
V=$(kubectl -n vault get pod vault -o jsonpath='{.status.podIP}')
for i in 1 2 3; do kubectl -n vault exec teller -- curl -s -m 5 -w ' (HTTP %{http_code}, %{time_total} s)\n' http://$V:8080/hostname; done
kubectl -n vault exec intruder -- curl -s -m 3 -w ' (HTTP %{http_code})\n' http://$V:8080/hostname
```

```yaml
# vault: only teller, on port 8080, and only once their identities have
# authenticated each other.
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: vault
  namespace: vault
spec:
  endpointSelector:
    matchLabels: {app: vault}
  ingress:
    - fromEndpoints:
        - matchLabels: {app: teller}
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
      authentication:
        mode: required
```

```text
ciliumnetworkpolicy.cilium.io/vault created
vault (HTTP 200, 1.024281 s)
vault (HTTP 200, 0.002757 s)
vault (HTTP 200, 0.002602 s)
 (HTTP 000)
command terminated with exit code 28
```

The first request took a second; the others, three milliseconds. `intruder`
is not in the policy at all. Hubble (through the Relay, as in Chapter 64)
shows the first second:

```bash
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
flows() { kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server "$relay:80" -o compact "$@"; }
flows --to-pod vault/vault --since 2m | head -5
```

```text
Dec 11 18:18:25.399: vault/teller:44228 (ID:41107) <> vault/vault:8080 (ID:11806) policy-verdict:L3-L4 INGRESS DENIED (TCP Flags: SYN)
Dec 11 18:18:25.399: vault/teller:44228 (ID:41107) <> vault/vault:8080 (ID:11806) Authentication required DROPPED (TCP Flags: SYN)
Dec 11 18:18:25.399: vault/teller:44228 (ID:41107) -> vault/vault:8080 (ID:11806) to-overlay FORWARDED (TCP Flags: SYN)
Dec 11 18:18:26.421: vault/teller:44228 (ID:41107) -> vault/vault:8080 (ID:11806) policy-verdict:L3-L4 INGRESS ALLOWED (TCP Flags: SYN)
Dec 11 18:18:26.421: vault/teller:44228 (ID:41107) -> vault/vault:8080 (ID:11806) to-endpoint FORWARDED (TCP Flags: SYN)
```

The SYN left kbook-worker (`to-overlay`), and on kbook-worker2 the policy
matched but the pair had not authenticated yet: `Authentication required
DROPPED`. The agents authenticated the two identities in the meantime, and
the client's retransmission one second later was allowed. The result is in
the auth table of the agent on vault's node:

```bash
agent=$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=kbook-worker2 -o name)
kubectl -n kube-system exec $agent -c cilium-agent -- cilium-dbg bpf auth list
```

```text
SRC IDENTITY   DST IDENTITY   REMOTE NODE ID   AUTH TYPE   EXPIRATION
11806          41107          31483            spire       2026-12-11 19:12:49 +0000 UTC
```

vault's identity (11806) and teller's (41107), from the node with ID 31483
(kbook-worker), authenticated with SPIRE until the identities' certificates
expire (SPIRE issues them for an hour). Identities are authenticated, not
connections: any Pod with teller's labels on kbook-worker now passes at
once, and the packets themselves are not encrypted. Remove the requirement,
and the next request goes straight through:

```bash
kubectl -n vault patch ciliumnetworkpolicy vault --type=json -p '[{"op": "remove", "path": "/spec/ingress/0/authentication"}]'
kubectl -n vault exec teller -- curl -s -m 5 -w ' (HTTP %{http_code}, %{time_total} s)\n' http://$V:8080/hostname
```

```text
ciliumnetworkpolicy.cilium.io/vault patched
vault (HTTP 200, 0.002119 s)
```

### Clean up

```bash
kubectl delete namespace shop dev legacy vault
istioctl uninstall --purge -y
kubectl delete namespace istio-system
kubectl delete gatewayclass istio istio-remote --ignore-not-found
helm upgrade cilium cilium --repo https://helm.cilium.io --version 1.20.5 --namespace kube-system --reuse-values \
  --set authentication.enabled=false --set authentication.mutual.spire.enabled=false \
  --set authentication.mutual.spire.install.enabled=false >/dev/null
kubectl -n kube-system rollout restart deployment/cilium-operator daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium >/dev/null
kubectl delete namespace cilium-spire --ignore-not-found
```

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=68
```

The lab runs on the `cilium-kpr` profile. It installs Istio (minimal profile)
if it is missing, and turns on Cilium's mutual authentication with SPIRE (a
Helm upgrade that restarts the Cilium agents; the first setup takes a few
minutes). `make teardown CH=68` undoes both if the lab did them.

- `ch68-shop` (sidecars): `api`, `orders`, `reports`, and `catalog` (agnhost; each a Service with port 80 to container port 8080), and the callers `web` and `checkout`. Each workload runs as its own ServiceAccount, named like it. The AuthorizationPolicy `orders` is there already.
- `ch68-dev` (sidecars): the caller `tester`. `ch68-legacy` (no sidecar): the caller `outsider`.
- `ch68-vault` (no sidecars, Cilium only): the Pods `vault` (agnhost on port 8080, on kbook-worker2), `teller`, and `intruder` (on kbook-worker), and the CiliumNetworkPolicy `vault`.
- `/tmp/kbook/ch68`: `jwks.json`, the public keys of the token issuer `https://auth.ch68.test`, and four tokens it issued, or seems to have: `finance.jwt` (groups: finance), `staff.jwt` (groups: staff), `expired.jwt`, and `forged.jwt` (signed with another key).

Call a workload from a caller, for example:

```bash
kubectl -n ch68-shop exec deploy/web -- curl -s -w ' (HTTP %{http_code})\n' http://api.ch68-shop/hostname
kubectl -n ch68-legacy exec deploy/outsider -- curl -s -w ' (HTTP %{http_code})\n' \
  -H "Authorization: Bearer $(cat /tmp/kbook/ch68/finance.jwt)" http://reports.ch68-shop/hostname
```

Solutions: `chapters/68-workload-auth/lab/solutions.md`.

### Task 1: Deny by default

- Every workload in `ch68-shop` refuses requests that no AuthorizationPolicy allows.
- `catalog`, which no other task opens, answers `web` and `tester` with 403.

### Task 2: api for web

- `api` answers `web`'s GET requests to `/hostname` and `/echo` (with any query string).
- `api` answers 403 to `web`'s POST to `/echo` and GET to `/clientip`, and to every request from `checkout` and `tester`.

### Task 3: Fix orders

- `checkout`'s POST to `http://orders.ch68-shop/echo?msg=hi` gets 200.
- The same request from `web` and from `tester` gets 403.

### Task 4: Tokens for reports

- `reports` trusts tokens from `https://auth.ch68.test`, with the keys in `jwks.json`.
- Requests from `outsider` to `http://reports.ch68-shop/hostname`: with `finance.jwt`, 200; with `staff.jwt` or without a token, 403; with `forged.jwt` or `expired.jwt`, 401.

### Task 5: Authenticated identities for vault

- `teller` reaches `vault` on port 8080 (HTTP 200), and `intruder` does not.
- Every CiliumNetworkPolicy rule in `ch68-vault` that lets `teller` into `vault` requires mutual authentication.
- The Cilium agent on kbook-worker2 lists `vault`'s and `teller`'s identities as an authenticated pair (`cilium-dbg bpf auth list`).

## Exam tips

> **Exam tip:** Read the status code first. `403 RBAC: access denied` comes
> from an AuthorizationPolicy, `401` from RequestAuthentication (a token was
> sent and is bad), and a reset connection from mutual TLS (`STRICT`) or a
> NetworkPolicy.

> **Exam tip:** `istioctl proxy-config log deploy/<name> --level rbac:debug`
> makes the sidecar log every decision with the policy and rule that matched
> (`enforced denied, matched policy ...`). Turn it back to `warning` after.

> **Exam tip:** Principals are the ServiceAccount's, written
> `cluster.local/ns/<namespace>/sa/<service account>`. Check which
> ServiceAccount a Pod really runs as (`kubectl get pod -o
> jsonpath='{.spec.serviceAccountName}'`) before you suspect the policy.

## Common mistakes

- **Expecting RequestAuthentication to require a token.** It rejects bad tokens; requests without one pass until an AuthorizationPolicy requires `requestPrincipals`.
- **Naming the Service's port in `ports`.** The sidecar sees the container port.
- **Allowing by principal for a caller without a sidecar.** It has no principal; the rule never matches.
- **A DENY policy to "lock down" a namespace.** DENY wins over every ALLOW; use an empty ALLOW policy (`spec: {}`) as the default deny.
- **Forgetting that the first ALLOW policy denies everything else.** Adding one rule for one caller cuts off all other callers of that workload.
- **Reading the policy's `status` for proof.** AuthorizationPolicies report almost nothing; test with requests from each caller, and test twice.
- **Expecting Cilium's mutual authentication to encrypt.** It proves identities to each other; the packets cross as before unless WireGuard or IPsec is on (Chapter 66).

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` A request reaches a mesh workload's sidecar. Which evidence tells the sidecar which user the request is for, as opposed to which workload sent it?

- **A.** The client's mutual TLS certificate, checked by PeerAuthentication
- **B.** A JWT in the request's Authorization header, checked by RequestAuthentication against the issuer's keys
- **C.** The `app` label of the client Pod
- **D.** The source address, matched by an AuthorizationPolicy `ipBlocks` rule

**2.** `CKNE` A Pod of the Deployment `web` in namespace `shop` runs as the ServiceAccount `frontend`, in a mesh with the trust domain `cluster.local`. How does an AuthorizationPolicy name it in `principals`?

- **A.** `shop/web`
- **B.** `spiffe://cluster.local/ns/shop/deployment/web`
- **C.** `cluster.local/ns/shop/sa/frontend`
- **D.** `frontend.shop.svc.cluster.local`

**3.** `CKNE` You apply an AuthorizationPolicy named `allow-nothing` with `spec: {}` in namespace `shop`, and no other policy exists there. What happens to requests to the workloads in `shop`?

- **A.** All of them get 403: the policy is an ALLOW policy that selects every workload in `shop` and matches no request
- **B.** Nothing changes: a policy without rules is ignored
- **C.** Only requests from outside the mesh are refused
- **D.** All of them are allowed, and logged for audit

**4.** `CKNE` For the workload `api`, an ALLOW policy lets `web` GET `/echo`, and a DENY policy refuses every request to `/echo`. What does `web` get for `GET /echo?msg=hi`?

- **A.** 200: the more specific rule (with a principal) wins
- **B.** 200: ALLOW policies are evaluated first
- **C.** It depends on which policy was created first
- **D.** 403: a matching DENY policy denies before any ALLOW policy is looked at

**5.** `CKNE` The Service `orders` maps port 80 to container port 8080. An AuthorizationPolicy for `orders` allows `checkout` with `to: [{operation: {ports: ["80"]}}]`. `checkout` calls `http://orders/`. What happens, and why?

- **A.** 200: the sidecar matches the port the client dialled
- **B.** 403: the server's sidecar sees the connection on port 8080, after the Service translated it, so the rule never matches
- **C.** 503: the sidecar cannot reach port 80
- **D.** 200, but only over mutual TLS

**6.** `CKNE` A Pod in namespace `legacy`, which has no sidecar injection, calls a mesh workload whose policy allows `namespaces: ["legacy"]`. PeerAuthentication is PERMISSIVE. What does it get?

- **A.** 200: the namespace is read from the Pod's address
- **B.** A reset connection: PERMISSIVE refuses plain text
- **C.** 403: the request arrived in plain text, so it has no peer identity and no source namespace to match
- **D.** 200, because PERMISSIVE turns off authorization

**7.** `CKNE` A RequestAuthentication for `api` trusts the issuer `https://auth.example.test`. No AuthorizationPolicy selects `api`. What does a request without an Authorization header get?

- **A.** 200: RequestAuthentication only rejects tokens that are present and invalid
- **B.** 401: a token is required once RequestAuthentication exists
- **C.** 403 RBAC: access denied
- **D.** 302, a redirect to the issuer's login page

**8.** `CKNE` Same RequestAuthentication. A request carries a token from that issuer, correctly signed, whose `exp` has passed. What does the sidecar answer?

- **A.** 200 with no request principal, as if there were no token
- **B.** 403 RBAC: access denied
- **C.** 401 Jwt is expired
- **D.** It forwards the request and lets the application decide

**9.** `CKNE` A client gets `RBAC: access denied` with status 403. Which tool shows which policy made that decision?

- **A.** `kubectl describe authorizationpolicy`: its status lists denied requests
- **B.** `hubble observe --verdict DROPPED` in a Cilium agent
- **C.** `kubectl logs` of istiod
- **D.** `istioctl proxy-config log <pod> --level rbac:debug`, then the server's sidecar log (`enforced denied, matched policy ...`)

**10.** `CKNE` Cilium's mutual authentication is on, with SPIRE. A CiliumNetworkPolicy lets `teller` into `vault` with `authentication: {mode: required}`. What happens to `teller`'s first connection?

- **A.** It is encrypted with mutual TLS by an Envoy proxy that Cilium injects
- **B.** Its first SYN is dropped (`Authentication required`); the two agents authenticate the identities with their SPIFFE certificates and record the result, and the retransmitted SYN gets through
- **C.** It is refused until someone approves the pair with `cilium-dbg`
- **D.** It passes, and the authentication happens later in the background

**11.** `CKNE` With Cilium's mutual authentication required between `teller` and `vault`, is the traffic between them encrypted?

- **A.** No: only the identities are authenticated; the traffic itself crosses as before, unless WireGuard or IPsec encrypts it
- **B.** Yes: every connection is wrapped in mutual TLS
- **C.** Yes, but only on the same node
- **D.** Only HTTP traffic is encrypted

**12. (Task)** `CKNE` In namespace `pay` (Istio sidecars injected), every workload should refuse requests unless a policy allows them. Then the Deployment `ledger` (label `app: ledger`) should accept only GET requests from workloads that run as the ServiceAccount `frontend` in `pay`.

**13. (Task)** `CKNE` The workload `reports` (label `app: reports`) in namespace `hr` should accept only requests that carry a valid token from the issuer `https://id.example.test`, whose keys are published at `https://id.example.test/keys`, and whose `role` claim is `auditor`. Tokens that are invalid must be rejected.

**14. (Task)** `CKNE` Cilium's mutual authentication is on. In namespace `bank`, Pods labelled `app: vault` should accept connections on TCP 8443 only from Pods labelled `app: teller`, and only once the two have authenticated each other. Show how you check that it works.

<details>
<summary>Answers</summary>

**1. B.** The mutual TLS certificate identifies the calling workload (peer authentication: `source.principal`). The user behind a request is in a token the request carries: RequestAuthentication checks its signature with the issuer's JWKS, and its issuer and expiry, and exposes `request.auth.principal` and the claims to policies. Labels and addresses prove nothing.

**2. C.** istiod issues the sidecar a certificate whose SPIFFE ID is `spiffe://cluster.local/ns/shop/sa/frontend`, built from the ServiceAccount, not the Deployment (Step 2). Policies write it without the `spiffe://` scheme. Every workload that runs as `frontend` in `shop` has this same identity.

**3. A.** Without `selector` a policy applies to the whole namespace, without `action` it is ALLOW, and without `rules` it matches nothing. Once any ALLOW policy selects a workload, requests that no ALLOW rule matches are denied, so every request gets `403 RBAC: access denied` (Step 3). That is the mesh's default deny; other ALLOW policies then open single paths.

**4. D.** The sidecar evaluates CUSTOM, then DENY, then ALLOW policies. A matching DENY ends the evaluation with 403, whatever the ALLOW policies say (Step 6). The query string plays no part: paths are matched without it.

**5. B.** Authorization happens in the receiving workload's sidecar, which sees the destination port of the Pod: 8080. A `ports` value of 80 matches nothing, so the only rule fails and the request is denied (Step 5). Write the container port, or leave `ports` out.

**6. C.** `source.namespace` and `source.principal` come from the client's mutual TLS certificate. A caller without a sidecar sends plain text, which PERMISSIVE accepts, but the request has no identity, so the rule does not match and the sidecar answers 403 (Step 5). To refuse such callers before authorization, set PeerAuthentication to STRICT.

**7. A.** RequestAuthentication validates the tokens it finds; a request without one passes with no request principal (Step 7). To require a token, add an AuthorizationPolicy whose rule has `requestPrincipals` (for example `["*"]` or `["https://auth.example.test/*"]`).

**8. C.** A token that is present but invalid (bad signature, wrong issuer, expired) is rejected by the JWT filter with 401 before authorization runs (Step 7). A forged signature gives `401 Jwt verification fails`. Only a missing token passes through.

**9. D.** The decision is made in the receiving workload's sidecar, and its RBAC logger records each one with the matched policy and rule (Step 5). `istioctl x authz check` lists the policies the sidecar has loaded. AuthorizationPolicies report almost nothing in their status, and Hubble sees an allowed TCP connection.

**10. B.** The datapath drops packets for a pair of identities that has no entry in the auth table and signals the agent. The agents complete a mutual TLS handshake on port 4250 with the identities' SVIDs from SPIRE and write the result into the BPF auth table (`cilium-dbg bpf auth list`). The client's retransmission about a second later passes (Step 8).

**11. A.** The handshake runs between the two Cilium agents, out of band, and its result only lets the datapath allow the pair. The application's packets are unchanged. For encryption, turn on Cilium's transparent encryption (Chapter 66) as well.

**12.**

```bash
kubectl apply -f - <<'EOF'
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: allow-nothing
  namespace: pay
spec: {}
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: ledger
  namespace: pay
spec:
  selector:
    matchLabels:
      app: ledger
  action: ALLOW
  rules:
    - from:
        - source:
            principals: ["cluster.local/ns/pay/sa/frontend"]
      to:
        - operation:
            methods: ["GET"]
EOF
```

Test from a frontend Pod (GET gets 200, POST gets 403) and from any other workload (403). The empty policy is the default deny for the whole namespace; the second policy opens one path for one identity.

**13.**

```bash
kubectl apply -f - <<'EOF'
apiVersion: security.istio.io/v1
kind: RequestAuthentication
metadata:
  name: reports
  namespace: hr
spec:
  selector:
    matchLabels:
      app: reports
  jwtRules:
    - issuer: https://id.example.test
      jwksUri: https://id.example.test/keys
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: reports
  namespace: hr
spec:
  selector:
    matchLabels:
      app: reports
  action: ALLOW
  rules:
    - from:
        - source:
            requestPrincipals: ["https://id.example.test/*"]
      when:
        - key: request.auth.claims[role]
          values: ["auditor"]
EOF
```

RequestAuthentication rejects invalid tokens (401); the AuthorizationPolicy requires a valid one with the claim, so requests without a token, or with another role, get 403.

**14.**

```bash
kubectl apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: vault
  namespace: bank
spec:
  endpointSelector:
    matchLabels:
      app: vault
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: teller
      toPorts:
        - ports:
            - port: "8443"
              protocol: TCP
      authentication:
        mode: required
EOF
# In the agent on vault's node: the authenticated pair of identities
kubectl -n kube-system exec <cilium agent on vault's node> -c cilium-agent -- cilium-dbg bpf auth list
```

A connection from teller then succeeds after about a second (its first SYN is dropped with `Authentication required` in Hubble), the agent's auth table lists vault's and teller's identities with type `spire`, and other Pods are dropped by the policy.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Istio: [Authorization policy reference](https://istio.io/latest/docs/reference/config/security/authorization-policy/), [RequestAuthentication](https://istio.io/latest/docs/reference/config/security/request_authentication/), [Security concepts](https://istio.io/latest/docs/concepts/security/)
- Cilium: [Mutual Authentication](https://docs.cilium.io/en/stable/network/servicemesh/mutual-authentication/mutual-authentication/)
- SPIFFE: [SPIFFE concepts](https://spiffe.io/docs/latest/spiffe-about/spiffe-concepts/); SPIRE: [Overview](https://spiffe.io/docs/latest/spire-about/spire-concepts/)
- RFC 7519: [JSON Web Token](https://www.rfc-editor.org/rfc/rfc7519)
