# Chapter 67: TLS certificates for Gateway API

> **Exams:** CKNE · D4 Network Security and Policy (Managing TLS Certificates for Gateway API)
> **Difficulty:** Advanced
> **Time:** ~45 min reading, ~40 min lab
> **Lab tier:** 1 (kind, profile `cilium-kpr`; the lab installs cert-manager itself)
> **Prerequisites:** Chapter 44 (TLS and certificates), Chapter 57 (Gateway API)

## Learning objectives

After this chapter you can:

- Choose where TLS ends for traffic through a Gateway: at the Gateway, at the backend, or at both
- Give a listener its certificate, from the Gateway's namespace or from another one
- Run a private CA with cert-manager, and let a Gateway ask cert-manager for its certificates
- Pass TLS through a Gateway to a backend that holds its own certificate
- Make a Gateway check a backend's certificate with BackendTLSPolicy
- Read a certificate's names and dates, follow its renewal, and find out why one expired

## Concepts

### Where TLS ends

Chapter 57's Gateways spoke plain HTTP. Put TLS in front of them and the
first question is which component holds the certificate and decrypts. There
are three answers:

| Pattern | Gateway listener | Route | Who decrypts | The Gateway sees |
| --- | --- | --- | --- | --- |
| **TLS termination** | `HTTPS`, `tls.mode: Terminate`, a certificate | HTTPRoute | the Gateway | the whole request |
| **TLS passthrough** | `TLS`, `tls.mode: Passthrough`, no certificate | **TLSRoute** | the backend | only the name the client asks for (SNI) |
| Termination, then TLS to the backend | `HTTPS`, `Terminate` | HTTPRoute, plus a BackendTLSPolicy | the Gateway, and again the backend | the whole request |

Termination is the usual choice: the Gateway can route by path and header,
retry, and log, because it reads the request. Passthrough keeps the request
encrypted all the way to the backend, at the price of routing by host name
only. The third pattern does both: the Gateway reads the request, and then
opens a new TLS connection to the backend and checks the backend's
certificate.

### A listener's certificate

An `HTTPS` listener (or a `TLS` listener with `mode: Terminate`) names its
certificate in `tls.certificateRefs`: a Secret of type `kubernetes.io/tls`,
with the certificate chain in `tls.crt` and the private key in `tls.key`.
The Secret is in the Gateway's namespace, unless the reference names another
namespace; then that namespace must allow it with a ReferenceGrant (Chapter
57) from Gateways to that Secret. Certificates are often kept in a namespace
of their own, so that the people who manage Gateways cannot read every
private key.

Several listeners can share port 443. The Gateway picks the listener by the
host name in the client's TLS handshake (SNI, Chapter 44), so each listener's
`hostname` must match a name in its certificate (its SAN). A client that asks
for a name no listener has gets no certificate at all: Cilium's Envoy resets
the connection.

The listener's status says whether its certificate is usable. The condition
`ResolvedRefs` is `False` with the reason `InvalidCertificateRef` when the
Secret does not exist or holds no valid key pair, and `RefNotPermitted` when
it is in another namespace without a grant. Such a listener is not
`Programmed`, and its routes get nothing. Cilium copies each Secret its
Gateways use into the namespace `cilium-secrets`, where its Envoy reads it,
and copies it again when the Secret changes.

### cert-manager

**cert-manager** is the usual controller for certificates in Kubernetes
(Chapter 24 installed it as an example of an operator). It adds a few kinds:

- An **Issuer** signs certificates for one namespace; a **ClusterIssuer** for
  all of them. Types include `selfSigned`, `ca` (a CA whose key pair is in a
  Secret), `acme` (Let's Encrypt and other public CAs, which check that you
  control the name), and Vault.
- A **Certificate** (cert-manager's resource) describes the certificate you
  want: `secretName`, `dnsNames`, `issuerRef`, `duration` (90 days, 2160h,
  by default), and `renewBefore` (a third of the duration by default).
  cert-manager keeps the Secret matching it: `tls.crt`, `tls.key`, and
  `ca.crt`, the CA that signed it.
- Each issuance is a **CertificateRequest**, numbered by the Certificate's
  `revision` (`shop-tls-1`, `shop-tls-2`, ...). Its conditions say whether
  the issuer has signed it, or why it waits. cert-manager keeps only the
  newest one.

A private CA takes three objects: a `selfSigned` ClusterIssuer, a Certificate
with `isCA: true` that it signs once, and a `ca` ClusterIssuer that signs
everything else with that CA's key pair. A ClusterIssuer of type `ca` reads
its Secret from cert-manager's own namespace. Clients trust the CA's
certificate (`ca.crt`), not each certificate it signs.

cert-manager can also read Gateways (with the chart value
`config.gatewayAPI.enabled=true`). Annotate a Gateway with
`cert-manager.io/cluster-issuer: <name>` (or `cert-manager.io/issuer` for an
Issuer in its namespace), and cert-manager creates a Certificate for each
listener that terminates TLS, has a `hostname`, and refers to a Secret in the
Gateway's namespace. The Certificate is named after the Secret, carries the
listener's host name, and belongs to the Gateway. Other annotations on the
Gateway, such as `cert-manager.io/duration` and
`cert-manager.io/renew-before`, become fields of those Certificates.

### Passthrough

A passthrough listener has `protocol: TLS`, `tls.mode: Passthrough`, and no
certificate. A TLSRoute attaches to it and sends connections whose SNI
matches its `hostnames` to a backend Service. The Gateway reads only the
first message of the handshake (the ClientHello, with the SNI) and then
copies bytes both ways; the backend answers the handshake with its own
certificate, which must name the public host name. The Gateway cannot route
by path, add headers, or retry: it never sees a request.

### TLS to the backend: BackendTLSPolicy

After termination, a Gateway connects to the backend in plain text, whatever
the backend's port is. A backend that speaks only HTTPS rejects that (Go
servers, agnhost among them, answer `400 Client sent an HTTP request to an
HTTPS server`). A **BackendTLSPolicy** tells the Gateway to use TLS for one
Service:

- `targetRefs`: the Service, and with `sectionName` one named port of it.
- `validation.caCertificateRefs`: a ConfigMap whose `ca.crt` holds the CA
  that signed the backend's certificate (or `wellKnownCACertificates:
  System` for public CAs).
- `validation.hostname`: the name the Gateway sends as SNI and expects in the
  backend's certificate, usually the Service's DNS name.

Its status has one entry per Gateway that uses the Service (`ancestors`),
with `Accepted` and `ResolvedRefs`. A missing ConfigMap shows there; a wrong
`hostname` does not, because it only fails when a request is made.

### Renewal, rotation, and expiry

A Certificate's status has `notBefore`, `notAfter`, `renewalTime`
(`notAfter` minus `renewBefore`), and `revision`. At `renewalTime`,
cert-manager issues a new certificate into the same Secret: this is
**certificate renewal**, and with a new key each time (the default), key
rotation as well. Cilium serves the new certificate without a restart.
Whether a backend that mounts its certificate notices the change depends on
the application.

Two details decide when cert-manager reissues. Changing `dnsNames` makes the
Secret wrong for the Certificate, so cert-manager reissues at once. Adding
a `duration` to a Certificate that was issued without one, or changing
`renewBefore`, only moves the next `renewalTime`; the certificate already in
the Secret stays until then. (Changing a `duration` that was already set does
reissue: cert-manager sees that its last CertificateRequest asked for
another one.) To reissue now, delete the Secret (cert-manager writes a new
one within seconds). cert-manager also
refuses a `duration` under one hour and a
`renewBefore` of five minutes or less.

A certificate expires when nothing renews it: it was made by hand, or its
issuer broke. To find out which, follow the chain from what the client sees
back to the issuer:

1. The client's error: `certificate has expired`, `no alternative
   certificate subject name matches` (wrong name), or `unable to get local
   issuer certificate` (a CA the client does not trust).
2. What the Gateway sends for that name: `openssl s_client -servername
   <name>`, piped to `openssl x509 -noout -dates -ext subjectAltName`.
3. The listener's status, and the Secret it names.
4. The Certificate for that Secret (`READY`, events), if there is one.
5. Its newest CertificateRequest and the issuer's `READY` condition, which
   carry the actual error.

### Packet walk: HTTPS through the Gateway to an HTTPS backend

```mermaid
sequenceDiagram
    participant V as visitor (outside the cluster)
    participant G as Gateway shop (Envoy)
    participant L as ledger Pod
    V->>G: ClientHello, SNI api.example.test
    G->>G: listener api matches; certificate from Secret api-tls
    G->>V: ServerHello, certificate for api.example.test
    V->>V: checks it against the CA (ca.crt) and the name
    V->>G: GET /hostname (encrypted)
    G->>G: HTTPRoute api: backend Service ledger, port https
    G->>L: ClientHello, SNI ledger.shop.svc.cluster.local (BackendTLSPolicy)
    L->>G: certificate for ledger.shop.svc.cluster.local
    G->>G: checks it against ca.crt from the ConfigMap, and the name
    G->>L: GET /hostname (encrypted again)
    L->>G: 200
    G->>V: 200
