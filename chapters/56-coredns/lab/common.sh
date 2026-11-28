# shellcheck shell=bash
# shellcheck disable=SC2154  # here comes from the sourcing script
# Shared by the Chapter 56 lab scripts. The lab changes the cluster's own
# CoreDNS configuration (kube-system/coredns), so the first setup keeps a copy
# of the Corefile in lab/.state, and setup, reset, and teardown put it back.

ORIG="${here}/.state/Corefile.orig"

corefile() { kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null; }

save_corefile() {
  mkdir -p "${here}/.state"
  if [[ ! -s "$ORIG" ]]; then
    corefile > "$ORIG"
    [[ -s "$ORIG" ]] || die "could not read the Corefile from kube-system/coredns"
  fi
}

# restore_corefile   put the saved Corefile back, and restart CoreDNS if it changed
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

# coredns_pods   "name ip" of every CoreDNS Pod that runs and is not shutting down
coredns_pods() {
  kubectl -n kube-system get pods -l k8s-app=kube-dns -o json 2>/dev/null | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    if not p["metadata"].get("deletionTimestamp") and p["status"].get("phase") == "Running":
        print(p["metadata"]["name"], p["status"].get("podIP", ""))'
}
