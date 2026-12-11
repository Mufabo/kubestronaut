# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # names used by the sourcing scripts; here comes from them
# Shared by the Chapter 68 lab scripts.
#   ch68-shop (sidecars): api, orders, reports, catalog (agnhost, Service port
#     80 -> 8080, each with its own ServiceAccount), and the callers web and
#     checkout (netshoot, own ServiceAccounts). AuthorizationPolicy orders
#     (checkout may POST, but on the Service's port 80).
#   ch68-dev (sidecars): tester.   ch68-legacy (no sidecar): outsider.
#   ch68-vault (no sidecars): vault on kbook-worker2, teller and intruder on
#     kbook-worker; CiliumNetworkPolicy vault lets teller in, unauthenticated.
#   /tmp/kbook/ch68: jwks.json, and the tokens finance.jwt, staff.jwt,
#     expired.jwt, forged.jwt (issuer https://auth.ch68.test).

SHOP=ch68-shop DEV=ch68-dev LEGACY=ch68-legacy VAULT=ch68-vault
NAMESPACES=("$SHOP" "$DEV" "$LEGACY" "$VAULT")
ISSUER=https://auth.ch68.test
W1=kbook-worker W2=kbook-worker2
CHART=(cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" --namespace kube-system)
ISTIO_MARK="${here}/.state/istio-installed"
AUTH_MARK="${here}/.state/mutual-auth-on"

install_istio() {
  require_cmd istioctl
  [[ "$(istioctl version --remote=false 2>/dev/null)" == *"${ISTIO_VERSION}"* ]] ||
    die "this lab needs istioctl ${ISTIO_VERSION} (versions.env); Chapter 36 shows how to install it"
  if ! kubectl -n istio-system get deployment istiod >/dev/null 2>&1; then
    info "installing Istio ${ISTIO_VERSION} (minimal profile: istiod only, for sidecars)"
    istioctl install -y --set profile=minimal \
      --set values.pilot.resources.requests.cpu=50m --set values.pilot.resources.requests.memory=128Mi \
      --set values.global.proxy.resources.requests.cpu=10m --set values.global.proxy.resources.requests.memory=32Mi \
      >/dev/null 2>&1 || die "istioctl install failed; run it by hand to see why"
    mkdir -p "${here}/.state"
    touch "$ISTIO_MARK"
  fi
  kubectl -n istio-system rollout status deployment/istiod --timeout=300s >/dev/null
}

remove_istio() {
  if [[ -f "$ISTIO_MARK" ]]; then
    info "removing the Istio this lab installed"
    istioctl uninstall --purge -y >/dev/null 2>&1 || true
    remove_istio_gatewayclasses
    lab_teardown_ns istio-system
    rm -f "$ISTIO_MARK"
  fi
}

cilium_cfg() { kubectl -n kube-system get configmap cilium-config -o jsonpath="{.data.$1}" 2>/dev/null; }

# mutual_auth_on: Cilium's mutual authentication with the SPIRE its chart
# installs. Cilium 1.20.5's chart runs the SPIRE 1.15 server as UID 1000, which
# cannot create its socket in the root-owned hostPath the chart mounts; the
# server then stops right after it starts. Running it as root avoids that.
mutual_auth_on() {
  require_cmd helm
  if [[ "$(cilium_cfg mesh-auth-mutual-enabled)" != true ]]; then
    info "turning on Cilium's mutual authentication (Helm upgrade with SPIRE, then the agents restart)"
    helm upgrade cilium "${CHART[@]}" --reuse-values --set authentication.enabled=true \
      --set authentication.mutual.spire.enabled=true --set authentication.mutual.spire.install.enabled=true \
      --set authentication.mutual.spire.install.server.securityContext.runAsUser=0 \
      --set authentication.mutual.spire.install.server.securityContext.runAsGroup=0 >/dev/null
    kubectl -n kube-system rollout restart deployment/cilium-operator daemonset/cilium >/dev/null
    mkdir -p "${here}/.state"
    touch "$AUTH_MARK"
  fi
  kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
  kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s >/dev/null
  kubectl -n cilium-spire rollout status statefulset/spire-server --timeout=300s >/dev/null
  kubectl -n cilium-spire rollout status daemonset/spire-agent --timeout=300s >/dev/null
}

mutual_auth_off() {
  if [[ -f "$AUTH_MARK" ]]; then
    info "turning Cilium's mutual authentication off again (Helm upgrade, then the agents restart)"
    helm upgrade cilium "${CHART[@]}" --reuse-values --set authentication.enabled=false \
      --set authentication.mutual.spire.enabled=false --set authentication.mutual.spire.install.enabled=false \
      --set authentication.mutual.spire.install.server.securityContext=null >/dev/null
    kubectl -n kube-system rollout restart deployment/cilium-operator daemonset/cilium >/dev/null
    kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
    kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s >/dev/null
    lab_teardown_ns cilium-spire
    rm -f "$AUTH_MARK"
  fi
}

# make_tokens <dir>: an RSA key pair, its JWKS (jwks.json), and four tokens
# from the issuer $ISSUER. The private key is thrown away.
make_tokens() {
  local d=$1 key other n now
  key="$(mktemp)" other="$(mktemp)"
  b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
  jwt() {
    local h p
    h=$(printf '{"alg":"RS256","typ":"JWT","kid":"ch68-lab"}' | b64url)
    p=$(printf '%s' "$1" | b64url)
    echo "$h.$p.$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "$2" | b64url)"
  }
  openssl genrsa -out "$key" 2048 2>/dev/null
  openssl genrsa -out "$other" 2048 2>/dev/null
  n=$(openssl rsa -in "$key" -noout -modulus | cut -d= -f2 |
    python3 -c 'import sys; sys.stdout.buffer.write(bytes.fromhex(sys.stdin.read().strip()))' | b64url)
  printf '{"keys": [{"kty": "RSA", "kid": "ch68-lab", "alg": "RS256", "use": "sig", "e": "AQAB", "n": "%s"}]}\n' "$n" >"$d/jwks.json"
  now=$(date +%s)
  jwt '{"iss":"'"$ISSUER"'","sub":"carol","groups":["finance"],"exp":'$((now + 30 * 86400))'}' "$key" >"$d/finance.jwt"
  jwt '{"iss":"'"$ISSUER"'","sub":"dave","groups":["staff"],"exp":'$((now + 30 * 86400))'}' "$key" >"$d/staff.jwt"
  jwt '{"iss":"'"$ISSUER"'","sub":"carol","groups":["finance"],"exp":'$((now - 3600))'}' "$key" >"$d/expired.jwt"
  jwt '{"iss":"'"$ISSUER"'","sub":"mallory","groups":["finance"],"exp":'$((now + 30 * 86400))'}' "$other" >"$d/forged.jwt"
  rm -f "$key" "$other"
}

# code <ns>/<deployment> <method> <url> [curl options]: the HTTP status the caller gets (000: no answer)
code() {
  local w=$1 m=$2 u=$3; shift 3
  kubectl -n "${w%%/*}" exec deploy/"${w#*/}" -- curl -s -o /dev/null -m 5 -X "$m" "$@" -w '%{http_code}' "$u" 2>/dev/null
}
token() { tr -d '[:space:]' <"${LAB_ANSWERS}/$1.jwt"; }

# Task 1: a workload no other task opens (catalog) refuses callers from the mesh.
t1() {
  [[ "$(code "$SHOP/web" GET "http://catalog.${SHOP}/hostname")" == 403 ]] || return 1
  [[ "$(code "$DEV/tester" GET "http://catalog.${SHOP}/hostname")" == 403 ]]
}

# Task 2: api answers web's GET /hostname and GET /echo, and nothing else.
t2() {
  local api="http://api.${SHOP}"
  [[ "$(code "$SHOP/web" GET "$api/hostname")" == 200 ]] || return 1
  [[ "$(code "$SHOP/web" GET "$api/echo?msg=ch68")" == 200 ]] || return 1
  [[ "$(code "$SHOP/web" POST "$api/echo?msg=ch68")" == 403 ]] || return 1
  [[ "$(code "$SHOP/web" GET "$api/clientip")" == 403 ]] || return 1
  [[ "$(code "$SHOP/checkout" GET "$api/hostname")" == 403 ]] || return 1
  [[ "$(code "$DEV/tester" GET "$api/hostname")" == 403 ]]
}

# Task 3: checkout's POST reaches orders; web and tester are refused.
t3() {
  local orders="http://orders.${SHOP}/echo?msg=ch68"
  [[ "$(code "$SHOP/checkout" POST "$orders")" == 200 ]] || return 1
  [[ "$(code "$SHOP/web" POST "$orders")" == 403 ]] || return 1
  [[ "$(code "$DEV/tester" POST "$orders")" == 403 ]]
}

# Task 4: reports answers outsider only with a valid token whose groups has finance.
t4() {
  local reports="http://reports.${SHOP}/hostname"
  [[ "$(code "$LEGACY/outsider" GET "$reports" -H "Authorization: Bearer $(token finance)")" == 200 ]] || return 1
  [[ "$(code "$LEGACY/outsider" GET "$reports" -H "Authorization: Bearer $(token staff)")" == 403 ]] || return 1
  [[ "$(code "$LEGACY/outsider" GET "$reports")" == 403 ]] || return 1
  [[ "$(code "$LEGACY/outsider" GET "$reports" -H "Authorization: Bearer $(token forged)")" == 401 ]] || return 1
  [[ "$(code "$LEGACY/outsider" GET "$reports" -H "Authorization: Bearer $(token expired)")" == 401 ]]
}

identity() { kubectl -n "$VAULT" get ciliumendpoint "$1" -o jsonpath='{.status.identity.id}' 2>/dev/null; }
vault_url() { echo "http://$(kubectl -n "$VAULT" get pod vault -o jsonpath='{.status.podIP}'):8080/hostname"; }
pod_code() { kubectl -n "$VAULT" exec "$1" -- curl -s -o /dev/null -m 5 -w '%{http_code}' "$(vault_url)" 2>/dev/null; }

# teller_rules_authenticated: every ingress rule of a CiliumNetworkPolicy in
# ch68-vault that selects vault and lets teller in requires authentication
# (and there is at least one).
teller_rules_authenticated() {
  kubectl -n "$VAULT" get ciliumnetworkpolicies -o json 2>/dev/null | python3 -c '
import json, sys
found = False
for p in json.load(sys.stdin)["items"]:
    specs = [p["spec"]] if "spec" in p else []
    specs += p.get("specs", [])
    for s in specs:
        sel = (s.get("endpointSelector") or {}).get("matchLabels") or {}
        if sel.get("app") != "vault":
            continue
        for rule in s.get("ingress", []):
            froms = rule.get("fromEndpoints", [])
            if any((f.get("matchLabels") or {}).get("app") == "teller" for f in froms):
                found = True
                if (rule.get("authentication") or {}).get("mode") != "required":
                    sys.exit(1)
sys.exit(0 if found else 1)'
}

# auth_entry: the agent on vault's node holds an authentication between vault's and teller's identities.
auth_entry() {
  local agent v t
  v="$(identity vault)" t="$(identity teller)"
  [[ -n "$v" && -n "$t" ]] || return 1
  agent="$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName="$W2" -o name 2>/dev/null)"
  kubectl -n kube-system exec "$agent" -c cilium-agent -- cilium-dbg bpf auth list 2>/dev/null |
    awk -v v="$v" -v t="$t" '$1 == v && $2 == t && $4 == "spire" {found = 1} END {exit !found}'
}

# Task 5: teller reaches vault only through mutual authentication; intruder does not.
t5() {
  teller_rules_authenticated || return 1
  [[ "$(pod_code teller)" == 200 ]] || return 1
  [[ "$(pod_code intruder)" != 200 ]] || return 1
  auth_entry
}