```

*Text description:* The visitor starts a TLS handshake with the Gateway's
address and asks for api.example.test. The Gateway picks the listener with
that host name and answers with the certificate from its Secret, api-tls. The
visitor checks the certificate against the CA it trusts and the name it
asked for, then sends the request, encrypted. The Gateway decrypts it, finds
the HTTPRoute, and because a BackendTLSPolicy covers the ledger Service, it
opens a second TLS connection to a ledger Pod, asking for
ledger.shop.svc.cluster.local. It checks ledger's certificate against the CA
from the policy's ConfigMap and the policy's host name, sends the request
again, and returns ledger's answer to the visitor.

> **Why this matters for Kubernetes:** Certificates are the one part of a
> Gateway's configuration that goes bad on its own, by date. cert-manager
> turns them into objects that renew themselves, and the Gateway API's
> status conditions show where a broken one sits; knowing how to follow that
> chain is the difference between a planned renewal and an outage.

## Guided walkthrough

The walkthrough runs on the `cilium-kpr` profile (`make cluster
PROFILE=cilium-kpr`), installs cert-manager with Helm (version
`CERT_MANAGER_VERSION` in `versions.env`), and removes it at the end. The
Gateways get addresses from 172.18.67.0/28 on the kind network, and a
netshoot container on that network, `ch67-visitor`, plays the browser. Run
the steps in order.

### Step 1: cert-manager and a private CA

```bash
helm install cert-manager cert-manager --repo https://charts.jetstack.io --version v1.21.2 \
  --namespace cert-manager --create-namespace --set crds.enabled=true \
  --set config.gatewayAPI.enabled=true --set global.leaderElection.namespace=cert-manager --wait | head -6
kubectl -n cert-manager get pods
kubectl -n cert-manager logs deploy/cert-manager | grep -i 'gateway api'
```

```text
NAME: cert-manager
LAST DEPLOYED: Fri Dec 11 16:40:47 2026
NAMESPACE: cert-manager
STATUS: deployed
REVISION: 1
TEST SUITE: None
NAME                                       READY   STATUS    RESTARTS   AGE
cert-manager-848475dc86-fsk72              1/1     Running   0          20s
cert-manager-cainjector-7d7b699f64-cw7wg   1/1     Running   0          20s
cert-manager-webhook-55b94f85b4-9j4fq      1/1     Running   0          20s
I1211 16:40:55.084052       1 options.go:296] "enabling the sig-network Gateway API certificate-shim and HTTP-01 solver" logger="cert-manager"
```

`crds.enabled` installs cert-manager's CRDs with the chart;
`config.gatewayAPI.enabled` turns on the part that reads Gateways (the log
line calls it the certificate-shim). [`manifests/ca.yaml`](manifests/ca.yaml)
builds the CA: a `selfSigned` ClusterIssuer `bootstrap`, a Certificate
`example-ca` with `isCA: true` that it signs, and a `ca` ClusterIssuer
`example-ca` that uses the result.

```bash
kubectl apply -f chapters/67-gateway-tls/manifests/ca.yaml
kubectl wait --for=condition=Ready clusterissuer/example-ca --timeout=90s
kubectl get clusterissuers
kubectl -n cert-manager get certificates,certificaterequests
kubectl -n cert-manager get secret example-ca -o jsonpath='{.data.tls\.crt}' | base64 -d |
  openssl x509 -noout -subject -issuer -dates -ext basicConstraints
```

```text
clusterissuer.cert-manager.io/bootstrap created
certificate.cert-manager.io/example-ca created
clusterissuer.cert-manager.io/example-ca created
clusterissuer.cert-manager.io/example-ca condition met
NAME         READY   AGE
bootstrap    True    1s
example-ca   True    1s
NAME                                     READY   SECRET       AGE
certificate.cert-manager.io/example-ca   True    example-ca   1s

NAME                                              APPROVED   DENIED   READY   ISSUER      REQUESTER                                         AGE
certificaterequest.cert-manager.io/example-ca-1   True                True    bootstrap   system:serviceaccount:cert-manager:cert-manager   0s
subject=CN = Example Test CA
issuer=CN = Example Test CA
notBefore=Dec 11 16:41:11 2026 GMT
notAfter=Dec  8 16:41:11 2036 GMT
X509v3 Basic Constraints: critical
    CA:TRUE
```

A self-signed CA certificate, valid for ten years, signed by the request
`example-ca-1`.

### Step 2: A Gateway that asks for its certificate

[`manifests/lb.yaml`](manifests/lb.yaml) is the address pool;
[`manifests/shop.yaml`](manifests/shop.yaml) creates the namespace `shop`
with `web` and a Gateway `shop` whose only listener, `https`, terminates TLS
for shop.example.test with the Secret `shop-tls`, which does not exist. The
Gateway carries the annotation `cert-manager.io/cluster-issuer: example-ca`.
The visitor gets the CA certificate, so it can check what it is sent:

```bash
kubectl apply -f chapters/67-gateway-tls/manifests/lb.yaml
docker run -d --name ch67-visitor --network kind nicolaka/netshoot:v0.14 sleep infinity >/dev/null
kubectl -n cert-manager get secret example-ca -o jsonpath='{.data.ca\.crt}' | base64 -d |
  docker exec -i ch67-visitor sh -c 'cat > /tmp/ca.crt'
listeners() {  # listeners <namespace> <gateway>: each listener's routes and conditions
  kubectl -n "$1" get gateway "$2" -o jsonpath='{range .status.listeners[*]}{.name}{": routes="}{.attachedRoutes}{range .conditions[*]}{" "}{.type}{"="}{.status}{"/"}{.reason}{end}{"\n"}{end}'
}
kubectl apply -f chapters/67-gateway-tls/manifests/shop.yaml
listeners shop shop
```

```text
ciliumloadbalancerippool.cilium.io/ch67-demo created
ciliuml2announcementpolicy.cilium.io/ch67-demo created
namespace/shop created
deployment.apps/web created
service/web created
gateway.gateway.networking.k8s.io/shop created
httproute.gateway.networking.k8s.io/web created
https: routes=1 ResolvedRefs=False/InvalidCertificateRef Accepted=False/Invalid Programmed=False/Pending
```

Right after creation the listener has no certificate (`InvalidCertificateRef`).
A moment later:

```bash
kubectl -n shop wait --for=condition=Programmed gateway/shop --timeout=180s
kubectl -n shop get gateway shop
listeners shop shop
kubectl -n shop get certificates,certificaterequests,secrets
kubectl -n shop get certificate shop-tls -o yaml | sed -n '/^  ownerReferences:/,/^status:/p' | grep -v -E 'uid:|blockOwnerDeletion'
```

```text
gateway.gateway.networking.k8s.io/shop condition met
NAME   CLASS    ADDRESS       PROGRAMMED   AGE
shop   cilium   172.18.67.0   True         2s
https: routes=1 ResolvedRefs=True/ResolvedRefs Accepted=True/Accepted Programmed=True/Programmed
NAME                                   READY   SECRET     AGE
certificate.cert-manager.io/shop-tls   True    shop-tls   2s

