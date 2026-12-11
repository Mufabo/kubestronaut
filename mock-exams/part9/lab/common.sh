# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # variables come from the sourcing script and lab.env
# Shared helpers for the Part IX simulator. Sourced by the lab scripts.
# Outside the cluster: a partner server, a stand-in metadata service, and a
# client that trusts the exam CA, all on the kind network. In the cluster:
# Istio (sidecars) and cert-manager, installed if missing (and removed at
# teardown only if this exam installed them), the exam CA, an address pool
# with L2 announcements, and nine namespaces.

STATE="${here}/.state"
CTX=p9-a
NAMESPACES=(p9-shop p9-pay p9-ops p9-dev p9-guest p9-web p9-bank p9-store p9-hr)
PARTNER=p9-partner
PARTNER_IP=172.18.90.10
METADATA=p9-metadata
METADATA_IP=172.18.90.254
CLIENT=p9-client
POOL_CIDR=172.18.90.32/28
ISSUER=https://auth.p9.test
W2="${CLUSTER_NAME}-worker2"
CHART=(cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" --namespace kube-system)
CM_NS=cert-manager
CM_RELEASE=cert-manager

cilium_cfg() { kubectl -n kube-system get configmap cilium-config -o jsonpath="{.data.$1}" 2>/dev/null; }

# remove_cluster_objects   everything outside the namespaces that the exam or the candidate creates
remove_cluster_objects() {
  docker rm -f "$PARTNER" "$METADATA" "$CLIENT" >/dev/null 2>&1 || true
  kubectl delete ciliumclusterwidenetworkpolicies.cilium.io block-metadata --ignore-not-found >/dev/null
  kubectl delete ciliumloadbalancerippools.cilium.io p9-pool --ignore-not-found >/dev/null
  kubectl delete ciliuml2announcementpolicies.cilium.io p9-l2 --ignore-not-found >/dev/null
  if kubectl get crd clusterissuers.cert-manager.io >/dev/null 2>&1; then
    kubectl delete clusterissuer p9-bootstrap p9-ca --ignore-not-found >/dev/null
    kubectl -n "$CM_NS" delete certificate p9-ca --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n "$CM_NS" delete secret p9-ca --ignore-not-found >/dev/null 2>&1 || true
  fi
}

# encryption_on: WireGuard (or any Cilium encryption) is switched on.
encryption_on() {
  [[ "$(cilium_cfg enable-wireguard)" == true || "$(cilium_cfg encrypt-node)" == true ]] && return 0
  [[ "$(helm -n kube-system get values cilium -o json 2>/dev/null | python3 -c 'import json,sys; print(str((json.load(sys.stdin).get("encryption") or {}).get("enabled", False)).lower())' 2>/dev/null)" == true ]]
}
# encryption_off: Cilium without encryption, as the profile installs it; the agents restart.
encryption_off() {
  require_cmd helm
  info "turning Cilium's encryption off (Helm upgrade, then the agents restart)"
  helm upgrade cilium "${CHART[@]}" --reuse-values --set encryption.enabled=false \
    --set encryption.nodeEncryption=false --wait --timeout 10m >/dev/null
  kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
  kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
}

install_istio() {
  require_cmd istioctl
  [[ "$(istioctl version --remote=false 2>/dev/null)" == *"${ISTIO_VERSION}"* ]] ||
    die "this exam needs istioctl ${ISTIO_VERSION} (versions.env); Chapter 36 shows how to install it"
  if ! kubectl -n istio-system get deployment istiod >/dev/null 2>&1; then
    info "installing Istio ${ISTIO_VERSION} (minimal profile: istiod only, for sidecars)"
    istioctl install -y --set profile=minimal \
      --set values.pilot.resources.requests.cpu=50m --set values.pilot.resources.requests.memory=128Mi \
      --set values.global.proxy.resources.requests.cpu=10m --set values.global.proxy.resources.requests.memory=32Mi \
      >/dev/null 2>&1 || die "istioctl install failed; run it by hand to see why"
    mkdir -p "$STATE"
    touch "${STATE}/istio-installed"
  fi
  kubectl -n istio-system rollout status deployment/istiod --timeout=300s >/dev/null
}
remove_istio() {
  if [[ -f "${STATE}/istio-installed" ]]; then
    info "removing the Istio this exam installed"
    istioctl uninstall --purge -y >/dev/null 2>&1 || true
    remove_istio_gatewayclasses
    lab_teardown_ns istio-system
    rm -f "${STATE}/istio-installed"
  fi
}

# install_cert_manager: cert-manager with its Gateway API support; a Helm
# release cert-manager that is already there is reused.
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
    mkdir -p "$STATE"
    touch "${STATE}/cert-manager-installed"
  fi
}
remove_cert_manager() {
  if [[ -f "${STATE}/cert-manager-installed" ]]; then
    info "removing the cert-manager this exam installed"
    helm uninstall "$CM_RELEASE" -n "$CM_NS" --wait >/dev/null 2>&1 || true
    local crds
    crds="$(kubectl get crd -o name 2>/dev/null | grep -E '\.cert-manager\.io$' || true)"
    # shellcheck disable=SC2086
    [[ -z "$crds" ]] || kubectl delete $crds --ignore-not-found >/dev/null
    lab_teardown_ns "$CM_NS"
    rm -f "${STATE}/cert-manager-installed"
  fi
}

