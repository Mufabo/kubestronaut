# Chapter 67 lab: solutions

The lab runs on the `cilium-kpr` profile, with cert-manager and the lab CA
(the ClusterIssuer `ch67-ca`). Two helpers for testing from outside the
cluster:

```bash
addr() { kubectl -n "$1" get gateway "$2" -o jsonpath='{.status.addresses[0].value}'; }
visit() {  # visit <namespace> <gateway> <host name>
  docker exec ch67-outside curl -sS --max-time 5 --cacert /tmp/ca.crt \
    --resolve "$3:443:$(addr "$1" "$2")" "https://$3/hostname" -w ' (HTTP %{http_code})\n'
}
```

## Task 1: A certificate for shop.example.test

The listener `https` refers to `shop-tls`, which does not exist, so its
`ResolvedRefs` condition is `False` (`InvalidCertificateRef`). Let the
Gateway ask cert-manager for it, with the dates in the same step:

```bash
kubectl -n ch67-shop annotate gateway shop cert-manager.io/cluster-issuer=ch67-ca \
  cert-manager.io/duration=720h cert-manager.io/renew-before=240h
kubectl -n ch67-shop get certificate shop-tls \
  -o jsonpath='{.spec.duration} {.spec.renewBefore} {.status.notBefore} {.status.notAfter} {.status.renewalTime}{"\n"}'
visit ch67-shop shop shop.example.test
```

cert-manager creates the Certificate `shop-tls` (named after the Secret,
owned by the Gateway) with the listener's host name, and writes the Secret.
If you annotated the Gateway with the issuer first and added the dates
afterwards, the Secret still holds a 90-day certificate: a `duration` added
to a certificate issued without one only applies to the next one. Delete the
Secret to have it reissued now:

```bash
kubectl -n ch67-shop delete secret shop-tls
```

Writing the Certificate yourself works too (`secretName: shop-tls`,
`dnsNames: [shop.example.test]`, `duration: 720h`, `renewBefore: 240h`,
`issuerRef` to the ClusterIssuer `ch67-ca`).

## Task 2: A certificate from another namespace

```bash
kubectl -n ch67-shop get gateway shop -o jsonpath='{.status.listeners[?(@.name=="admin")].conditions}'
```

The listener `admin` is `RefNotPermitted`. The grant goes in the namespace
of the Secret, and names the Secret, so that `ch67-shop` gets nothing else:

```bash
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: shop-gateways
  namespace: ch67-certs
spec:
  from:
    - group: gateway.networking.k8s.io
      kind: Gateway
      namespace: ch67-shop
  to:
    - group: ""
      kind: Secret
      name: admin-tls
EOF
visit ch67-shop shop admin.example.test
```

Without `name`, the grant would allow every Secret in `ch67-certs`.

## Task 3: Pass vault's TLS through

A passthrough listener has no certificate; a TLSRoute matches the SNI:

```bash
kubectl -n ch67-shop patch gateway shop --type=json -p '[{"op": "add", "path": "/spec/listeners/-", "value":
  {"name": "vault", "protocol": "TLS", "port": 443, "hostname": "vault.example.test", "tls": {"mode": "Passthrough"}}}]'
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: TLSRoute
metadata:
  name: vault
  namespace: ch67-shop
spec:
  parentRefs:
    - name: shop
      sectionName: vault
  hostnames: ["vault.example.test"]
  rules:
    - backendRefs:
        - name: vault
          port: 443
EOF
visit ch67-shop shop vault.example.test
```

Check who answered the handshake: the serials must be the same.

```bash
docker exec ch67-outside sh -c "openssl s_client -connect $(addr ch67-shop shop):443 -servername vault.example.test </dev/null 2>/dev/null | openssl x509 -noout -serial"
kubectl -n ch67-shop get secret vault-tls -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -serial
```

An HTTPS listener with an HTTPRoute to vault would not do: the Gateway would
decrypt, and then speak plain HTTP to vault's TLS port.

## Task 4: TLS to ledger

The Gateway sends plain HTTP to ledger's port 443. Put the CA that signed
ledger's certificate in a ConfigMap (any name; the key must be `ca.crt`),
and tell the Gateway to use TLS for the Service's port `https`:

```bash
kubectl -n ch67-api create configmap lab-ca \
  --from-literal=ca.crt="$(kubectl -n ch67-api get secret ledger-tls -o jsonpath='{.data.ca\.crt}' | base64 -d)"
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata:
  name: ledger
  namespace: ch67-api
spec:
  targetRefs:
    - group: ""
      kind: Service
      name: ledger
      sectionName: https
  validation:
    caCertificateRefs:
      - group: ""
        kind: ConfigMap
        name: lab-ca
    hostname: ledger.ch67-api.svc.cluster.local
EOF
visit ch67-api api api.example.test
```

A wrong `hostname` gives a 503 while the policy's status still says
`Accepted`; a missing ConfigMap gives a 500 and `NoValidCACertificate`.

## Task 5: The expired certificate

Follow the chain from the Gateway to the issuer:

```bash
docker exec ch67-outside sh -c "openssl s_client -connect $(addr ch67-legacy legacy):443 -servername old.example.test </dev/null 2>/dev/null | openssl x509 -noout -dates"
kubectl -n ch67-legacy get certificates
kubectl -n ch67-legacy get certificaterequests
kubectl -n ch67-legacy get certificaterequest old-tls-1 -o jsonpath='{.status.conditions}'
kubectl get clusterissuer ch67-old-ca -o jsonpath='{.status.conditions[0].message}'
```

The Certificate `old-tls` is not Ready; its request is `Pending` because the
ClusterIssuer `ch67-old-ca` is not Ready: its CA Secret `ch67-old-ca` does
not exist. The old CA's key is gone, so point the Certificate at the lab CA:

```bash
kubectl -n ch67-legacy patch certificate old-tls --type=merge \
  -p '{"spec": {"issuerRef": {"group": "cert-manager.io", "kind": "ClusterIssuer", "name": "ch67-ca"}}}'
kubectl -n ch67-legacy wait --for=condition=Ready certificate/old-tls --timeout=60s
visit ch67-legacy legacy old.example.test
```

cert-manager issues a new certificate into `old-tls` at once, and the
Gateway serves it without a restart.