NAME                                            APPROVED   DENIED   READY   ISSUER       REQUESTER                                         AGE
certificaterequest.cert-manager.io/shop-tls-1   True                True    example-ca   system:serviceaccount:cert-manager:cert-manager   1s

NAME              TYPE                DATA   AGE
secret/shop-tls   kubernetes.io/tls   3      1s
  ownerReferences:
  - apiVersion: gateway.networking.k8s.io/v1
    controller: true
    kind: Gateway
    name: shop
  resourceVersion: "14256"
spec:
  dnsNames:
  - shop.example.test
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: example-ca
  secretName: shop-tls
  usages:
  - digital signature
  - key encipherment
status:
```

cert-manager made the Certificate `shop-tls` from the listener: the Secret's
name, the listener's host name, the annotation's issuer, and the Gateway as
owner. Two functions for the rest of the chapter: `visit` makes a request as
a browser would (with SNI, checking the certificate against the CA), and
`servedcert` prints the certificate the Gateway sends for a name:

```bash
kubectl -n shop wait --for=condition=Available deployment/web --timeout=120s >/dev/null
GW=$(kubectl -n shop get gateway shop -o jsonpath='{.status.addresses[0].value}')
visit() {  # visit <gateway address> <host name>: GET /hostname over HTTPS from outside the cluster
  docker exec ch67-visitor curl -sS --max-time 5 --cacert /tmp/ca.crt \
    --resolve "$2:443:$1" "https://$2/hostname" -w ' (HTTP %{http_code})\n'
}
servedcert() {  # servedcert <gateway address> <host name>: the certificate the Gateway sends for that name
  docker exec ch67-visitor sh -c "openssl s_client -connect $1:443 -servername $2 </dev/null 2>/dev/null |
    openssl x509 -noout -subject -issuer -serial -dates -ext subjectAltName"
}
visit $GW shop.example.test
docker exec ch67-visitor curl -sS --max-time 5 --resolve shop.example.test:443:$GW https://shop.example.test/hostname 2>&1 | head -1
servedcert $GW shop.example.test
```

```text
web-5b466c4c44-xcn5r (HTTP 200)
curl: (60) SSL certificate problem: unable to get local issuer certificate
subject=
issuer=CN=Example Test CA
serial=62BA893E4F0FC28D3A37B164DECF7D8D64D81D5E
notBefore=Dec 11 16:41:14 2026 GMT
notAfter=Mar 11 16:41:14 2027 GMT
X509v3 Subject Alternative Name: critical
    DNS:shop.example.test
```

With the CA, the request goes through; without it, curl cannot check the
certificate and stops. The certificate has no subject, only the name in its
SAN, and is valid for cert-manager's default 90 days. A name no listener has:

```bash
docker exec ch67-visitor openssl s_client -connect $GW:443 -servername other.example.test </dev/null 2>&1 | head -4
kubectl -n cilium-secrets get secrets
```

```text
Connecting to 172.18.67.0
CONNECTED(00000003)
write:errno=104
---
NAME                                                                                  TYPE                DATA   AGE
cilium-sync-secret-58e8dbdc753a104cb04806bffc8807c31fe49609357de4972d73be72e19edab1   kubernetes.io/tls   3      3s
```

Error 104 is "connection reset": no listener, no certificate. The Secret in
`cilium-secrets` is Cilium's copy of `shop-tls`, the one its Envoy reads.

### Step 3: A certificate from another namespace

[`manifests/admin.yaml`](manifests/admin.yaml) creates the namespace `certs`
with a Certificate `admin-tls` for admin.example.test, and an HTTPRoute for
that name in `shop`. [`manifests/admin-listener.yaml`](manifests/admin-listener.yaml)
is a JSON patch that adds a listener `admin`, whose certificate reference
names the namespace `certs`:

```bash
kubectl apply -f chapters/67-gateway-tls/manifests/admin.yaml
kubectl -n certs wait --for=condition=Ready certificate/admin-tls --timeout=90s
kubectl -n shop patch gateway shop --type=json --patch-file chapters/67-gateway-tls/manifests/admin-listener.yaml
listeners shop shop
visit $GW admin.example.test
```

```text
namespace/certs created
certificate.cert-manager.io/admin-tls created
httproute.gateway.networking.k8s.io/admin created
certificate.cert-manager.io/admin-tls condition met
gateway.gateway.networking.k8s.io/shop patched
https: routes=1 ResolvedRefs=True/ResolvedRefs Accepted=True/Accepted Programmed=True/Programmed
admin: routes=1 ResolvedRefs=False/RefNotPermitted Accepted=False/Invalid Programmed=False/Pending
 (HTTP 000)
curl: (35) Recv failure: Connection reset by peer
```

`RefNotPermitted`: `certs` has not allowed it. [`manifests/admin-grant.yaml`](manifests/admin-grant.yaml)
is a ReferenceGrant in `certs` that lets Gateways from `shop` use one Secret,
`admin-tls`:

```bash
kubectl apply -f chapters/67-gateway-tls/manifests/admin-grant.yaml
listeners shop shop
visit $GW admin.example.test
kubectl get certificates -A
```

```text
referencegrant.gateway.networking.k8s.io/shop-gateways created
https: routes=1 ResolvedRefs=True/ResolvedRefs Accepted=True/Accepted Programmed=True/Programmed
admin: routes=1 ResolvedRefs=True/ResolvedRefs Accepted=True/Accepted Programmed=True/Programmed
web-5b466c4c44-xcn5r (HTTP 200)
NAMESPACE      NAME         READY   SECRET       AGE
cert-manager   example-ca   True    example-ca   10s
certs          admin-tls    True    admin-tls    3s
shop           shop-tls     True    shop-tls     7s
```

The annotation on the Gateway made no Certificate for `admin`: its Secret is
in another namespace, so `certs` manages it.

### Step 4: Passing TLS through

[`manifests/vault.yaml`](manifests/vault.yaml) creates `vault`, which serves
HTTPS itself (agnhost with `--tls-cert-file`) with a certificate for
vault.example.test, and a TLSRoute for that name.
[`manifests/vault-listener.yaml`](manifests/vault-listener.yaml) adds a
listener `vault` with `protocol: TLS` and `mode: Passthrough`, on the same
port 443:

```bash
kubectl apply -f chapters/67-gateway-tls/manifests/vault.yaml
kubectl -n shop wait --for=condition=Available deployment/vault --timeout=120s
kubectl -n shop patch gateway shop --type=json --patch-file chapters/67-gateway-tls/manifests/vault-listener.yaml
listeners shop shop
kubectl -n shop get tlsroute vault
visit $GW vault.example.test
```

```text
certificate.cert-manager.io/vault-tls created
deployment.apps/vault created
service/vault created
tlsroute.gateway.networking.k8s.io/vault created
deployment.apps/vault condition met
gateway.gateway.networking.k8s.io/shop patched
https: routes=1 ResolvedRefs=True/ResolvedRefs Accepted=True/Accepted Programmed=True/Programmed
admin: routes=1 ResolvedRefs=True/ResolvedRefs Accepted=True/Accepted Programmed=True/Programmed
vault: routes=1 ResolvedRefs=True/ResolvedRefs Accepted=True/Accepted Programmed=True/Programmed
NAME    AGE
vault   5s
vault-7fff85b6fc-bcwlj (HTTP 200)
```

Who answered the handshake? Compare the certificate the visitor got with the
one in vault's Secret:

```bash
servedcert $GW vault.example.test | grep serial
kubectl -n shop get secret vault-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -serial
```

```text
serial=7D577A8A5A2F957E782D0A5E58CD43D20662F89F
serial=7D577A8A5A2F957E782D0A5E58CD43D20662F89F
```

The same certificate: vault itself, through the Gateway.

### Step 5: TLS from the Gateway to the backend

[`manifests/ledger.yaml`](manifests/ledger.yaml) creates `ledger`, which
speaks only HTTPS (port `https`, 443), with a certificate for
`ledger.shop.svc.cluster.local`, and an HTTPRoute that sends
api.example.test to it. [`manifests/api-listener.yaml`](manifests/api-listener.yaml)
adds the listener `api`; the annotation gets it a certificate, `api-tls`:

```bash
kubectl apply -f chapters/67-gateway-tls/manifests/ledger.yaml
kubectl -n shop wait --for=condition=Available deployment/ledger --timeout=120s
kubectl -n shop patch gateway shop --type=json --patch-file chapters/67-gateway-tls/manifests/api-listener.yaml
visit $GW api.example.test
```

```text
certificate.cert-manager.io/ledger-tls created
deployment.apps/ledger created
service/ledger created
httproute.gateway.networking.k8s.io/api created
deployment.apps/ledger condition met
gateway.gateway.networking.k8s.io/shop patched
Client sent an HTTP request to an HTTPS server.
 (HTTP 400)
