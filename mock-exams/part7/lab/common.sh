# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # variables come from the sourcing script and lab.env
# Shared helpers for the Part VII simulator. Sourced by the lab scripts.
# Question 6 changes the cluster's own CoreDNS configuration, so the first
# setup keeps a copy of the Corefile, and setup, reset, and teardown put it back.

STATE="${here}/.state"
CTX=p7-a
NAMESPACES=(p7-store p7-api p7-node p7-dns p7-gw p7-shop)
ORIG="${STATE}/Corefile.orig"

corefile() { kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null; }
save_corefile() {
  mkdir -p "$STATE"
  [[ -s "$ORIG" ]] || corefile > "$ORIG"
  [[ -s "$ORIG" ]] || die "could not read the Corefile from kube-system/coredns"
}
restore_corefile() {
  [[ -s "$ORIG" ]] || return 0
  if [[ "$(corefile)" != "$(cat "$ORIG")" ]]; then
    info "restoring the cluster's original Corefile"
    kubectl -n kube-system create configmap coredns --from-file=Corefile="$ORIG" \
      --dry-run=client -o yaml | kubectl replace -f - >/dev/null
    kubectl -n kube-system rollout restart deployment coredns >/dev/null
  fi
  kubectl -n kube-system rollout status deployment coredns --timeout=180s >/dev/null
}
# coredns_pods   "name ip" of every running CoreDNS Pod that is not shutting down
coredns_pods() {
  kubectl -n kube-system get pods -l k8s-app=kube-dns -o json 2>/dev/null | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    if not p["metadata"].get("deletionTimestamp") and p["status"].get("phase") == "Running":
        print(p["metadata"]["name"], p["status"].get("podIP", ""))'
}
remove_cluster_objects() {
  kubectl delete ciliumloadbalancerippools.cilium.io p7-pool p7-gw-pool --ignore-not-found >/dev/null
  kubectl delete ciliuml2announcementpolicies.cilium.io p7-l2 --ignore-not-found >/dev/null
}
