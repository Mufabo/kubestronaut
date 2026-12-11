#!/usr/bin/env bash
# Chapter 67 lab: certificates for Gateways.
#   cert-manager  installed if missing (Helm, Gateway API support on), with the
#                 lab CA: ClusterIssuers ch67-bootstrap (selfSigned) and ch67-ca
#   ch67-pool     LoadBalancer addresses 172.18.67.16/28, announced on the kind network
#   ch67-outside  a netshoot container outside the cluster, with the lab CA in /tmp/ca.crt
#   ch67-shop     web, vault (HTTPS with its own certificate), and Gateway shop:
#                 listener https (shop.example.test, Secret shop-tls, missing) and
#                 listener admin (admin.example.test, Secret admin-tls in ch67-certs)
#   ch67-certs    Certificate admin-tls
#   ch67-api      ledger (HTTPS only, certificate for its Service name) behind
#                 Gateway api (api.example.test)
#   ch67-legacy   Gateway legacy (old.example.test) with an expired Secret old-tls,
#                 whose Certificate asks the broken ClusterIssuer ch67-old-ca
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

cluster_require "$LAB_PROFILE"
require_cmd helm
docker rm -f "$OUTSIDE" >/dev/null 2>&1 || true
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
remove_lab_cas
kubectl delete ciliumloadbalancerippools.cilium.io ch67-pool --ignore-not-found >/dev/null
kubectl delete ciliuml2announcementpolicies.cilium.io ch67-l2 --ignore-not-found >/dev/null

install_cert_manager
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE"

# The lab CA. cert-manager's webhook can answer a few seconds after its Pod is
# Ready, so the first apply is retried.
lab_ca() {
  kubectl apply -f - <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: ch67-bootstrap
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ${CA}
  namespace: ${CM_NS}
spec:
  isCA: true
  commonName: Chapter 67 Lab CA
  secretName: ${CA}
  duration: 87600h
  privateKey:
    algorithm: ECDSA
    size: 256
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: ch67-bootstrap
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: ${CA}
spec:
  ca:
    secretName: ${CA}
---
# The old CA's key pair was lost: this issuer cannot sign.
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: ${OLD_CA}
spec:
  ca:
    secretName: ${OLD_CA}
YAML
}
wait_for "cert-manager's webhook to accept the lab CA" 120 lab_ca
kubectl wait --for=condition=Ready "clusterissuer/${CA}" --timeout=120s >/dev/null

kubectl apply -f - >/dev/null <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: ch67-pool
spec:
  blocks:
    - cidr: 172.18.67.16/28
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: ch67-l2
spec:
  interfaces: ["^eth0$"]
  loadBalancerIPs: true
YAML

docker run -d --name "$OUTSIDE" --network kind "$NETSHOOT_IMAGE" sleep infinity >/dev/null
kubectl -n "$CM_NS" get secret "$CA" -o jsonpath='{.data.ca\.crt}' | base64 -d |
  docker exec -i "$OUTSIDE" sh -c 'cat > /tmp/ca.crt'

for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done

# app <namespace> <name> <port> [secret]: an agnhost Deployment and its Service.
# With a Secret, it serves HTTPS on 8443 with that certificate (Service port
# https, 443); without, plain HTTP on 8080 (Service port 80).
app() {
  local ns=$1 name=$2 secret=${3:-} args='["netexec", "--http-port=8080"]' mounts="" volumes="" port="port: 80" target=8080
  if [[ -n "$secret" ]]; then
    args='["netexec", "--http-port=8443", "--tls-cert-file=/certs/tls.crt", "--tls-private-key-file=/certs/tls.key"]'
    mounts=$'          volumeMounts:\n            - name: certs\n              mountPath: /certs\n              readOnly: true'
    volumes=$'      volumes:\n        - name: certs\n          secret:\n            secretName: '"$secret"
    port=$'name: https\n      port: 443'
    target=8443
  fi
  kubectl -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${name}
spec:
  selector:
    matchLabels: {app: ${name}}
  template:
    metadata:
      labels: {app: ${name}}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: ${name}
          image: ${AGNHOST_IMAGE}
          args: ${args}
${mounts}
${volumes}
---
apiVersion: v1
kind: Service
metadata:
  name: ${name}
spec:
  selector: {app: ${name}}
  ports:
    - ${port}
      targetPort: ${target}
YAML
}

# certificate <namespace> <name> <dns name> [issuer]: a cert-manager Certificate
# whose Secret has the same name.
certificate() {
  kubectl -n "$1" apply -f - >/dev/null <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: $2
spec:
  secretName: $2
  dnsNames: ["$3"]
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: ${4:-$CA}
YAML
}

# ch67-shop and ch67-certs (Tasks 1 to 3)
certificate "$CERTS" admin-tls admin.example.test
certificate "$SHOP" vault-tls vault.example.test
app "$SHOP" web
app "$SHOP" vault vault-tls
kubectl -n "$SHOP" apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: shop
spec:
  gatewayClassName: cilium
  listeners:
    - name: https
      protocol: HTTPS
      port: 443
      hostname: shop.example.test
      tls:
        mode: Terminate
        certificateRefs:
          - name: shop-tls
    - name: admin
      protocol: HTTPS
      port: 443
      hostname: admin.example.test
      tls:
        mode: Terminate
        certificateRefs:
          - namespace: ch67-certs
            name: admin-tls
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: web
spec:
  parentRefs:
    - name: shop
      sectionName: https
  hostnames: ["shop.example.test"]
  rules:
    - backendRefs:
        - name: web
          port: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: admin