```

ledger's answer: the Gateway spoke plain HTTP to its port 443. The CA goes
into a ConfigMap, and [`manifests/ledger-policy.yaml`](manifests/ledger-policy.yaml)
is the BackendTLSPolicy for the Service's port `https`, with that CA and
ledger's name:

```bash
kubectl -n shop create configmap example-ca \
  --from-literal=ca.crt="$(kubectl -n shop get secret ledger-tls -o jsonpath='{.data.ca\.crt}' | base64 -d)"
kubectl apply -f chapters/67-gateway-tls/manifests/ledger-policy.yaml
visit $GW api.example.test
kubectl -n shop get backendtlspolicy ledger \
  -o jsonpath='{range .status.ancestors[*].conditions[*]}{.type}={.status}/{.reason}: {.message}{"\n"}{end}'
```

```text
configmap/example-ca created
backendtlspolicy.gateway.networking.k8s.io/ledger created
ledger-744c55cf84-wnkfv (HTTP 200)
Accepted=True/Accepted: Accepted BackendTLSPolicy
ResolvedRefs=True/ResolvedRefs: All references are valid
```

Two ways to break it. First a host name ledger's certificate does not carry:

```bash
kubectl -n shop patch backendtlspolicy ledger --type=merge -p '{"spec":{"validation":{"hostname":"ledger.example.test"}}}'
visit $GW api.example.test
kubectl -n shop get backendtlspolicy ledger \
  -o jsonpath='{range .status.ancestors[*].conditions[*]}{.type}={.status}/{.reason}: {.message}{"\n"}{end}'
```

```text
backendtlspolicy.gateway.networking.k8s.io/ledger patched
upstream connect error or disconnect/reset before headers. reset reason: remote connection failure (HTTP 503)
Accepted=True/Accepted: Accepted BackendTLSPolicy
ResolvedRefs=True/ResolvedRefs: All references are valid
```

A 503 from Envoy, and a status that says all is well. Then the right name,
but no CA:

```bash
kubectl -n shop patch backendtlspolicy ledger --type=merge -p '{"spec":{"validation":{"hostname":"ledger.shop.svc.cluster.local"}}}'
kubectl -n shop delete configmap example-ca
visit $GW api.example.test
kubectl -n shop get backendtlspolicy ledger \
  -o jsonpath='{range .status.ancestors[*].conditions[*]}{.type}={.status}/{.reason}: {.message}{"\n"}{end}'
```

```text
backendtlspolicy.gateway.networking.k8s.io/ledger patched
configmap "example-ca" deleted from shop namespace
 (HTTP 500)
Accepted=False/NoValidCACertificate: CA Certificate does not exist: shop/example-ca
ResolvedRefs=False/InvalidCACertificateRef: CA Certificate does not exist: shop/example-ca
```

This one the status shows. Put the ConfigMap back:

```bash
kubectl -n shop create configmap example-ca \
  --from-literal=ca.crt="$(kubectl -n shop get secret ledger-tls -o jsonpath='{.data.ca\.crt}' | base64 -d)"
visit $GW api.example.test
```

```text
configmap/example-ca created
ledger-744c55cf84-wnkfv (HTTP 200)
```

### Step 6: Renewal and rotation

```bash
CERT='{.spec.duration} {.spec.renewBefore} revision={.status.revision} notAfter={.status.notAfter} renewal={.status.renewalTime}{"\n"}'
kubectl -n shop get certificate shop-tls -o jsonpath="$CERT"
```

```text
  revision=1 notAfter=2027-03-11T16:41:14Z renewal=2027-02-09T16:41:14Z
```

No `duration` or `renewBefore` in the spec, so the defaults apply: 90 days,
renewed 30 days before the end. A one-hour certificate renewed two minutes
after it is issued shows renewal at work; the Gateway's annotations pass the
values to the Certificate:

```bash
kubectl -n shop annotate gateway shop cert-manager.io/duration=1h cert-manager.io/renew-before=58m
kubectl -n shop get certificate shop-tls -o jsonpath="$CERT"
servedcert $GW shop.example.test | grep -E 'serial|notAfter'
```

```text
gateway.gateway.networking.k8s.io/shop annotated
1h0m0s 58m0s revision=1 notAfter=2027-03-11T16:41:14Z renewal=2027-03-11T15:43:14Z
serial=62BA893E4F0FC28D3A37B164DECF7D8D64D81D5E
notAfter=Mar 11 16:41:14 2027 GMT
```

The spec changed and `renewalTime` moved, but the certificate did not: it
stays until March. Delete the Secret to have it reissued now:

```bash
kubectl -n shop delete secret shop-tls
kubectl -n shop get certificate shop-tls -o jsonpath="$CERT"
servedcert $GW shop.example.test | grep -E 'serial|notAfter'
```

```text
secret "shop-tls" deleted from shop namespace
1h0m0s 58m0s revision=2 notAfter=2026-12-11T17:41:51Z renewal=2026-12-11T16:43:51Z
serial=17BE8F2FDFC10FE863FA7D1ABA04ADBC07E45943
notAfter=Dec 11 17:41:51 2026 GMT
```

Revision 2, valid for one hour, renewal due at 16:43:51. Wait for it (two
and a half minutes), then look again:

```bash
kubectl -n shop get certificate shop-tls -o jsonpath="$CERT"
servedcert $GW shop.example.test | grep -E 'serial|notAfter'
visit $GW shop.example.test
kubectl -n shop get certificaterequests
kubectl -n shop describe certificate shop-tls | sed -n '/^Events:/,$p'
```

```text
1h0m0s 58m0s revision=3 notAfter=2026-12-11T17:43:51Z renewal=2026-12-11T16:45:51Z
serial=35A04282F4D6EB1D5560ADA25E06B0F3BE2AFE43
notAfter=Dec 11 17:43:51 2026 GMT
web-5b466c4c44-xcn5r (HTTP 200)
NAME           APPROVED   DENIED   READY   ISSUER       REQUESTER                                         AGE
api-tls-1      True                True    example-ca   system:serviceaccount:cert-manager:cert-manager   2m56s
ledger-tls-1   True                True    example-ca   system:serviceaccount:cert-manager:cert-manager   2m59s
shop-tls-3     True                True    example-ca   system:serviceaccount:cert-manager:cert-manager   35s
vault-tls-1    True                True    example-ca   system:serviceaccount:cert-manager:cert-manager   3m5s
Events:
  Type    Reason     Age                    From                                       Message
  ----    ------     ----                   ----                                       -------
  Normal  Generated  3m12s                  cert-manager-certificates-key-manager      Stored new private key in temporary Secret resource "shop-tls-fc5lt"
  Normal  Requested  3m12s                  cert-manager-certificates-request-manager  Created new CertificateRequest resource "shop-tls-1"
  Normal  Issuing    2m36s (x2 over 3m13s)  cert-manager-certificates-trigger          Issuing certificate as Secret does not exist
  Normal  Generated  2m35s                  cert-manager-certificates-key-manager      Stored new private key in temporary Secret resource "shop-tls-dvhvv"
  Normal  Requested  2m35s                  cert-manager-certificates-request-manager  Created new CertificateRequest resource "shop-tls-2"
  Normal  Issuing    35s (x3 over 3m12s)    cert-manager-certificates-issuing          The certificate has been successfully issued
  Normal  Issuing    35s                    cert-manager-certificates-trigger          Renewing certificate as renewal was scheduled at 2026-12-11 16:43:51 +0000 UTC
  Normal  Generated  35s                    cert-manager-certificates-key-manager      Stored new private key in temporary Secret resource "shop-tls-mq4h6"
  Normal  Requested  35s                    cert-manager-certificates-request-manager  Created new CertificateRequest resource "shop-tls-3"
