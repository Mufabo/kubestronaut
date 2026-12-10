# shellcheck shell=bash
# Shared helpers for the Chapter 62 lab scripts (sourced after tools/lib.sh and lab.env).
# Every kubectl call names its context, so the scripts work whichever of the
# two contexts is current.
C1="kind-${CLUSTER_NAME}"
C2="kind-${CLUSTER2_NAME}"
k1() { kubectl --context "$C1" "$@"; }
k2() { kubectl --context "$C2" "$@"; }
kc() { local c=$1; shift; kubectl --context "$c" "$@"; }

require_clusters() {
  require_cmd cilium
  require_lab_cluster
  require_cluster2
}

# remote_ready <context>   every Cilium agent of the cluster reports 1/1 remote clusters ready
remote_ready() {
  local pod out
  for pod in $(kc "$1" -n kube-system get pods -l k8s-app=cilium -o name 2>/dev/null); do
    out="$(kc "$1" -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg status 2>/dev/null)"
    grep -q '^ClusterMesh:[[:space:]]*1/1 remote clusters ready' <<<"$out" || return 1
  done
}

# no_remote <context>   no Cilium agent of the cluster has a remote cluster configured
no_remote() {
  local pod out
  for pod in $(kc "$1" -n kube-system get pods -l k8s-app=cilium -o name 2>/dev/null); do
    out="$(kc "$1" -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg status 2>/dev/null)"
    grep -q '^ClusterMesh:[[:space:]]*0/0 remote clusters ready' <<<"$out" || return 1
  done
}

# configured <context>   the cluster's Cilium configuration names the other cluster
configured() {
  local keys
  keys="$(kc "$1" -n kube-system get secret cilium-clustermesh -o jsonpath='{.data}' 2>/dev/null)"
  [[ "$keys" == *"\"${CLUSTER_NAME}\""* || "$keys" == *"\"${CLUSTER2_NAME}\""* ]]
}

disconnect_mesh() {
  if configured "$C1" || configured "$C2"; then
    info "disconnecting the clusters (cilium clustermesh disconnect)"
    cilium clustermesh disconnect --context "$C1" --destination-context "$C2" >/dev/null
  fi
  wait_for "the Cilium agents of ${CLUSTER_NAME} to drop the remote cluster" 180 no_remote "$C1"
  wait_for "the Cilium agents of ${CLUSTER2_NAME} to drop the remote cluster" 180 no_remote "$C2"
}

# seen <context> <namespace> <url> <requests>   the Deployments that answered, one per line
seen() {
  local i
  for ((i = 0; i < $4; i++)); do
    kc "$1" -n "$2" exec deploy/client -c main -- curl -s -m 3 "$3" 2>/dev/null; echo
  done | sed -n 's/^\(.*\)-[a-z0-9]\{1,10\}-[a-z0-9]\{5\}$/\1/p' | sort -u
}
