# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # names used by the sourcing scripts; here comes from them
# Chapter 67 lab: names and helpers shared by setup, verify, solve, and teardown.
# Sourced after tools/lib.sh and lab.env; expects $here to be the lab directory.

SHOP=ch67-shop
CERTS=ch67-certs
API=ch67-api
LEGACY=ch67-legacy
NAMESPACES=("$SHOP" "$CERTS" "$API" "$LEGACY")
OUTSIDE=ch67-outside
CM_NS=cert-manager
CM_RELEASE=cert-manager
CM_MARK="${here}/.state/cert-manager-installed"
CA=ch67-ca
OLD_CA=ch67-old-ca

# install_cert_manager: cert-manager in the namespace cert-manager, with its
# Gateway API support on. A release that is already there is reused (and its
# Gateway API support switched on); only a release this lab installed is
# removed again by teardown.
install_cert_manager() {
  require_cmd helm
  if helm status "$CM_RELEASE" -n "$CM_NS" >/dev/null 2>&1; then
    info "cert-manager is installed; making sure it reads Gateways"
    helm upgrade "$CM_RELEASE" cert-manager --repo https://charts.jetstack.io --version "$CERT_MANAGER_VERSION" \
      -n "$CM_NS" --reuse-values --set config.gatewayAPI.enabled=true --wait --timeout 5m >/dev/null
  elif kubectl get crd certificates.cert-manager.io >/dev/null 2>&1; then
    die "cert-manager is installed, but not as the Helm release ${CM_RELEASE} in ${CM_NS}; remove it first (Chapter 24: make teardown CH=24)"
  else
    info "installing cert-manager ${CERT_MANAGER_VERSION} (Helm, with Gateway API support)"
    helm install "$CM_RELEASE" cert-manager --repo https://charts.jetstack.io --version "$CERT_MANAGER_VERSION" \
      -n "$CM_NS" --create-namespace --set crds.enabled=true --set config.gatewayAPI.enabled=true \
      --set global.leaderElection.namespace="$CM_NS" --wait --timeout 5m >/dev/null
    mkdir -p "${here}/.state"
    touch "$CM_MARK"
  fi
}

remove_cert_manager() {
  if [[ -f "$CM_MARK" ]]; then
    info "removing the cert-manager this lab installed"
    helm uninstall "$CM_RELEASE" -n "$CM_NS" --wait >/dev/null 2>&1 || true
    local crds
    crds="$(kubectl get crd -o name 2>/dev/null | grep -E '\.cert-manager\.io$' || true)"
    # shellcheck disable=SC2086
    [[ -z "$crds" ]] || kubectl delete $crds --ignore-not-found >/dev/null
    lab_teardown_ns "$CM_NS"
    rm -f "$CM_MARK"
  fi
}

# remove_lab_cas: the lab's issuers, its CA certificate, and their Secrets.
remove_lab_cas() {
  kubectl get crd clusterissuers.cert-manager.io >/dev/null 2>&1 || return 0
  kubectl delete clusterissuer ch67-bootstrap "$CA" "$OLD_CA" --ignore-not-found >/dev/null
  kubectl -n "$CM_NS" delete certificate "$CA" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$CM_NS" delete secret "$CA" "$OLD_CA" --ignore-not-found >/dev/null 2>&1 || true
}

gw_addr() { kubectl -n "$1" get gateway "$2" -o jsonpath='{.status.addresses[0].value}' 2>/dev/null; }

# visit <namespace> <gateway> <host>: the body of GET /hostname over HTTPS from
# outside the cluster, with SNI, checked against the lab CA. Fails on any TLS
# or HTTP error.
visit() {
  local addr
  addr="$(gw_addr "$1" "$2")"
  [[ -n "$addr" ]] || return 1
  docker exec "$OUTSIDE" curl -sf --max-time 5 --cacert /tmp/ca.crt \
    --resolve "${3}:443:${addr}" "https://${3}/hostname" 2>/dev/null
}