```

Renewed on schedule, with a new private key, and the Gateway serves revision
3 without being touched. cert-manager keeps only the newest
CertificateRequest of each Certificate.

### Step 7: Debugging certificates

First an issuer that cannot sign. [`manifests/partner.yaml`](manifests/partner.yaml)
is a `ca` ClusterIssuer `partner-ca` whose Secret does not exist, and a
Certificate that uses it:

```bash
kubectl apply -f chapters/67-gateway-tls/manifests/partner.yaml
kubectl get clusterissuer partner-ca
kubectl -n shop get certificate partner-tls
kubectl -n shop describe certificate partner-tls | sed -n '/^Events:/,$p'
kubectl -n shop get certificaterequest partner-tls-1 \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status}/{.reason}: {.message}{"\n"}{end}'
kubectl get clusterissuer partner-ca -o jsonpath='{.status.conditions[0].message}{"\n"}'
```

```text
clusterissuer.cert-manager.io/partner-ca created
certificate.cert-manager.io/partner-tls created
NAME         READY   AGE
partner-ca   False   8s
NAME          READY   SECRET        AGE
partner-tls   False   partner-tls   8s
Events:
  Type    Reason     Age   From                                       Message
  ----    ------     ----  ----                                       -------
  Normal  Issuing    8s    cert-manager-certificates-trigger          Issuing certificate as Secret does not exist
  Normal  Generated  8s    cert-manager-certificates-key-manager      Stored new private key in temporary Secret resource "partner-tls-47gcl"
  Normal  Requested  8s    cert-manager-certificates-request-manager  Created new CertificateRequest resource "partner-tls-1"
Approved=True/cert-manager.io: Certificate request has been approved by cert-manager.io
Ready=False/Pending: Referenced issuer does not have a Ready status condition
Error getting keypair for CA issuer: secrets "partner-ca" not found
```

The chain from the Certificate to the request to the issuer ends at the
actual error: the CA's Secret is missing. The request waits (`Pending`); it
has not failed. Give the issuer a key pair (here a copy of the example CA's)
and the waiting request is signed:

```bash
kubectl -n cert-manager create secret tls partner-ca \
  --cert=<(kubectl -n cert-manager get secret example-ca -o jsonpath='{.data.tls\.crt}' | base64 -d) \
  --key=<(kubectl -n cert-manager get secret example-ca -o jsonpath='{.data.tls\.key}' | base64 -d)
kubectl -n shop wait --for=condition=Ready certificate/partner-tls --timeout=60s
```

```text
secret/partner-ca created
certificate.cert-manager.io/partner-tls condition met
```

Then a Gateway set up by hand. [`manifests/legacy.yaml`](manifests/legacy.yaml)
creates the namespace `legacy` with its own `web` and a Gateway `legacy`
without the annotation. Its listener `blog` uses a Certificate whose
`dnsNames` say `www.example.test`; its listener `old` uses a Secret `old-tls`,
which you make by hand, signed by the example CA but expired a year ago.
netshoot's OpenSSL can set the dates:

```bash
kubectl apply -f chapters/67-gateway-tls/manifests/legacy.yaml
kubectl -n cert-manager get secret example-ca -o jsonpath='{.data.tls\.crt}' | base64 -d |
  docker exec -i ch67-visitor sh -c 'cat > /tmp/signer.crt'
kubectl -n cert-manager get secret example-ca -o jsonpath='{.data.tls\.key}' | base64 -d |
  docker exec -i ch67-visitor sh -c 'cat > /tmp/signer.key'
docker exec ch67-visitor openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -CA /tmp/signer.crt -CAkey /tmp/signer.key -keyout /tmp/old.key -out /tmp/old.crt \
  -subj /CN=old.example.test -addext subjectAltName=DNS:old.example.test -addext basicConstraints=CA:FALSE \
  -not_before 20251101000000Z -not_after 20251201000000Z
kubectl -n legacy create secret tls old-tls \
  --cert=<(docker exec ch67-visitor cat /tmp/old.crt) --key=<(docker exec ch67-visitor cat /tmp/old.key)
docker exec ch67-visitor rm /tmp/signer.crt /tmp/signer.key /tmp/old.key /tmp/old.crt
kubectl -n legacy wait --for=condition=Programmed gateway/legacy --timeout=180s
kubectl -n legacy wait --for=condition=Available deployment/web --timeout=120s >/dev/null
```

```text
namespace/legacy created
deployment.apps/web created
service/web created
certificate.cert-manager.io/blog-tls created
gateway.gateway.networking.k8s.io/legacy created
httproute.gateway.networking.k8s.io/web created
-----
secret/old-tls created
gateway.gateway.networking.k8s.io/legacy condition met
```

Everything looks healthy from the cluster:

```bash
LG=$(kubectl -n legacy get gateway legacy -o jsonpath='{.status.addresses[0].value}')
listeners legacy legacy
kubectl -n legacy get certificates
```

```text
old: routes=1 ResolvedRefs=True/ResolvedRefs Accepted=True/Accepted Programmed=True/Programmed
blog: routes=1 ResolvedRefs=True/ResolvedRefs Accepted=True/Accepted Programmed=True/Programmed
NAME       READY   SECRET     AGE
blog-tls   True    blog-tls   6s
```

A Gateway checks that a Secret holds a key pair, not whether its dates or
names are right, and `blog-tls` is `READY` because it matches its own spec.
The visitor sees both problems:

```bash
visit $LG old.example.test
servedcert $LG old.example.test
visit $LG blog.example.test
servedcert $LG blog.example.test | grep -A1 Alternative
```

```text
curl: (60) SSL certificate problem: certificate has expired
More details here: https://curl.se/docs/sslcerts.html

curl failed to verify the legitimacy of the server and therefore could not
establish a secure connection to it. To learn more about this situation and
how to fix it, please visit the webpage mentioned above.
 (HTTP 000)
