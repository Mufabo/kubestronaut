#!/usr/bin/env bash
# Install the components of the `multi` profile on both of its clusters. Called
# by tools/cluster.sh once both kind clusters exist (kind-${CLUSTER_NAME} and
# kind-${CLUSTER2_NAME}).
#
# Each cluster gets Cilium without kube-proxy, its own cluster name and ID
# (ClusterMesh needs both to be unique), the ClusterMesh API server on a
# NodePort, and Cilium's MCS-API support (the ServiceExport and ServiceImport
# CRDs, and CoreDNS answering for clusterset.local). Both use one certificate
# authority, made here, so their ClusterMesh certificates trust each other.
# The clusters are NOT connected: that is the first task of Chapter 62.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../../tools/lib.sh"
require_cmd helm openssl

ca="$(mktemp -d)"
trap 'rm -rf "$ca"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=Cilium CA" \
  -keyout "${ca}/ca.key" -out "${ca}/ca.crt" 2>/dev/null

common=(
  --set kubeProxyReplacement=true
  --set ipam.mode=kubernetes
  --set routingMode=tunnel --set tunnelProtocol=vxlan
  --set operator.replicas=1
  --set hubble.enabled=true --set hubble.relay.enabled=false
  # No layer 7 features here, so no Envoy: it saves memory on four nodes.
  --set l7Proxy=false --set envoy.enabled=false
  --set clustermesh.useAPIServer=true
  --set clustermesh.apiserver.service.type=NodePort
  # The mesh configuration starts empty (connecting fills it). The API server
  # cannot start without it: its etcd users come from the ConfigMap it renders.
  --set clustermesh.config.enabled=true
  --set clustermesh.mcsapi.enabled=true
  --set clustermesh.mcsapi.corednsAutoConfigure.enabled=true
  --set tls.ca.cert="$(base64 -w0 "${ca}/ca.crt")"
  --set tls.ca.key="$(base64 -w0 "${ca}/ca.key")"
  --set k8sClientRateLimit.qps=10 --set k8sClientRateLimit.burst=20
  # Tags instead of digests, so the images copied in by kind_preload match.
  --set image.useDigest=false --set operator.image.useDigest=false
  --set clustermesh.apiserver.image.useDigest=false
)
chart=(cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" --namespace kube-system)

# coredns_has_clusterset <context>: the chart's hook Job has edited the Corefile.
coredns_has_clusterset() {
  local corefile
  corefile="$(kubectl --context "$1" -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null)" || return 1
  grep -q 'multicluster clusterset.local' <<<"$corefile"
}

# install_cilium <cluster name> <cluster ID>
install_cilium() {
  local name=$1 id=$2 ctx="kind-$1" images
  local values=("${common[@]}" --set cluster.name="$name" --set cluster.id="$id"
    --set k8sServiceHost="${name}-control-plane" --set k8sServicePort=6443)
  info "copying images into the nodes of ${name}"
  mapfile -t images < <(helm template cilium "${chart[@]}" "${values[@]}" | sed -n 's/^ *image: "\(.*\)"$/\1/p' | sort -u)
  CLUSTER_NAME="$name" kind_preload "$NETSHOOT_IMAGE" "$AGNHOST_IMAGE" "${images[@]}"
  info "installing Cilium ${CILIUM_VERSION} in ${name} (cluster ID ${id}), with the ClusterMesh API server"
  helm upgrade --install --kube-context "$ctx" cilium "${chart[@]}" "${values[@]}" --wait --timeout 10m >/dev/null
  kubectl --context "$ctx" -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
  kubectl --context "$ctx" -n kube-system rollout status deployment/clustermesh-apiserver --timeout=300s >/dev/null
  kubectl --context "$ctx" wait --for=condition=Ready nodes --all --timeout=300s >/dev/null
  kubectl --context "$ctx" -n kube-system rollout status deployment/coredns --timeout=300s >/dev/null
  # The chart configures CoreDNS for clusterset.local with a Job that runs as a
  # hook after every Helm upgrade. Once is enough, and `cilium clustermesh
  # connect` is a Helm upgrade too: on a busy machine it gives up before that
  # Job ends. CoreDNS keeps its configuration when the hook is switched off.
  wait_for "CoreDNS of ${name} to be configured for clusterset.local" 300 coredns_has_clusterset "$ctx"
  helm upgrade --kube-context "$ctx" cilium "${chart[@]}" --reuse-values \
    --set clustermesh.mcsapi.corednsAutoConfigure.enabled=false --wait --timeout 10m >/dev/null
  kubectl --context "$ctx" -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
}

install_cilium "$CLUSTER_NAME" 1
install_cilium "$CLUSTER2_NAME" 2
info "both clusters run Cilium with the ClusterMesh API server; they are not connected yet"
