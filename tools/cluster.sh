#!/usr/bin/env bash
# Manage the Tier 1 kind cluster and its profiles (envs/kind/profiles/).
#   cluster.sh [up] [<profile>]   make sure the cluster runs <profile> (default:
#                                 calico, the cluster of Parts I to IV); reuses a
#                                 healthy cluster of that profile, otherwise
#                                 (re)creates it
#   cluster.sh fresh <profile>    always delete and recreate the cluster
#   cluster.sh down               delete the cluster
#   cluster.sh status             print the cluster's profile and node states
#   cluster.sh pause|resume       stop the node containers (frees RAM), or start
#                                 them again and wait for the nodes
#
# A profile is a folder with a kind config (cluster.yaml) and an optional
# install.sh that adds the CNI and other components. A profile with a second
# config (cluster2.yaml, the `multi` profile) has a second cluster,
# ${CLUSTER2_NAME}, created next to the first and deleted with it; install.sh
# then sets up both. When a cluster is ready, the ConfigMap
# kube-system/kbook-lab-marker records its name and the profile; lab scripts
# refuse to touch a cluster without it (tools/lib.sh). A marker without a
# profile (written before profiles existed) means calico.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/lib.sh"
require_cmd docker kind kubectl

action="${1:-up}"
profile="${2:-${LAB_PROFILE:-$LAB_DEFAULT_PROFILE}}"
ctx="kind-${CLUSTER_NAME}"
ctx2="kind-${CLUSTER2_NAME}"
profiles_dir="${BOOK_ROOT}/envs/kind/profiles"

exists() { [[ " $(kind get clusters 2>/dev/null | xargs) " == *" $1 "* ]]; }
cluster_exists() { exists "$CLUSTER_NAME"; }
has_second() { [[ -f "${profiles_dir}/${profile}/cluster2.yaml" ]]; }
# marker_field <field> [<context>]
marker_field() {
  kubectl --context "${2:-$ctx}" -n kube-system get configmap "$LAB_MARKER_NAME" \
    -o jsonpath="{.data.$1}" 2>/dev/null || true
}
running_version() {
  kubectl --context "$ctx" get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}' 2>/dev/null || true
}

available() { local d out=(); for d in "${profiles_dir}"/*/; do d="${d%/}"; out+=("${d##*/}"); done; echo "${out[*]}"; }

check_profile() {
  [[ -n "$profile" ]] || die "no profile given. Available: $(available)"
  [[ -f "${profiles_dir}/${profile}/cluster.yaml" ]] ||
    die "unknown profile '${profile}'. Available: $(available)"
}

delete() {
  if cluster_exists; then
    info "deleting kind cluster ${CLUSTER_NAME}"
    kind delete cluster --name "$CLUSTER_NAME" >/dev/null 2>&1
  fi
  # The second cluster of the `multi` profile goes with the first, but only if
  # it is marked as ours.
  if exists "$CLUSTER2_NAME"; then
    if [[ "$(marker_field cluster "$ctx2")" == "$CLUSTER2_NAME" ]]; then
      info "deleting kind cluster ${CLUSTER2_NAME}"
      kind delete cluster --name "$CLUSTER2_NAME" >/dev/null 2>&1
    else
      warn "a kind cluster named ${CLUSTER2_NAME} exists but is not marked as this book's; it is left alone"
    fi
  fi
}

# write_marker <context> <cluster name> <profile>
write_marker() {
  kubectl --context "$1" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${LAB_MARKER_NAME}
  namespace: kube-system
  labels:
    kubestronaut.io/environment: lab
data:
  cluster: ${2}
  profile: ${3}
YAML
}

# The most common failure: every kind node runs systemd, which needs inotify
# instances, and Linux allows only 128 per user by default. With another kind
# cluster (or an IDE) running, the new nodes die with "Too many open files".
create_failed() {
  local name=$1 config=$2 limit
  limit="$(cat /proc/sys/fs/inotify/max_user_instances 2>/dev/null || echo 0)"
  if ((limit < 512)); then
    die "kind could not create the cluster. Your inotify limit is ${limit} instances (fs.inotify.max_user_instances); kind needs about 512 when more than one cluster runs. Raise it, then try again:
    sudo sysctl fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288
  (To keep it after a reboot: put both settings in /etc/sysctl.d/99-kind.conf.)"
  fi
  die "kind could not create the cluster. Run it by hand to see why: kind create cluster --name ${name} --config envs/kind/profiles/${profile}/${config} --retain, then docker logs ${name}-control-plane"
}

# create_one <cluster name> <kind config file>
create_one() {
  local name=$1 config=$2
  info "creating kind cluster ${name} with profile '${profile}' (${KIND_NODE_IMAGE}); this takes a minute or two"
  kind create cluster --name "$name" --image "$KIND_NODE_IMAGE" \
    --config "${profiles_dir}/${profile}/${config}" --wait 0s >/dev/null 2>&1 || create_failed "$name" "$config"
  wait_for "the API server of ${name}" 120 kubectl --context "kind-${name}" get --raw=/readyz
  # Mark the cluster at once, with the profile still "installing:<name>", so a
  # cluster whose install failed is still recognized (and rebuilt) as ours.
  write_marker "kind-${name}" "$name" "installing:${profile}"
}