subject=CN=old.example.test
issuer=CN=Example Test CA
serial=2355577FCF848EB878BE32CA7F13683C3802FFFF
notBefore=Nov  1 00:00:00 2025 GMT
notAfter=Dec  1 00:00:00 2025 GMT
X509v3 Subject Alternative Name: 
    DNS:old.example.test
curl: (60) SSL: no alternative certificate subject name matches target hostname 'blog.example.test'
More details here: https://curl.se/docs/sslcerts.html

curl failed to verify the legitimacy of the server and therefore could not
establish a secure connection to it. To learn more about this situation and
how to fix it, please visit the webpage mentioned above.
 (HTTP 000)
X509v3 Subject Alternative Name: critical
    DNS:www.example.test
```

The Secret itself confirms the first; `-checkend 0` asks "has it expired by
now?":

```bash
kubectl -n legacy get secret old-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -enddate -checkend 0
```

```text
notAfter=Dec  1 00:00:00 2025 GMT
Certificate will expire
```

`old-tls` has no Certificate, so nothing renews it. The annotation fixes
that:

```bash
kubectl -n legacy annotate gateway legacy cert-manager.io/cluster-issuer=example-ca
kubectl -n legacy get certificates
visit $LG old.example.test
visit $LG blog.example.test
kubectl -n legacy describe certificate old-tls | sed -n '/^Events:/,$p'
```

```text
gateway.gateway.networking.k8s.io/legacy annotated
NAME       READY   SECRET     AGE
blog-tls   True    blog-tls   13s
old-tls    True    old-tls    7s
web-5b466c4c44-4nhh8 (HTTP 200)
curl: (60) SSL: no alternative certificate subject name matches target hostname 'blog.example.test'
More details here: https://curl.se/docs/sslcerts.html

curl failed to verify the legitimacy of the server and therefore could not
establish a secure connection to it. To learn more about this situation and
how to fix it, please visit the webpage mentioned above.
 (HTTP 000)
Events:
  Type    Reason     Age   From                                       Message
  ----    ------     ----  ----                                       -------
  Normal  Issuing    8s    cert-manager-certificates-trigger          Issuing certificate as Secret was previously issued by "Issuer.cert-manager.io/"
  Normal  Generated  8s    cert-manager-certificates-key-manager      Stored new private key in temporary Secret resource "old-tls-jc7m9"
  Normal  Requested  7s    cert-manager-certificates-request-manager  Created new CertificateRequest resource "old-tls-1"
  Normal  Issuing    7s    cert-manager-certificates-issuing          The certificate has been successfully issued
```

cert-manager took over `old-tls` (the hand-made Secret carried no record of
an issuer, so it reissued at once). It left `blog-tls` alone: that
Certificate existed already, and its wrong name is in its own spec. Fix the
spec:

```bash
kubectl -n legacy patch certificate blog-tls --type=merge -p '{"spec":{"dnsNames":["blog.example.test"]}}'
visit $LG blog.example.test
kubectl -n legacy describe certificate blog-tls | sed -n '/^Events:/,$p' | tail -4
```

```text
certificate.cert-manager.io/blog-tls patched
web-5b466c4c44-4nhh8 (HTTP 200)
  Normal  Issuing    3s (x2 over 15s)  cert-manager-certificates-issuing          The certificate has been successfully issued
  Normal  Issuing    3s                cert-manager-certificates-trigger          Fields on existing CertificateRequest resource not up to date: [spec.dnsNames]
  Normal  Generated  3s                cert-manager-certificates-key-manager      Stored new private key in temporary Secret resource "blog-tls-k8j94"
  Normal  Requested  3s                cert-manager-certificates-request-manager  Created new CertificateRequest resource "blog-tls-2"
