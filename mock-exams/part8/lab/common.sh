# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # variables come from the sourcing script and lab.env
# Shared helpers for the Part VIII simulator. Sourced by the lab scripts.
# Outside the cluster: an FRR router, a client behind it, and a bank server,
# all on the kind network. In the cluster: an extra address on kbook-worker2,
# and Istio with the Gateway API Inference Extension, installed if missing
# (and removed at teardown only if this exam installed it).

STATE="${here}/.state"
CTX=p8-a
NAMESPACES=(p8-edge p8-lan p8-pay p8-mesh p8-llm)
ROUTER=p8-router
ROUTER_IP=172.18.80.254
CLIENT=p8-client
CLIENT_IP=172.18.80.251
BANK=p8-bank
BANK_IP=172.18.80.100
GW_NODE="${CLUSTER_NAME}-worker2"
EGRESS_IP=172.18.80.50
LLM_GW="http://llm-gw-istio"   # from the client in p8-llm
GWAPI_URL="https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
GAIE_URL="https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/${GAIE_VERSION}/manifests.yaml"

router() { docker exec "$ROUTER" vtysh -c "$1" 2>/dev/null; }

# remove_cluster_objects   everything outside the namespaces that the exam or the candidate creates
remove_cluster_objects() {
  local n
  docker rm -f "$ROUTER" "$CLIENT" "$BANK" >/dev/null 2>&1 || true
  kubectl delete ciliumbgpclusterconfigs.cilium.io p8 --ignore-not-found >/dev/null
  kubectl delete ciliumbgppeerconfigs.cilium.io p8 --ignore-not-found >/dev/null
  kubectl delete ciliumbgpadvertisements.cilium.io -l advertise=p8 --ignore-not-found >/dev/null
  kubectl delete ciliumloadbalancerippools.cilium.io p8-bgp-pool p8-l2-pool --ignore-not-found >/dev/null
  kubectl delete ciliuml2announcementpolicies.cilium.io p8-l2 --ignore-not-found >/dev/null
  kubectl delete ciliumegressgatewaypolicies.cilium.io payments-egress --ignore-not-found >/dev/null
  for n in $(kind_nodes); do kubectl label node "$n" p8-bgp- egress-gateway- >/dev/null 2>&1 || true; done
  node_exec "$GW_NODE" ip address del "${EGRESS_IP}/16" dev eth0 2>/dev/null || true
}

istiod_flag() {
  [[ "$(kubectl -n istio-system get deployment istiod -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="ENABLE_GATEWAY_API_INFERENCE_EXTENSION")].value}' 2>/dev/null)" == true ]]
}
install_stack() {
  require_cmd istioctl
  [[ "$(istioctl version --remote=false 2>/dev/null)" == *"${ISTIO_VERSION}"* ]] ||
    die "this exam needs istioctl ${ISTIO_VERSION} (versions.env); Chapter 36 shows how to install it"
  mkdir -p "$STATE"
  if ! kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
    info "installing the Gateway API ${GATEWAY_API_VERSION} CRDs"
    kubectl apply --server-side -f "$GWAPI_URL" >/dev/null
    touch "${STATE}/gateway-api-installed"
  fi
  if ! kubectl get crd inferencepools.inference.networking.k8s.io >/dev/null 2>&1; then
    info "installing the Gateway API Inference Extension ${GAIE_VERSION} CRDs"
    kubectl apply --server-side -f "$GAIE_URL" >/dev/null
    touch "${STATE}/gaie-installed"
  fi
  if kubectl -n istio-system get deployment istiod >/dev/null 2>&1; then
    istiod_flag || die "Istio is installed without the Inference Extension; remove it first (istioctl uninstall --purge)"
  else
    info "installing Istio ${ISTIO_VERSION} (minimal profile, with the Inference Extension)"
    istioctl install -y --set profile=minimal \
      --set values.pilot.env.SUPPORT_GATEWAY_API_INFERENCE_EXTENSION=true \
      --set values.pilot.env.ENABLE_GATEWAY_API_INFERENCE_EXTENSION=true \
      --set values.pilot.resources.requests.cpu=50m --set values.pilot.resources.requests.memory=128Mi \
      --set values.global.proxy.resources.requests.cpu=10m --set values.global.proxy.resources.requests.memory=32Mi \
      >/dev/null 2>&1 || die "istioctl install failed; run it by hand to see why"
    touch "${STATE}/istio-installed"
  fi
  kubectl -n istio-system rollout status deployment/istiod --timeout=300s >/dev/null
}
remove_stack() {
  if [[ -f "${STATE}/istio-installed" ]]; then
    info "removing Istio"
    istioctl uninstall --purge -y >/dev/null 2>&1 || true
    remove_istio_gatewayclasses
    lab_teardown_ns istio-system
    rm -f "${STATE}/istio-installed"
  fi
  if [[ -f "${STATE}/gaie-installed" ]]; then
    info "removing the Inference Extension CRDs this exam installed"
    kubectl delete -f "$GAIE_URL" --ignore-not-found >/dev/null 2>&1 || true
    rm -f "${STATE}/gaie-installed"
  fi
  if [[ -f "${STATE}/gateway-api-installed" ]]; then
    info "removing the Gateway API CRDs this exam installed"
    kubectl delete -f "$GWAPI_URL" --ignore-not-found >/dev/null 2>&1 || true
    rm -f "${STATE}/gateway-api-installed"
  fi
}

# llm_ask [curl options...]   a completion through llm-gw from p8-llm's client:
# prints the answering Pod (x-inference-pod, or -), whether the picker handled
# it (picked or -), and the HTTP status
llm_ask() {
  kubectl --context "kind-${CLUSTER_NAME}" -n p8-llm exec deploy/client -c main -- curl -s -m "${MAXTIME:-10}" -o /dev/null -D - \
    -w 'status %{http_code}\n' "$@" "${LLM_GW}/v1/completions" -H 'Content-Type: application/json' \
    -d "{\"model\": \"kbook/chat-8b\", \"prompt\": \"${PROMPT:-Hello}\", \"max_tokens\": ${TOKENS:-2}, \"ignore_eos\": true}" 2>/dev/null |
    tr -d '\r' | awk '/^x-inference-pod:/ {p=$2} /^x-went-into-resp-headers:/ {e="picked"} /^status / {s=$2} END {print (p ? p : "-"), (e ? e : "-"), s}'
}
