# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # names used by the sourcing scripts; here comes from them
# Shared by the Chapter 66 lab scripts.
#   ch66-enc: server (agnhost, port 8080) on kbook-worker2, client (netshoot) on
#     kbook-worker, node-server (agnhost on kbook-worker2's own network, port
#     9066), and sniffer (netshoot on kbook-worker's own network, may capture).
#   ch66-bank: client, accounts, and ledger (Services on port 80), not in the
#     mesh yet; PeerAuthentication ledger (STRICT, but port 8080 DISABLE).
#   ch66-dev: outsider (netshoot), never in the mesh.

ENC=ch66-enc BANK=ch66-bank DEV=ch66-dev
NAMESPACES=("$ENC" "$BANK" "$DEV")
W1="${CLUSTER_NAME}-worker" W2="${CLUSTER_NAME}-worker2"
NODE_PORT=9066
CHART=(cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" --namespace kube-system)
ISTIO_MARK="${here}/.state/istio-installed"

node_ip() { kubectl get node "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'; }
cilium_cfg() { kubectl -n kube-system get configmap cilium-config -o jsonpath="{.data.$1}" 2>/dev/null; }

# ipsec_traces: IPsec is on, or was on: turning it off leaves an xfrm policy
# on every node that drops packets with WireGuard's mark.
ipsec_traces() {
  local n
  [[ "$(cilium_cfg enable-ipsec)" == true ]] && return 0
  kubectl -n kube-system get secret cilium-ipsec-keys >/dev/null 2>&1 && return 0
  for n in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
    [[ -n "$(node_exec "$n" ip xfrm policy 2>/dev/null)" ]] && return 0
  done
  return 1
}

encryption_on() {
  [[ "$(cilium_cfg enable-wireguard)" == true || "$(cilium_cfg encrypt-node)" == true ]] && return 0
  [[ "$(helm -n kube-system get values cilium -o json 2>/dev/null | python3 -c 'import json,sys; print(str((json.load(sys.stdin).get("encryption") or {}).get("enabled", False)).lower())' 2>/dev/null)" == true ]]
}

# encryption_off: Cilium as the profile installs it (no encryption), agents restarted.
encryption_off() {
  require_cmd helm
  info "turning Cilium's encryption off (Helm upgrade, then the agents restart)"
  helm upgrade cilium "${CHART[@]}" --reuse-values --set encryption.enabled=false \
    --set encryption.nodeEncryption=false --set encryption.strictMode.egress.enabled=false \
    --set encryption.strictMode.ingress.enabled=false --wait --timeout 10m >/dev/null
  kubectl -n kube-system rollout restart daemonset/cilium >/dev/null
  kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
}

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

# wire <iface> <ns>/<pod or deploy/name> <url> [file]: capture on kbook-worker's
# <iface> (traffic with kbook-worker2, health checks left out) while one request
# runs. Sets WIRE_OK (the request got an answer), WIRE_WG (WireGuard packets),
# and WIRE_SEEN (lines where the request's text is readable). With [file],
# tcpdump writes only headers to it, for the reader's evidence.
wire() {
  local iface=$1 from=$2 url=$3 file=${4:-} peer cap err pid mode=(-A)
  peer="$(node_ip "$W2")"
  cap="$(mktemp)" err="$(mktemp)"
  [[ -n "$file" ]] && mode=()
  kubectl -n "$ENC" exec sniffer -- timeout 8 tcpdump -i "$iface" -nn -p -l --immediate-mode "${mode[@]}" \
    "host ${peer} and not port 4240" >"$cap" 2>"$err" &
  pid=$!
  wait_for "tcpdump to listen" 15 grep -q 'listening on' "$err"
  WIRE_OK=0
  kubectl -n "${from%%/*}" exec "${from#*/}" -- curl -s -o /dev/null --max-time 3 "$url" >/dev/null 2>&1 && WIRE_OK=1
  wait "$pid" || true
  # grep -c exits 1 when it counts nothing; that is a result here, not an error.
  WIRE_WG="$(grep -a -c -E '\.51871 > [0-9.]+\.51871: UDP' "$cap" || true)"
  WIRE_SEEN="$(grep -a -c 'ch66-marker' "$cap" || true)"
  [[ -n "$file" ]] && cp "$cap" "$file"
  rm -f "$cap" "$err"
}

# encrypted <ns>/<pod> <url>: the request was answered, crossed inside WireGuard,
# and its text could not be read on the wire.
encrypted() {
  wire eth0 "$1" "$2"
  ((WIRE_OK == 1 && WIRE_WG > 0 && WIRE_SEEN == 0))
}

server_url() { echo "http://$(kubectl -n "$ENC" get pod server -o jsonpath='{.status.podIP}'):8080/echo?msg=ch66-marker-$RANDOM"; }
node_url() { echo "http://$(node_ip "$W2"):${NODE_PORT}/echo?msg=ch66-marker-$RANDOM"; }

all_agents_wireguard() {
  local p n=0
  for p in $(kubectl -n kube-system get pods -l k8s-app=cilium -o name); do
    [[ "$(kubectl -n kube-system exec "$p" -c cilium-agent -- cilium-dbg encrypt status 2>/dev/null | head -1)" == *Wireguard* ]] || return 1
    n=$((n + 1))
  done
  ((n == 3))
}

# in_mesh <app>: every Pod of the Deployment runs Istio's sidecar.
in_mesh() {
  kubectl -n "$BANK" get pods -l app="$1" -o json 2>/dev/null | python3 -c '
import json, sys
pods = [p for p in json.load(sys.stdin)["items"] if not p["metadata"].get("deletionTimestamp")]
assert pods
for p in pods:
    names = [c["name"] for c in p["spec"].get("containers", []) + p["spec"].get("initContainers", [])]
    assert "istio-proxy" in names' 2>/dev/null
}
# client_identity <service>: the client in ch66-bank gets an answer, and the
# server saw the client's SPIFFE identity (X-Forwarded-Client-Cert).
client_identity() {
  local out
  out="$(kubectl -n "$BANK" exec deploy/client -c client -- curl -s --max-time 3 "http://$1.${BANK}/header?key=X-Forwarded-Client-Cert" 2>/dev/null)"
  [[ "$out" == *"URI=spiffe://cluster.local/ns/${BANK}/sa/default"* ]]
}
outsider_answered() { kubectl -n "$DEV" exec deploy/outsider -- curl -s -o /dev/null --max-time 3 "http://$1.${BANK}/hostname" >/dev/null 2>&1; }

t1() { all_agents_wireguard && encrypted "${ENC}/client" "$(server_url)"; }
t2() { encrypted "${ENC}/sniffer" "$(node_url)"; }
t3() {
  local a b key
  a="$(node_ip "$W1")" b="$(node_ip "$W2")"
  grep -q -E "IP (${a//./\\.}\.51871 > ${b//./\\.}|${b//./\\.}\.51871 > ${a//./\\.})\.51871: UDP" "${LAB_ANSWERS}/wire.txt" 2>/dev/null || return 1
  key="$(kubectl get ciliumnode "$W2" -o jsonpath='{.metadata.annotations.network\.cilium\.io/wg-pub-key}' 2>/dev/null)"
  [[ -n "$key" && "$(tr -d '[:space:]' <"${LAB_ANSWERS}/peer-key" 2>/dev/null)" == "$key" ]]
}
t4() { in_mesh client && in_mesh accounts && in_mesh ledger && client_identity accounts && ! outsider_answered accounts; }
t5() { in_mesh ledger && client_identity ledger && ! outsider_answered ledger; }