```

A change of names is reissued at once, unlike the change of duration in
Step 6. Clean up, including cert-manager and its CRDs:

```bash
kubectl delete namespace shop certs legacy
kubectl delete -f chapters/67-gateway-tls/manifests/ca.yaml -f chapters/67-gateway-tls/manifests/partner.yaml
kubectl delete -f chapters/67-gateway-tls/manifests/lb.yaml
docker rm -f ch67-visitor
helm uninstall cert-manager --namespace cert-manager
kubectl delete crd $(kubectl get crd -o name | grep -E 'cert-manager\.io$' | cut -d/ -f2)
kubectl delete namespace cert-manager
```

### Useful commands from this chapter

| Command | What it shows |
| --- | --- |
| `kubectl get gateway <name> -o jsonpath='{.status.listeners}'` | each listener's attached routes and conditions (`ResolvedRefs`, `Programmed`) |
| `openssl s_client -connect <address>:443 -servername <name> </dev/null \| openssl x509 -noout -dates -ext subjectAltName` | the certificate the Gateway serves for a name |
| `curl --cacert <ca> --resolve <name>:443:<address> https://<name>/` | a request with SNI, checked against a CA |
| `openssl x509 -noout -enddate -checkend 0` | whether a certificate has expired |
| `kubectl get certificates,certificaterequests -A` | cert-manager's certificates, ready or not, and their newest requests |
| `kubectl get certificate <name> -o jsonpath='{.status}'` | `notAfter`, `renewalTime`, and `revision` |
| `kubectl describe certificate <name>` | why and when it was issued, in its events |
| `kubectl get clusterissuers` / `kubectl get issuers -A` | whether each issuer can sign |
| `kubectl get backendtlspolicy <name> -o jsonpath='{.status.ancestors}'` | whether each Gateway accepted the policy and found its CA |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=67
```

The lab runs on the `cilium-kpr` profile. It installs cert-manager (Helm,
with Gateway API support) if it is missing, and the lab CA: the ClusterIssuer
`ch67-ca`. Gateways get addresses from 172.18.67.16/28, and `ch67-outside`, a
netshoot container on the kind network, has the lab CA in `/tmp/ca.crt`.
Test a name from there:

```bash
docker exec ch67-outside curl --cacert /tmp/ca.crt --resolve <name>:443:<gateway address> https://<name>/hostname
```

- `ch67-shop`: `web` (Service port 80); `vault`, which serves HTTPS with its own certificate (Secret `vault-tls`, Service port 443); and the Gateway `shop` with two listeners: `https` for shop.example.test with the Secret `shop-tls`, which does not exist, and `admin` for admin.example.test with the Secret `admin-tls` from `ch67-certs`. HTTPRoutes send both names to `web`. Neither listener works yet, so the Gateway is not `Accepted` (`ListenersNotValid`) and has no address: Cilium programs a Gateway only once one of its listeners is valid.
- `ch67-certs`: the Certificate `admin-tls`.
- `ch67-api`: `ledger`, which speaks only HTTPS (Service port `https`, 443) with a certificate for `ledger.ch67-api.svc.cluster.local`, behind the Gateway `api` (api.example.test).
- `ch67-legacy`: `web` behind the Gateway `legacy` (old.example.test, Secret `old-tls`).

Solutions: `chapters/67-gateway-tls/lab/solutions.md`.

### Task 1: A certificate for shop.example.test

- shop.example.test answers through the Gateway `shop` with a `web` Pod's name, and a certificate the visitor trusts.
- A cert-manager Certificate keeps the Secret `shop-tls`, issued by the ClusterIssuer `ch67-ca`.
- The certificate the Gateway serves is valid for 30 days (720h), and is renewed 10 days (240h) before it expires.

### Task 2: A certificate from another namespace

- admin.example.test answers through the Gateway `shop` with a `web` Pod's name, using the Secret `admin-tls` from `ch67-certs`.
- `ch67-certs` lets Gateways from `ch67-shop` use that one Secret, and no other Secret.

### Task 3: Pass vault's TLS through

- vault.example.test answers through the Gateway `shop` with a `vault` Pod's name.
- The certificate the visitor gets is vault's own, from the Secret `vault-tls`: the Gateway does not decrypt.

### Task 4: TLS to ledger

api.example.test answers `400 Client sent an HTTP request to an HTTPS server`.

- api.example.test answers through the Gateway `api` with a `ledger` Pod's name.
- The Gateway connects to ledger with TLS, and checks ledger's certificate against the lab CA for the name `ledger.ch67-api.svc.cluster.local`.

### Task 5: The expired certificate

old.example.test serves a certificate that expired on 1 December 2025,
although a Certificate is meant to keep it renewed. Find out why.

- old.example.test answers through the Gateway `legacy` with a `web` Pod's name, and a valid certificate from the lab CA.
- The Certificate that keeps the Secret `old-tls` is Ready.

## Exam tips

> **Exam tip:** When a listener carries no traffic, read its conditions
> first: `kubectl get gateway <name> -o jsonpath='{.status.listeners}'`.
> `ResolvedRefs=False` names the reason (`InvalidCertificateRef`,
> `RefNotPermitted`) before you look at any certificate.

> **Exam tip:** `openssl s_client -connect <address>:443 -servername <name>
> </dev/null | openssl x509 -noout -dates -ext subjectAltName` shows what the
> Gateway actually serves for a name. Without `-servername`, you test a
> different listener, or none.

> **Exam tip:** A Certificate's `READY` column says whether the Secret
> matches it now. For why it does not, read its newest CertificateRequest and
> the issuer's `READY` condition: they carry the error.

## Common mistakes

- **Testing without SNI.** `curl https://<address>/` sends no host name the listeners know; use `--resolve <name>:443:<address>` or `-servername`.
- **A Secret in another namespace without a ReferenceGrant.** The listener stays `RefNotPermitted`; the grant goes in the Secret's namespace and names Gateways as `from`.
- **Adding `duration` afterwards and expecting a new certificate.** A certificate issued without one keeps its 90 days until the next `renewalTime`; delete the Secret to reissue now.
- **Expecting a Gateway on port 443 to speak TLS to the backend.** Without a BackendTLSPolicy, it sends plain HTTP.
- **Trusting BackendTLSPolicy's status for the host name.** A wrong `validation.hostname` still shows `Accepted`; only a request (503) shows it.
- **A passthrough backend with a certificate for its Service name.** The client checks the public host name it asked for.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` A Gateway has one listener with `protocol: HTTPS` and `tls.mode: Terminate` for `shop.example.test`. Where is the TLS of a client's request decrypted, and what does the backend receive?

- **A.** In the backend Pod; the Gateway forwards the encrypted stream
- **B.** In the node's kernel; the backend receives the request over WireGuard
- **C.** In the Gateway's proxy; the backend receives plain HTTP unless a BackendTLSPolicy adds TLS again
- **D.** In the client's sidecar; the backend receives mutual TLS

**2.** `CKNE` A listener refers to the Secret `shop-tls`, which does not exist yet. What does the Gateway's status show for that listener?

- **A.** `ResolvedRefs=False` with reason `InvalidCertificateRef`, and the listener is not Programmed
- **B.** `Accepted=True` and `Programmed=True`; the Gateway serves a self-signed certificate until the Secret appears
- **C.** Nothing: certificate references are only checked when a client connects
- **D.** `ResolvedRefs=False` with reason `RefNotPermitted`

**3.** `CKNE` cert-manager runs with its Gateway API support on. A Gateway carries the annotation `cert-manager.io/cluster-issuer: example-ca`. For which of its listeners does cert-manager create a Certificate?

- **A.** For every listener, including TLS passthrough listeners
- **B.** For listeners with `tls.mode: Terminate`, a `hostname`, and a Secret in the Gateway's own namespace
- **C.** Only for the first listener on port 443
- **D.** None: the annotation only works on Ingress objects

**4.** `CKNE` A Gateway in namespace `shop` refers to the Secret `admin-tls` in namespace `certs`. The listener's status says `RefNotPermitted`. Where does the ReferenceGrant go, and what should it name?

- **A.** In `shop`: from Secrets in `certs` to Gateways
- **B.** In `kube-system`: from all namespaces to all Secrets
- **C.** In `certs`: from Gateways in `shop`, to the Secret `admin-tls` by name
- **D.** No grant is needed; add `namespace: certs` to the listener's `allowedRoutes`

**5.** `CKNE` A team wants the Gateway to route `vault.example.test` by name but never see the decrypted traffic: the vault Pods hold their own certificate. What do they configure?

- **A.** A listener with `protocol: TLS` and `tls.mode: Passthrough`, and a TLSRoute to the vault Service
- **B.** An HTTPS listener with the vault Pods' Secret, and an HTTPRoute
- **C.** An HTTPS listener and a BackendTLSPolicy for the vault Service
- **D.** A TCP listener on port 443 and an HTTPRoute

**6.** `CKNE` A client asks a Gateway for `other.example.test` over TLS. The Gateway has HTTPS listeners only for `shop.example.test` and `admin.example.test` on port 443. What happens on Cilium's Gateway?

- **A.** The Gateway serves the first listener's certificate, and the client reports a name mismatch
- **B.** The Gateway answers `404 Not Found` over TLS
- **C.** The Gateway redirects the client to `shop.example.test`
- **D.** The connection is reset during the handshake: no listener and no certificate matches the SNI

**7.** `CKNE` Requests through a Gateway to the Service `ledger` (port 443) answer `400 Client sent an HTTP request to an HTTPS server.` What is missing?

- **A.** A ReferenceGrant for the Service
- **B.** A BackendTLSPolicy for that Service port, with a CA and the host name to check ledger's certificate against
- **C.** A certificate on the Gateway's listener
- **D.** A TLSRoute instead of the HTTPRoute

**8.** `CKNE` A BackendTLSPolicy's `validation.hostname` names a host that ledger's certificate does not carry. What do clients and the policy's status show?

- **A.** Clients get 200; the hostname is only a hint for SNI
- **B.** Clients get 500, and the status says `ResolvedRefs=False`
- **C.** Clients get 503 from the Gateway, but the status still says `Accepted=True` and `ResolvedRefs=True`
- **D.** Clients get a TLS error from the Gateway's listener

**9.** `CKNE` A Certificate has no `duration` or `renewBefore`. You annotate its Gateway with `cert-manager.io/duration=1h` and `cert-manager.io/renew-before=58m`. What happens to the certificate the Gateway serves?

- **A.** Nothing yet: the Certificate's spec and `renewalTime` change, but the current certificate stays until it is renewed or its Secret is reissued
- **B.** cert-manager reissues it at once with a one-hour validity
- **C.** The Gateway rejects the annotation: durations must be set on the Certificate
- **D.** It is revoked, and the listener has no certificate until the next renewal

**10.** `CKNE` A Certificate is `READY False`. Its newest CertificateRequest says `Ready=False/Pending: Referenced issuer does not have a Ready status condition`. Where do you look next?

- **A.** At the Gateway's listener status
- **B.** At the cert-manager Pod's restart count
- **C.** At the CertificateRequest's `spec.request`, which holds the error
- **D.** At the issuer the Certificate names (`kubectl get clusterissuer <name>` and its condition message)

**11.** `CKNE` A listener uses a Secret made by hand whose certificate expired last month. What does the Gateway's listener status show, and what does a client see?

- **A.** `ResolvedRefs=False/InvalidCertificateRef`; clients are reset
- **B.** `ResolvedRefs=True` and `Programmed=True`; clients get `certificate has expired`
- **C.** `Programmed=False/Expired`; clients get a 503
- **D.** The Gateway renews the certificate itself; clients see no error

**12. (Task)** `CKNE` cert-manager runs with its Gateway API support, and the ClusterIssuer `corp-ca` is Ready. The Gateway `web` in namespace `store` has an HTTPS listener for `store.example.test` that refers to the Secret `store-tls`, which does not exist. Have cert-manager issue it, valid for 30 days and renewed 10 days before it expires.

**13. (Task)** `CKNE` The Gateway `edge` in namespace `front` should serve `pay.example.test` with the Secret `pay-tls` from namespace `secrets`, and route it to the Service `pay` (port 80) in `front`. Add the listener, the route, and only the access the listener needs.

**14. (Task)** `CKNE` Requests through the Gateway `api` in namespace `bank` to the Service `core` (port named `https`, 443) fail with `400 Client sent an HTTP request to an HTTPS server.` `core`'s certificate is for `core.bank.svc.cluster.local` and was signed by the CA in the Secret `bank-ca` (key `ca.crt`). Make the Gateway connect with TLS and verify `core`.

<details>
<summary>Answers</summary>

**1. C.** Terminate means the Gateway's proxy (Cilium's Envoy here) holds the certificate and key from the listener's Secret, completes the handshake, and reads the request so the HTTPRoute can match it. It then opens a new connection to the backend, which is plain HTTP unless a BackendTLSPolicy tells it to use TLS for that Service port.

**2. A.** The Gateway controller checks each listener's `certificateRefs` when it reconciles. A missing Secret gives `ResolvedRefs=False/InvalidCertificateRef`, `Accepted=False`, and `Programmed=False`, as Step 2 showed right after the Gateway was created. `RefNotPermitted` is the reason for a Secret in another namespace without a ReferenceGrant.

**3. B.** The certificate-shim reads each listener: it needs a hostname (the certificate's DNS name), Terminate mode (a passthrough listener has no certificate), and a `certificateRefs` Secret in the Gateway's namespace. In Step 3 it made nothing for the listener whose Secret was in `certs`: that namespace manages its own certificate. The feature has to be switched on (`config.gatewayAPI.enabled` in the Helm chart).

**4. C.** A ReferenceGrant always lives in the namespace being referred to, so its owner decides who may use its objects. `from` names the referring kind and namespace (Gateways in `shop`), `to` the kind referred to (Secret). With `name: admin-tls` only that Secret is shared; without it, every Secret in `certs` would be.

**5. A.** In passthrough mode the Gateway only reads the SNI from the TLS ClientHello and forwards the encrypted stream to the backend selected by the TLSRoute; the handshake is between the client and the vault Pod. Step 4 proved it by comparing serial numbers. An HTTPS listener (with or without a BackendTLSPolicy) decrypts at the Gateway.

**6. D.** The Gateway picks the listener by the SNI in the ClientHello. With no match there is no certificate to send, and Envoy resets the connection (`write:errno=104` from `openssl s_client`, curl error 35). A 404 needs a completed handshake on a listener whose routes do not match the request.

**7. B.** The client-side TLS ended at the Gateway, which then speaks plain HTTP to ledger's port. A BackendTLSPolicy with `targetRefs` (the Service and its port's `sectionName`), `validation.caCertificateRefs` (a ConfigMap with `ca.crt`), and `validation.hostname` makes the Gateway open TLS to ledger and verify it.

**8. C.** The status only checks that the policy is valid and its references exist; it does not try a handshake. The verification fails per connection, so Envoy answers 503 (`upstream connect error ... remote connection failure`) while the status says all is well. A missing CA ConfigMap, by contrast, shows in the status (`NoValidCACertificate`) and gives 500.

**9. A.** Step 6: the spec became `1h0m0s 58m0s` and `renewalTime` moved, but the serial and `notAfter` stayed the same. A duration added to a certificate issued without one applies to the next certificate. Deleting the Secret reissues at once; a change of `dnsNames`, by contrast, reissues on its own (Step 7).

**10. D.** The chain runs Certificate → CertificateRequest → Issuer/ClusterIssuer, and each points at the next. The issuer's own condition holds the cause, for example `Error getting keypair for CA issuer: secrets "partner-ca" not found`. The request is Pending, not Failed, so it is signed as soon as the issuer becomes Ready.

**11. B.** A Gateway checks that the Secret is a valid key pair, not its dates or names. Step 7 showed every condition True while curl failed with `(60) SSL certificate problem: certificate has expired`. Check the served certificate (`openssl s_client ... | openssl x509 -noout -dates`) or the Secret (`openssl x509 -checkend 0`), and put a Certificate in charge of the Secret so it is renewed.

**12.**

```bash
kubectl -n store annotate gateway web cert-manager.io/cluster-issuer=corp-ca \
  cert-manager.io/duration=720h cert-manager.io/renew-before=240h