spec:
  parentRefs:
    - name: shop
      sectionName: admin
  hostnames: ["admin.example.test"]
  rules:
    - backendRefs:
        - name: web
          port: 80
YAML

# ch67-api (Task 4)
certificate "$API" ledger-tls "ledger.${API}.svc.cluster.local"
certificate "$API" api-tls api.example.test
app "$API" ledger ledger-tls
kubectl -n "$API" apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: api
spec:
  gatewayClassName: cilium
  listeners:
    - name: https
      protocol: HTTPS
      port: 443
      hostname: api.example.test
      tls:
        mode: Terminate
        certificateRefs:
          - name: api-tls
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: api
spec:
  parentRefs:
    - name: api
  hostnames: ["api.example.test"]
  rules:
    - backendRefs:
        - name: ledger
          port: 443
YAML

# ch67-legacy (Task 5): a certificate from the lab CA that expired on
# 2025-12-01, made in the outside container (its OpenSSL can set the dates),
# and a Certificate that should have renewed it but asks the broken issuer.
kubectl -n "$CM_NS" get secret "$CA" -o jsonpath='{.data.tls\.crt}' | base64 -d |
  docker exec -i "$OUTSIDE" sh -c 'cat > /tmp/signer.crt'
kubectl -n "$CM_NS" get secret "$CA" -o jsonpath='{.data.tls\.key}' | base64 -d |
  docker exec -i "$OUTSIDE" sh -c 'cat > /tmp/signer.key'
docker exec "$OUTSIDE" openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -CA /tmp/signer.crt -CAkey /tmp/signer.key -keyout /tmp/old.key -out /tmp/old.crt \
  -subj /CN=old.example.test -addext subjectAltName=DNS:old.example.test -addext basicConstraints=CA:FALSE \
  -not_before 20251101000000Z -not_after 20251201000000Z >/dev/null 2>&1
kubectl -n "$LEGACY" create secret tls old-tls \
  --cert=<(docker exec "$OUTSIDE" cat /tmp/old.crt) --key=<(docker exec "$OUTSIDE" cat /tmp/old.key) >/dev/null
docker exec "$OUTSIDE" rm -f /tmp/signer.crt /tmp/signer.key /tmp/old.key /tmp/old.crt
certificate "$LEGACY" old-tls old.example.test "$OLD_CA"
app "$LEGACY" web
kubectl -n "$LEGACY" apply -f - >/dev/null <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: legacy
spec:
  gatewayClassName: cilium
  listeners:
    - name: old
      protocol: HTTPS
      port: 443
      hostname: old.example.test
      tls:
        mode: Terminate
        certificateRefs:
          - name: old-tls
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: web
spec:
  parentRefs:
    - name: legacy
  hostnames: ["old.example.test"]
  rules:
    - backendRefs:
        - name: web
          port: 80
YAML

for c in "${CERTS}/admin-tls" "${SHOP}/vault-tls" "${API}/ledger-tls" "${API}/api-tls"; do
  kubectl -n "${c%%/*}" wait --for=condition=Ready "certificate/${c#*/}" --timeout=120s >/dev/null
done
for ns in "$SHOP" "$API" "$LEGACY"; do
  kubectl -n "$ns" rollout status deployment --timeout=180s >/dev/null
done
for gw in "${API}/api" "${LEGACY}/legacy"; do
  has_addr() { [[ -n "$(gw_addr "${gw%%/*}" "${gw#*/}")" ]]; }
  wait_for "Gateway ${gw} to get an address" 180 has_addr
done
# Gateway shop has no working listener until Task 1 or 2 is done, so Cilium
# does not program it, and it has no address yet.
shop_unaccepted() {
  [[ "$(kubectl -n "$SHOP" get gateway shop -o jsonpath='{.status.conditions[?(@.type=="Accepted")].reason}' 2>/dev/null)" == ListenersNotValid ]]
}
wait_for "Gateway shop to report its listeners" 120 shop_unaccepted
# The starting state is settled when the Gateways answer as broken as intended:
# ledger rejects plain HTTP, and legacy serves the expired certificate.
api_plain() {
  [[ "$(docker exec "$OUTSIDE" curl -s -o /dev/null -w '%{http_code}' --max-time 5 --cacert /tmp/ca.crt \
    --resolve "api.example.test:443:$(gw_addr "$API" api)" https://api.example.test/hostname)" == 400 ]]
}
wait_for "Gateway api to reach ledger" 120 api_plain
old_expired() { [[ "$(served_serial "$LEGACY" legacy old.example.test)" == "$(secret_serial "$LEGACY" old-tls)" ]]; }
wait_for "Gateway legacy to serve old-tls" 120 old_expired

shop_addr="$(gw_addr "$SHOP" shop)"
info "Lab ready. Gateways: shop ${shop_addr:-(no address yet)}, api $(gw_addr "$API" api), legacy $(gw_addr "$LEGACY" legacy)"
info "From outside: docker exec ${OUTSIDE} curl --cacert /tmp/ca.crt --resolve <name>:443:<address> https://<name>/hostname"