# make_tokens <dir>: an RSA key pair, its JWKS (jwks.json), and four tokens from
# the issuer $ISSUER. The private keys are thrown away.
make_tokens() {
  local d=$1 key other n now
  key="$(mktemp)" other="$(mktemp)"
  b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
  jwt() {
    local h p
    h=$(printf '{"alg":"RS256","typ":"JWT","kid":"p9"}' | b64url)
    p=$(printf '%s' "$1" | b64url)
    echo "$h.$p.$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "$2" | b64url)"
  }
  openssl genrsa -out "$key" 2048 2>/dev/null
  openssl genrsa -out "$other" 2048 2>/dev/null
  n=$(openssl rsa -in "$key" -noout -modulus | cut -d= -f2 |
    python3 -c 'import sys; sys.stdout.buffer.write(bytes.fromhex(sys.stdin.read().strip()))' | b64url)
  printf '{"keys": [{"kty": "RSA", "kid": "p9", "alg": "RS256", "use": "sig", "e": "AQAB", "n": "%s"}]}\n' "$n" >"$d/jwks.json"
  now=$(date +%s)
  jwt '{"iss":"'"$ISSUER"'","sub":"erin","groups":["staff","finance"],"exp":'$((now + 30 * 86400))'}' "$key" >"$d/finance.jwt"
  jwt '{"iss":"'"$ISSUER"'","sub":"frank","groups":["staff"],"exp":'$((now + 30 * 86400))'}' "$key" >"$d/staff.jwt"
  jwt '{"iss":"'"$ISSUER"'","sub":"erin","groups":["staff","finance"],"exp":'$((now - 3600))'}' "$key" >"$d/expired.jwt"
  jwt '{"iss":"'"$ISSUER"'","sub":"mallory","groups":["finance"],"exp":'$((now + 30 * 86400))'}' "$other" >"$d/forged.jwt"
  rm -f "$key" "$other"
}

# status <ns>/<deployment> <url> [curl options...]   the HTTP status a request
# from that Deployment's shell container gets; 000 when nothing answers in 3 s
status() {
  local w=$1 u=$2 out
  shift 2
  out="$(kubectl -n "${w%/*}" exec "deploy/${w#*/}" -c shell -- curl -s -o /dev/null -m 3 -w '%{http_code}' "$@" "$u" 2>/dev/null)"
  if [[ "$out" =~ ^[0-9]{3}$ ]]; then echo "$out"; else echo 000; fi
}
# resolves <ns>/<deployment> <name>   a DNS lookup from that Pod returns an address
resolves() {
  local out
  out="$(kubectl -n "${1%/*}" exec "deploy/${1#*/}" -c shell -- dig +short +time=2 +tries=1 "$2" 2>/dev/null)"
  [[ "$out" =~ [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ ]]
}
