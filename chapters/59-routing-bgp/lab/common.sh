# shellcheck shell=bash
# shellcheck disable=SC2034  # variables are used by the sourcing scripts
# Shared by the Chapter 59 lab scripts.
ROUTER=ch59-router
ROUTER_IP=172.18.59.254
CLIENT=ch59-client
CLIENT_IP=172.18.59.251

# remove_lab_objects   everything outside the namespace that the lab or the reader creates
remove_lab_objects() {
  docker rm -f "$ROUTER" "$CLIENT" >/dev/null 2>&1 || true
  kubectl delete ciliumbgpclusterconfigs.cilium.io ch59 --ignore-not-found >/dev/null
  kubectl delete ciliumbgppeerconfigs.cilium.io ch59 --ignore-not-found >/dev/null
  kubectl delete ciliumbgpadvertisements.cilium.io -l advertise=ch59 --ignore-not-found >/dev/null
  kubectl delete ciliumloadbalancerippools.cilium.io ch59-bgp-pool ch59-l2-pool --ignore-not-found >/dev/null
  kubectl delete ciliuml2announcementpolicies.cilium.io ch59-l2 --ignore-not-found >/dev/null
}
router() { docker exec "$ROUTER" vtysh -c "$1" 2>/dev/null; }
