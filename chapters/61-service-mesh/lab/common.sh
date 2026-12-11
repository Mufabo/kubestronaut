# shellcheck shell=bash
# shellcheck disable=SC2154  # here comes from the sourcing script
# Shared by the Chapter 61 lab scripts: Istio (ambient profile, which also
# serves sidecars) and the Gateway API CRDs that waypoints need. The lab
# installs what is missing and removes what it installed.

GWAPI_MARK="${here}/.state/gateway-api-installed"
GWAPI_URL="https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"

install_mesh() {
  require_cmd istioctl
  [[ "$(istioctl version --remote=false 2>/dev/null)" == *"${ISTIO_VERSION}"* ]] ||
    die "this lab needs istioctl ${ISTIO_VERSION} (versions.env); Chapter 36 shows how to install it"
  mkdir -p "${here}/.state"
  if ! kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
    info "installing the Gateway API ${GATEWAY_API_VERSION} CRDs (for waypoints)"
    kubectl apply --server-side -f "$GWAPI_URL" >/dev/null
    touch "$GWAPI_MARK"
  fi
  if ! kubectl -n istio-system get daemonset ztunnel >/dev/null 2>&1; then
    info "installing Istio ${ISTIO_VERSION} (ambient profile; sidecars work too)"
    istioctl install -y --set profile=ambient \
      --set values.pilot.resources.requests.cpu=50m --set values.pilot.resources.requests.memory=128Mi \
      --set values.global.proxy.resources.requests.cpu=10m --set values.global.proxy.resources.requests.memory=32Mi \
      >/dev/null 2>&1 || die "istioctl install failed; run it by hand to see why"
  fi
  kubectl -n istio-system rollout status deployment/istiod --timeout=300s >/dev/null
  kubectl -n istio-system rollout status daemonset/ztunnel --timeout=300s >/dev/null
  kubectl -n istio-system rollout status daemonset/istio-cni-node --timeout=300s >/dev/null
}

remove_mesh() {
  if kubectl get namespace istio-system >/dev/null 2>&1; then
    info "removing Istio"
    istioctl uninstall --purge -y >/dev/null 2>&1 || true
    remove_istio_gatewayclasses
    lab_teardown_ns istio-system
  fi
  if [[ -f "$GWAPI_MARK" ]]; then
    info "removing the Gateway API CRDs this lab installed"
    kubectl delete -f "$GWAPI_URL" --ignore-not-found >/dev/null 2>&1 || true
    rm -f "$GWAPI_MARK"
  fi
}