# served_serial <namespace> <gateway> <host>: the serial of the certificate the
# Gateway sends for that host name.
served_serial() {
  local addr
  addr="$(gw_addr "$1" "$2")"
  [[ -n "$addr" ]] || return 1
  docker exec "$OUTSIDE" sh -c "openssl s_client -connect ${addr}:443 -servername $3 </dev/null 2>/dev/null |
    openssl x509 -noout -serial" 2>/dev/null
}

secret_serial() {
  kubectl -n "$1" get secret "$2" -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d 2>/dev/null |
    openssl x509 -noout -serial 2>/dev/null
}

# certificate_for <namespace> <secret>: "<issuer kind>/<issuer name> <Ready>
# <notBefore> <notAfter> <renewalTime>" for each Certificate that writes that Secret.
certificate_for() {
  kubectl -n "$1" get certificates.cert-manager.io -o jsonpath="{range .items[?(@.spec.secretName==\"$2\")]}{.spec.issuerRef.kind}/{.spec.issuerRef.name} {.status.conditions[?(@.type==\"Ready\")].status} {.status.notBefore} {.status.notAfter} {.status.renewalTime}{\"\\n\"}{end}" 2>/dev/null
}

seconds() { date -u -d "$1" +%s 2>/dev/null; }

# Task 1: shop.example.test, with a cert-manager certificate from ch67-ca that
# is valid for 30 days and renewed 10 days before it expires.
t1() {
  local body line issuer ready nb na rt
  body="$(visit "$SHOP" shop shop.example.test)" || return 1
  [[ "$body" == web-* ]] || return 1
  line="$(certificate_for "$SHOP" shop-tls)"
  [[ -n "$line" && "$line" != *$'\n'* ]] || return 1
  read -r issuer ready nb na rt <<<"$line"
  [[ "$issuer" == "ClusterIssuer/${CA}" && "$ready" == True ]] || return 1
  (($(seconds "$na") - $(seconds "$nb") == 720 * 3600)) || return 1
  (($(seconds "$na") - $(seconds "$rt") == 240 * 3600)) || return 1
  [[ "$(served_serial "$SHOP" shop shop.example.test)" == "$(secret_serial "$SHOP" shop-tls)" ]]
}

# Task 2: admin.example.test with the Secret from ch67-certs, allowed for that
# one Secret only.
t2() {
  local body grants
  body="$(visit "$SHOP" shop admin.example.test)" || return 1
  [[ "$body" == web-* ]] || return 1
  grants="$(kubectl -n "$CERTS" get referencegrants -o json 2>/dev/null)" || return 1
  python3 -c '
import json, sys
ok = False
for g in json.load(sys.stdin)["items"]:
    froms = [f for f in g["spec"].get("from", [])
             if f.get("group") == "gateway.networking.k8s.io" and f.get("kind") == "Gateway" and f.get("namespace") == sys.argv[1]]
    if not froms:
        continue
    for t in g["spec"].get("to", []):
        if t.get("group", "") == "" and t.get("kind") == "Secret":
            if t.get("name") != "admin-tls":
                sys.exit(1)
            ok = True
sys.exit(0 if ok else 1)' "$SHOP" <<<"$grants"
}

# Task 3: vault.example.test passed through to vault, which answers the
# handshake with its own certificate.
t3() {
  local body
  body="$(visit "$SHOP" shop vault.example.test)" || return 1
  [[ "$body" == vault-* ]] || return 1
  [[ "$(served_serial "$SHOP" shop vault.example.test)" == "$(secret_serial "$SHOP" vault-tls)" ]]
}

# Task 4: api.example.test reaches ledger, which speaks only HTTPS and is
# checked against the lab CA and its name.
t4() {
  local body
  body="$(visit "$API" api api.example.test)" || return 1
  [[ "$body" == ledger-* ]]
}

# Task 5: old.example.test serves a valid certificate from the lab CA, and
# the Secret is kept by a Certificate that is Ready.
t5() {
  local body line ready
  body="$(visit "$LEGACY" legacy old.example.test)" || return 1
  [[ "$body" == web-* ]] || return 1
  line="$(certificate_for "$LEGACY" old-tls)"
  [[ -n "$line" && "$line" != *$'\n'* ]] || return 1
  read -r _ ready _ <<<"$line"
  [[ "$ready" == True ]]
}