kubectl -n store wait --for=condition=Ready certificate/store-tls --timeout=60s
kubectl -n store get certificate store-tls \
  -o jsonpath='{.spec.duration} {.spec.renewBefore} {.status.notAfter} {.status.renewalTime}{"\n"}'
kubectl -n store get gateway web -o jsonpath='{.status.listeners[*].conditions}'
```

The annotations go on together, before the Secret exists, so the first certificate already has the right dates. If a certificate was issued before you set the duration, delete the Secret to have it reissued. A Certificate written by hand (`secretName: store-tls`, `dnsNames`, `duration`, `renewBefore`, `issuerRef`) works too.

**13.**

```bash
kubectl -n front patch gateway edge --type=json -p '[{"op": "add", "path": "/spec/listeners/-", "value":
  {"name": "pay", "protocol": "HTTPS", "port": 443, "hostname": "pay.example.test",
   "tls": {"mode": "Terminate", "certificateRefs": [{"namespace": "secrets", "name": "pay-tls"}]}}}]'
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: front-gateways
  namespace: secrets
spec:
  from:
    - group: gateway.networking.k8s.io
      kind: Gateway
      namespace: front
  to:
    - group: ""
      kind: Secret
      name: pay-tls
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: pay
  namespace: front
spec:
  parentRefs:
    - name: edge
      sectionName: pay
  hostnames: ["pay.example.test"]
  rules:
    - backendRefs:
        - name: pay
          port: 80
EOF
kubectl -n front get gateway edge -o jsonpath='{.status.listeners[?(@.name=="pay")].conditions}'
```

The grant lives in `secrets` and names the one Secret. The listener's `ResolvedRefs` condition turns True once it exists.

**14.**

```bash
kubectl -n bank create configmap bank-ca \
  --from-literal=ca.crt="$(kubectl -n bank get secret bank-ca -o jsonpath='{.data.ca\.crt}' | base64 -d)"
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata:
  name: core
  namespace: bank
spec:
  targetRefs:
    - group: ""
      kind: Service
      name: core
      sectionName: https
  validation:
    caCertificateRefs:
      - group: ""
        kind: ConfigMap
        name: bank-ca
    hostname: core.bank.svc.cluster.local
EOF
kubectl -n bank get backendtlspolicy core -o jsonpath='{.status.ancestors[*].conditions}'
```

The CA has to be in a ConfigMap with the key `ca.crt`. The status catches a missing ConfigMap but not a wrong `hostname`: test with a request, not only the status.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Gateway API: [TLS configuration](https://gateway-api.sigs.k8s.io/guides/tls/), [TLSRoute](https://gateway-api.sigs.k8s.io/api-types/tlsroute/), and [BackendTLSPolicy](https://gateway-api.sigs.k8s.io/api-types/backendtlspolicy/)
- cert-manager: [Annotated Gateway resources](https://cert-manager.io/docs/usage/gateway/), [Certificate resource](https://cert-manager.io/docs/usage/certificate/), and [CA issuer](https://cert-manager.io/docs/configuration/ca/)
- Cilium: [Gateway API support](https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/)