create() {
  create_one "$CLUSTER_NAME" cluster.yaml
  has_second && create_one "$CLUSTER2_NAME" cluster2.yaml
  kubectl config use-context "$ctx" >/dev/null
  if [[ -f "${profiles_dir}/${profile}/install.sh" ]]; then
    bash "${profiles_dir}/${profile}/install.sh"
  fi
  write_marker "$ctx" "$CLUSTER_NAME" "$profile"
  has_second && write_marker "$ctx2" "$CLUSTER2_NAME" "$profile"
  kubectl config use-context "$ctx" >/dev/null
  if has_second; then
    info "clusters ${CLUSTER_NAME} and ${CLUSTER2_NAME} are ready (profile '${profile}', contexts ${ctx} and ${ctx2})"
  else
    info "cluster ${CLUSTER_NAME} is ready (profile '${profile}', context ${ctx})"
  fi
}

# second_ok   the profile's second cluster (if it has one) runs and is marked
second_ok() {
  has_second || return 0
  exists "$CLUSTER2_NAME" && kubectl --context "$ctx2" get --raw=/readyz >/dev/null 2>&1 &&
    [[ "$(marker_field profile "$ctx2")" == "$profile" ]]
}

# node_containers <cluster name> [-a]   the cluster's node containers (running, or all)
node_containers() {
  local all=()
  [[ "${2:-}" == -a ]] && all=(-a)
  docker ps "${all[@]}" -q --filter "label=io.x-k8s.kind.cluster=$1"
}

case "$action" in
  up)
    check_profile
    if cluster_exists; then
      kubectl --context "$ctx" get --raw=/readyz >/dev/null 2>&1 ||
        die "the kind cluster ${CLUSTER_NAME} exists but its API server does not answer (after a reboot its node containers may be stopped). Start them with: make cluster-resume, or rebuild it with: make cluster-delete"
      have="$(marker_field profile)" version="$(running_version)"
      if [[ -z "$have" && "$(marker_field cluster)" == "$CLUSTER_NAME" ]]; then
        have="$LAB_DEFAULT_PROFILE"   # marked before profiles existed
        [[ "$profile" == "$have" && "$version" == "$K8S_VERSION" ]] && write_marker "$ctx" "$CLUSTER_NAME" "$have"
      fi
      if [[ "$have" == "$profile" && "$version" == "$K8S_VERSION" ]] && second_ok; then
        kubectl config use-context "$ctx" >/dev/null
        info "cluster ${CLUSTER_NAME} already runs profile '${profile}'"
        exit 0
      fi
      if [[ "$(marker_field cluster)" != "$CLUSTER_NAME" ]]; then
        die "a kind cluster named ${CLUSTER_NAME} exists but is not marked as this book's lab cluster; delete it yourself if it is disposable: kind delete cluster --name ${CLUSTER_NAME}"
      fi
      if [[ "$version" != "$K8S_VERSION" ]]; then
        info "cluster ${CLUSTER_NAME} runs Kubernetes ${version:-unknown}, but versions.env pins ${K8S_VERSION}, so it is recreated"
      elif [[ "$have" == "$profile" ]]; then
        info "the second cluster ${CLUSTER2_NAME} of profile '${profile}' is missing or not ready, so both are recreated"
      else
        info "cluster ${CLUSTER_NAME} runs profile '${have:-unknown}'; '${profile}' was asked for, so it is recreated"
      fi
    fi
    delete
    create
    ;;
  fresh)
    check_profile
    delete
    create
    ;;
  down|delete)
    delete
    ;;
  status)
    if ! cluster_exists; then echo "cluster ${CLUSTER_NAME}: not created (make cluster PROFILE=<name>)"; exit 0; fi
    echo "cluster ${CLUSTER_NAME}: profile '$(marker_field profile)', Kubernetes $(running_version), context ${ctx}"
    kubectl --context "$ctx" get nodes -o wide
    if exists "$CLUSTER2_NAME"; then
      echo "cluster ${CLUSTER2_NAME}: profile '$(marker_field profile "$ctx2")', context ${ctx2}"
      kubectl --context "$ctx2" get nodes -o wide
    fi
    ;;
  pause)
    for name in "$CLUSTER_NAME" "$CLUSTER2_NAME"; do
      ids="$(node_containers "$name")"
      if [[ -n "$ids" ]]; then
        # shellcheck disable=SC2086  # one argument per container id
        docker stop $ids >/dev/null && info "kind cluster ${name} paused; make cluster-resume starts it again"
      elif [[ "$name" == "$CLUSTER_NAME" ]]; then
        info "kind cluster ${name} is not running"
      fi
    done
    ;;
  resume)
    [[ -n "$(node_containers "$CLUSTER_NAME" -a)" ]] || die "no kind cluster ${CLUSTER_NAME}; run: make cluster"
    for name in "$CLUSTER_NAME" "$CLUSTER2_NAME"; do
      ids="$(node_containers "$name" -a)"
      [[ -n "$ids" ]] || continue
      # shellcheck disable=SC2086  # one argument per container id
      docker start $ids >/dev/null
      wait_for "the API server of ${name}" 180 kubectl --context "kind-${name}" get nodes
      kubectl --context "kind-${name}" wait --for=condition=Ready node --all --timeout=180s
    done
    ;;
  *)
    die "usage: cluster.sh [up|fresh] [<profile>] | down | status | pause | resume"
    ;;
esac
