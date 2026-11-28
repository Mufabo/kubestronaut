#!/usr/bin/env bash
# Chapter 59 lab: a router outside the cluster that knows nothing about it yet.
#   ch59-router  FRR, AS 65000, at 172.18.59.254 on the kind network; it accepts
#                BGP sessions from AS 65010 (the nodes) and installs what it learns
#   ch59-client  a netshoot container at 172.18.59.251 that sends traffic for
#                10.244.0.0/16 (Pods) and 10.59.0.0/24 (Services) to the router
#   ch59-bgp     the Deployment web: two test servers on port 8080
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

cluster_require "$LAB_PROFILE"
# The profile turns on Cilium's BGP control plane; a cluster built before it
# did gets it here.
if [[ "$(kubectl -n kube-system get configmap cilium-config -o jsonpath='{.data.enable-bgp-control-plane}')" != true ]]; then
  info "turning on Cilium's BGP control plane"
  helm upgrade cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" --namespace kube-system \
    --reuse-values --set bgpControlPlane.enabled=true --wait --timeout 10m >/dev/null
  kubectl -n kube-system rollout restart daemonset/cilium deployment/cilium-operator >/dev/null
  kubectl -n kube-system rollout status daemonset/cilium --timeout=300s >/dev/null
  kubectl -n kube-system rollout status deployment/cilium-operator --timeout=300s >/dev/null
fi
remove_lab_objects
lab_teardown_ns "$LAB_NS"
lab_create_ns "$LAB_NS"
lab_course_reset "$LAB_ANSWERS" .

# The router: FRR with only bgpd (and zebra, which installs the learned routes).
conf="$(mktemp -d)"
trap 'rm -rf "$conf"' EXIT
cat > "${conf}/daemons" <<'EOF'
bgpd=yes
vtysh_enable=yes
zebra_options="  -A 127.0.0.1 -s 90000000"
bgpd_options="   -A 127.0.0.1"
EOF
cat > "${conf}/frr.conf" <<EOF
frr defaults traditional
hostname router
log stdout
!
router bgp 65000
 bgp router-id ${ROUTER_IP}
 no bgp ebgp-requires-policy
 neighbor CLUSTER peer-group
 neighbor CLUSTER remote-as 65010
 bgp listen range 172.18.0.0/16 peer-group CLUSTER
 !
 address-family ipv4 unicast
  maximum-paths 8
 exit-address-family
!
EOF
: > "${conf}/vtysh.conf"
docker create --name "$ROUTER" --label kubestronaut.io/lab=outside --network kind --ip "$ROUTER_IP" \
  --privileged --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.conf.all.send_redirects=0 \
  "$FRR_IMAGE" >/dev/null
docker cp "${conf}/." "${ROUTER}:/etc/frr/" >/dev/null
docker start "$ROUTER" >/dev/null
bgp_up() { [[ "$(router 'show bgp summary')" == *"No BGP neighbors"* || "$(router 'show bgp summary')" == *"Neighbor"* ]]; }
wait_for "the router's BGP daemon" 60 bgp_up

# The client: its routes for Pods and Services point at the router.
docker run -d --name "$CLIENT" --label kubestronaut.io/lab=outside --network kind --ip "$CLIENT_IP" \
  --cap-add NET_ADMIN "$NETSHOOT_IMAGE" sleep infinity >/dev/null
docker exec "$CLIENT" ip route add 10.244.0.0/16 via "$ROUTER_IP"
docker exec "$CLIENT" ip route add 10.59.0.0/24 via "$ROUTER_IP"

kubectl -n "$LAB_NS" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 2
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: web
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
YAML
kubectl -n "$LAB_NS" rollout status deployment/web --timeout=180s >/dev/null
info "Lab ready. The router: docker exec ${ROUTER} vtysh -c 'show bgp summary'"
info "The client: docker exec ${CLIENT} curl ...  (it routes 10.244.0.0/16 and 10.59.0.0/24 via ${ROUTER_IP})"
