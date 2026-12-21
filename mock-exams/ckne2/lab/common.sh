# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154  # variables come from the sourcing script and lab.env
# Shared helpers and checks for the second CKNE simulator. Sourced by the lab scripts.
# Two clusters of the `multi` profile, connected with ClusterMesh:
#   kbook   (context ckne2-a)  Istio (sidecars, the Gateway class istio, the
#           Inference Extension), Multus, and Cilium's socket load balancing
#           only in the nodes' own namespace (sidecars need the Service address)
#   kbook2  (context ckne2-b)  Cilium as the profile installs it (socket load
#           balancing in every Pod)
# In kbook:
#   c2-core     probe (no sidecar, the client of most questions), echo, the ConfigMap ticket
#   c2-plant    meter on the secondary network meters
#   c2-edge     the Gateway front;  c2-web  site and api;  c2-archive  archive (HTTPS only)
#   c2-shop     stock-kbook (global Service stock)
#   c2-llm      the Gateway llm-gw, the model servers chat and chat-v2, their pickers
#   c2-clinic   records, doctor, nurse (sidecars);  c2-audit  auditor (sidecar)
#   c2-vault    vault, reporter, stranger
#   c2-pay      ledger (ports 8080 and 9090) and teller (sidecars)
#   c2-quotes   web, quotes, news, rates, loadgen (sidecars);  c2-obs  Jaeger
#   c2-fx       fx and three desks (sidecars)
# In kbook2:
#   c2-core     probe, echo
#   c2-store    store (ports 8080 and 9090), uploader
#   c2-quorum   the StatefulSet quorum
#   c2-legacy   db and cache
#   c2-shop     stock-kbook2;  c2-data  reports
#   c2-vault    reporter, stranger;  c2-ops  backup, cron, sync

STATE="${here}/.state"
CTX_A=ckne2-a
CTX_B=ckne2-b
C1="kind-${CLUSTER_NAME}"
C2="kind-${CLUSTER2_NAME}"
N1="$CLUSTER_NAME"
N2="$CLUSTER2_NAME"
CORE=c2-core PLANT=c2-plant STORE=c2-store QUORUM=c2-quorum EDGE=c2-edge WEB=c2-web LEGACY=c2-legacy
SHOP=c2-shop DATA=c2-data LLM=c2-llm CLINIC=c2-clinic AUDIT=c2-audit VAULT=c2-vault OPS=c2-ops PAY=c2-pay
ARCHIVE=c2-archive QUOTES=c2-quotes FX=c2-fx OBS=c2-obs
NS1=("$CORE" "$PLANT" "$EDGE" "$WEB" "$ARCHIVE" "$SHOP" "$LLM" "$CLINIC" "$AUDIT" "$VAULT" "$PAY" "$QUOTES" "$FX" "$OBS")
NS2=("$CORE" "$STORE" "$QUORUM" "$LEGACY" "$SHOP" "$DATA" "$VAULT" "$OPS")
# Every namespace of the exam, in either cluster (Question 9 adds c2-data to kbook).
ALL_NS=("$CORE" "$PLANT" "$STORE" "$QUORUM" "$EDGE" "$WEB" "$LEGACY" "$SHOP" "$DATA" "$LLM" "$CLINIC" "$AUDIT"
  "$VAULT" "$OPS" "$PAY" "$ARCHIVE" "$QUOTES" "$FX" "$OBS")
MESH_NS=("$CLINIC" "$AUDIT" "$PAY" "$QUOTES" "$FX")
PROVIDER=c2-jaeger
GW="http://front-istio.${EDGE}"   # the Gateway front, from a Pod in kbook
LLM_GW="http://llm-gw-istio.${LLM}"   # the Gateway llm-gw, from a Pod in kbook
METERS_FIRST=192.168.80.10
METERS_LAST=192.168.80.19
COREFILE_ORIG="${STATE}/Corefile.orig"
CHART=(cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" --namespace kube-system)
GWAPI_URL="https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
GAIE_URL="https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/${GAIE_VERSION}/manifests.yaml"
MULTUS_URL="https://raw.githubusercontent.com/k8snetworkplumbingwg/multus-cni/${MULTUS_VERSION}/deployments/multus-daemonset-thick.yml"

k1() { kubectl --context "$C1" "$@"; }
k2() { kubectl --context "$C2" "$@"; }
kc() { local c=$1; shift; kubectl --context "$c" "$@"; }
# eventually <seconds> <command...>: like wait_for, but false instead of an exit
eventually() { (wait_for "it" "$@") >/dev/null 2>&1; }
# is_state <answer file> <state file>: the answer is what setup chose
is_state() {
  local want
  want="$(cat "${STATE}/$2" 2>/dev/null)"
  [[ -n "$want" ]] && answer_is "${COURSE}/$1" "$want"
}
# pick <word>...: one of them, at random
pick() { local a=("$@"); echo "${a[RANDOM % ${#a[@]}]}"; }
cilium_cfg() { kc "$1" -n kube-system get configmap cilium-config -o jsonpath="{.data.$2}" 2>/dev/null; }

require_clusters() {
  require_cmd helm cilium istioctl python3 openssl
  [[ "$(istioctl version --remote=false 2>/dev/null)" == *"${ISTIO_VERSION}"* ]] ||
    die "this exam needs istioctl ${ISTIO_VERSION} (versions.env); Chapter 36 shows how to install it"
  require_lab_cluster
  require_cluster2
}

# --- the clusters as the exam needs them ---------------------------------
# remote_ready <context>: every Cilium agent of the cluster reports its one remote cluster ready
remote_ready() {
  local pod out
  for pod in $(kc "$1" -n kube-system get pods -l k8s-app=cilium -o name 2>/dev/null); do
    out="$(kc "$1" -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg status 2>/dev/null)"
    grep -q '^ClusterMesh:[[:space:]]*1/1 remote clusters ready' <<<"$out" || return 1
  done
}
# cilium_exam: Cilium's settings for the exam. In both clusters the chart's
# hook Job that configures CoreDNS is switched off: it has done its work when
# the cluster was built, it runs again at every upgrade, and on a busy machine
# it outlasts the wait of `cilium clustermesh connect`. In kbook, Multus needs
# Cilium to leave other CNI configurations alone, and Istio's sidecars need
# socket load balancing only in the nodes' own namespace: with it in the Pods,
# a sidecar sees the address of a Pod where the application asked for a
# Service, and sends plain text past its own rules.
cilium_exam() {
  local hook restart=0
  hook="$(helm --kube-context "$C2" -n kube-system get values cilium -o json 2>/dev/null |
    python3 -c 'import json, sys; print(json.load(sys.stdin).get("clustermesh", {}).get("mcsapi", {}).get("corednsAutoConfigure", {}).get("enabled"))' 2>/dev/null)"
  if [[ "$hook" != False ]]; then
    helm upgrade --kube-context "$C2" cilium "${CHART[@]}" --reuse-values \
      --set clustermesh.mcsapi.corednsAutoConfigure.enabled=false --timeout 10m >/dev/null 2>&1 ||
      die "helm upgrade cilium failed in ${N2}; run it by hand to see why"
  fi
  if [[ "$(cilium_cfg "$C1" cni-exclusive)" != false || "$(cilium_cfg "$C1" bpf-lb-sock-hostns-only)" != true ]]; then
    info "setting Cilium in ${N1} for the exam: other CNI configurations stay, socket load balancing only for the nodes (Helm upgrade, then the agents restart)"
    helm upgrade --kube-context "$C1" cilium "${CHART[@]}" --reuse-values \
      --set clustermesh.mcsapi.corednsAutoConfigure.enabled=false \
      --set cni.exclusive=false --set socketLB.hostNamespaceOnly=true --timeout 10m >/dev/null 2>&1 ||
      die "helm upgrade cilium failed in ${N1}; run it by hand to see why"
    k1 -n kube-system rollout restart daemonset/cilium >/dev/null
    restart=1
  fi
  k1 -n kube-system rollout status daemonset/cilium --timeout=600s >/dev/null
  k2 -n kube-system rollout status daemonset/cilium --timeout=600s >/dev/null
  ((restart == 0)) || k1 wait --for=condition=Ready nodes --all --timeout=300s >/dev/null
}
connect_mesh() {
  local try
  remote_ready "$C1" && remote_ready "$C2" && return 0
  info "connecting the clusters (cilium clustermesh connect)"
  for try in 1 2 3; do
    cilium clustermesh connect --context "$C1" --destination-context "$C2" >/dev/null 2>&1 && break
    [[ "$try" != 3 ]] || die "cilium clustermesh connect failed; run it by hand to see why"
  done
  wait_for "the Cilium agents of ${N1} to see ${N2}" 600 remote_ready "$C1"
  wait_for "the Cilium agents of ${N2} to see ${N1}" 600 remote_ready "$C2"
}

multus_first() {
  local n
  for n in $(kind_nodes); do [[ "$(first_cni_conf "$n")" == 00-multus.conf ]] || return 1; done
}
install_multus() {
  if k1 -n kube-system get daemonset kube-multus-ds >/dev/null 2>&1 && multus_first; then return 0; fi
  install_cni_plugins "${here}/../../../chapters/51-multus/lab"
  info "installing Multus ${MULTUS_VERSION} in ${N1}"
  curl -fsSL "$MULTUS_URL" |
    sed "s|ghcr.io/k8snetworkplumbingwg/multus-cni:snapshot-thick|ghcr.io/k8snetworkplumbingwg/multus-cni:${MULTUS_VERSION}-thick|" |
    k1 apply -f - >/dev/null
  # The manifest limits the daemon to 50Mi and 100m CPU; under load it is
  # OOM-killed, and containerd stalls with it.
  k1 -n kube-system set resources daemonset/kube-multus-ds -c kube-multus \
    --requests=cpu=100m,memory=100Mi --limits=cpu=1,memory=512Mi >/dev/null
  k1 -n kube-system rollout status daemonset/kube-multus-ds --timeout=600s >/dev/null
  wait_for "Multus's configuration on every node of ${N1}" 300 multus_first
}

istio_ready() {
  [[ "$(k1 -n istio-system get configmap istio -o jsonpath='{.data.mesh}' 2>/dev/null)" == *"name: ${PROVIDER}"* ]] &&
    [[ "$(k1 -n istio-system get deployment istiod -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="ENABLE_GATEWAY_API_INFERENCE_EXTENSION")].value}' 2>/dev/null)" == true ]]
}
install_istio() {
  local conf
  k1 get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1 || {
    info "installing the Gateway API ${GATEWAY_API_VERSION} CRDs in ${N1}"
    k1 apply --server-side -f "$GWAPI_URL" >/dev/null
  }
  k1 get crd inferencepools.inference.networking.k8s.io >/dev/null 2>&1 || {
    info "installing the Gateway API Inference Extension ${GAIE_VERSION} CRDs in ${N1}"
    k1 apply --server-side -f "$GAIE_URL" >/dev/null
  }
  if ! istio_ready; then
    info "installing Istio ${ISTIO_VERSION} in ${N1} (minimal profile, the Inference Extension, the tracing provider ${PROVIDER})"
    conf="$(mktemp)"
    cat >"$conf" <<YAML
apiVersion: install.istio.io/v1alpha1
kind: IstioOperator
spec:
  profile: minimal
  meshConfig:
    enableTracing: true
    extensionProviders:
      - name: ${PROVIDER}
        opentelemetry:
          service: jaeger.${OBS}.svc.cluster.local
          port: 4317
  values:
    pilot:
      env:
        SUPPORT_GATEWAY_API_INFERENCE_EXTENSION: "true"
        ENABLE_GATEWAY_API_INFERENCE_EXTENSION: "true"
      resources: {requests: {cpu: 50m, memory: 128Mi}}
    global:
      proxy:
        resources: {requests: {cpu: 10m, memory: 32Mi}}
YAML
    istioctl install --context "$C1" -y -f "$conf" >/dev/null 2>&1 ||
      { rm -f "$conf"; die "istioctl install failed; run it by hand to see why"; }
    rm -f "$conf"
  fi
  k1 -n istio-system rollout status deployment/istiod --timeout=600s >/dev/null
  wait_for "istiod to accept Istio's resources" 300 istio_accepts
}
# istio_accepts: istiod's validating webhook answers (a dry run, nothing is created)
istio_accepts() {
  k1 -n istio-system apply --dry-run=server -f - >/dev/null 2>&1 <<YAML
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata: {name: c2-dry-run}
spec: {host: c2-dry-run.invalid}
YAML
}

corefile() { k2 -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' 2>/dev/null; }
# coredns_pods: "name ip" of every CoreDNS Pod of kbook2 that runs and is not shutting down
coredns_pods() {
  k2 -n kube-system get pods -l k8s-app=kube-dns -o json 2>/dev/null | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    if not p["metadata"].get("deletionTimestamp") and p["status"].get("phase") == "Running":
        print(p["metadata"]["name"], p["status"].get("podIP", ""))'
}
coredns_settled() { [[ "$(coredns_pods | wc -l)" -eq "$(k2 -n kube-system get pods -l k8s-app=kube-dns -o name | wc -l)" ]]; }
set_corefile() { # <file>
  k2 -n kube-system create configmap coredns --from-file=Corefile="$1" --dry-run=client -o yaml | k2 replace -f - >/dev/null
  k2 -n kube-system rollout restart deployment coredns >/dev/null
  k2 -n kube-system rollout status deployment coredns --timeout=300s >/dev/null
  wait_for "the old CoreDNS Pods to be gone" 180 coredns_settled
}
save_corefile() {
  mkdir -p "$STATE"
  [[ -s "$COREFILE_ORIG" ]] || corefile >"$COREFILE_ORIG"
  [[ -s "$COREFILE_ORIG" ]] || die "could not read the Corefile from kube-system/coredns in ${N2}"
}
restore_corefile() {
  [[ -s "$COREFILE_ORIG" ]] || return 0
  if [[ "$(corefile)" != "$(cat "$COREFILE_ORIG")" ]]; then
    info "restoring the original Corefile of ${N2}"
    set_corefile "$COREFILE_ORIG"
  fi
}

# --- what the checks use -------------------------------------------------
# json <context> <args...> -- <python>: run the python on the JSON of a kubectl get (as d); the exit status is the result
json() {
  local c=$1 args=() code
  shift
  while [[ $1 != -- ]]; do args+=("$1"); shift; done
  code=$2
  kc "$c" get "${args[@]}" -o json 2>/dev/null | python3 -c "import json, sys
d = json.load(sys.stdin)
$code" 2>/dev/null
}
# sh_in <context> <ns> <deployment> <command...>: run a command in that Deployment's shell container
sh_in() {
  local c=$1 ns=$2 d=$3
  shift 3
  kc "$c" -n "$ns" exec "deploy/${d}" -c shell -- "$@" 2>/dev/null </dev/null
}
# body <context> <ns> <deployment> <url> [curl options...]: what a request from there gets (3 seconds at most)
body() {
  local c=$1 ns=$2 d=$3
  shift 3
  sh_in "$c" "$ns" "$d" curl -s -m 3 "$@"
}
# status <context> <ns> <deployment> <url> [curl options...]: the HTTP status; 000 when nothing answers
status() {
  local c=$1 ns=$2 d=$3
  shift 3
  sh_in "$c" "$ns" "$d" curl -s -o /dev/null -m 3 -w '%{http_code}' "$@"
}
# statuses <context> <ns> <deployment> "<METHOD> <url>"...: the status of each request, on one line
statuses() {
  local c=$1 ns=$2 d=$3
  shift 3
  # shellcheck disable=SC2016 # expanded by the Pod's shell
  sh_in "$c" "$ns" "$d" sh -c 'for r in "$@"; do curl -s -o /dev/null -m 3 -X "${r%% *}" -w "%{http_code} " "${r#* }"; done' sh "$@" | xargs
}
# seen <context> <url> <requests>: the Deployments that answered probe in that cluster, sorted, on one line
seen() {
  # shellcheck disable=SC2016 # expanded by the Pod's shell
  sh_in "$1" "$CORE" probe sh -c 'i=0; while [ "$i" -lt "$2" ]; do curl -s -m 3 "$1"; echo; i=$((i + 1)); done' sh "$2" "$3" |
    sed -n 's/^\(.*\)-[a-z0-9]\{1,10\}-[a-z0-9]\{5\}$/\1/p' | sort -u | xargs
}
# front <host> <path> [curl options...]: a request through the Gateway front, from probe in kbook
front() {
  local host=$1 path=$2
  shift 2
  sh_in "$C1" "$CORE" probe curl -s -m 3 -H "Host: ${host}" "$@" "${GW}${path}"
}
unchanged() { # <context> <ns> <kind> <name>: nobody has changed its spec
  [[ "$(kc "$1" -n "$2" get "$3" "$4" -o jsonpath='{.metadata.generation}' 2>/dev/null)" == 1 ]]
}

# Question 1: the node, the Pod, and the room for nodes behind the address in the ConfigMap ticket.
q1() {
  local addr c found=""
  addr="$(k1 -n "$CORE" get configmap ticket -o jsonpath='{.data.address}' 2>/dev/null)"
  [[ "$addr" =~ ^[0-9.]+$ ]] || return 1
  for c in "$C1" "$C2"; do
    found="$(kc "$c" get pods -A -o json 2>/dev/null | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    if p["status"].get("podIP") == sys.argv[1] and not p["spec"].get("hostNetwork"):
        print(p["spec"]["nodeName"], p["metadata"]["namespace"] + "/" + p["metadata"]["name"])' "$addr" 2>/dev/null)"
    [[ -z "$found" ]] || break
  done
  [[ -n "$found" ]] || return 1
  answer_is "${COURSE}/1/node" "${found% *}" && answer_is "${COURSE}/1/pod" "${found#* }" &&
    answer_is "${COURSE}/1/room" 256
}

# Question 2: meters hands out ten addresses, and all three meter Pods have one.
q2() {
  json "$C1" -n "$PLANT" network-attachment-definitions.k8s.cni.cncf.io meters -- '
c = json.loads(d["spec"]["config"])
if "plugins" in c:
    c = c["plugins"][0]
i = c["ipam"]
r = i["ranges"][0][0] if "ranges" in i else i
assert c["type"] == "macvlan" and c.get("master") == "eth0" and i["type"] == "host-local"
assert (r["subnet"], r.get("rangeStart"), r.get("rangeEnd")) == ("192.168.80.0/24", "192.168.80.10", "192.168.80.19")' || return 1
  json "$C1" -n "$PLANT" deployment meter -- 'assert d["metadata"]["generation"] == 1 and d["status"].get("readyReplicas") == 3' || return 1
  json "$C1" -n "$PLANT" pods -l app=meter -- '
import ipaddress
ips = []
for p in d["items"]:
    if p["metadata"].get("deletionTimestamp"):
        continue
    st = json.loads(p["metadata"]["annotations"]["k8s.v1.cni.cncf.io/network-status"])
    ips += [ip for n in st if n.get("interface") == "net1" for ip in n.get("ips", [])]
lo, hi = ipaddress.ip_address("192.168.80.10"), ipaddress.ip_address("192.168.80.19")
assert len(ips) == 3 == len(set(ips)) and all(lo <= ipaddress.ip_address(i) <= hi for i in ips)'
}

# Question 3: uploader reaches the store, but still not its port 9090; no policy involved.
q3() {
  unchanged "$C2" "$STORE" deployment store || return 1
  json "$C2" -n "$STORE" deployment uploader -- '
t = d["spec"]["template"]["spec"]
assert [c["name"] for c in t.get("initContainers") or []] == ["harden"] and d["status"].get("readyReplicas") == 1' || return 1
  [[ -z "$(k2 -n "$STORE" get networkpolicies.networking.k8s.io,ciliumnetworkpolicies.cilium.io -o name 2>/dev/null)" ]] || return 1
  [[ "$(body "$C2" "$STORE" uploader http://store/hostname)" == store-* ]] || return 1
  [[ "$(status "$C2" "$STORE" uploader http://store:9090/hostname)" == 000 ]] || return 1
  [[ "$(body "$C2" "$CORE" probe "http://store.${STORE}:9090/hostname")" == store-* ]]
}

# Question 4: what a Pod's packets to the Service echo carry in each cluster, and why.
coverage() {
  kc "$1" -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --verbose 2>/dev/null |
    sed -n 's/^ *Socket LB Coverage: *//p'
}
q4() {
  local vip pod
  vip="$(k1 -n "$CORE" get service echo -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
  pod="$(k2 -n "$CORE" get pods -l app=echo -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)"
  [[ -n "$vip" && -n "$pod" ]] || return 1
  answer_is "${COURSE}/4/wire-a" "${vip}:80" && answer_is "${COURSE}/4/wire-b" "${pod}:8080" || return 1
  answer_is "${COURSE}/4/coverage-a" "$(coverage "$C1")" && answer_is "${COURSE}/4/coverage-b" "$(coverage "$C2")"
}

# Question 5: all three members are ready, behind the same headless Service and from the same StatefulSet.
q5() {
  json "$C2" -n "$QUORUM" service quorum -- '
s = d["spec"]
assert s["clusterIP"] == "None" and s["selector"] == {"app": "quorum"}' || return 1
  json "$C2" -n "$QUORUM" statefulset quorum -- 'assert d["metadata"]["generation"] == 1 and d["status"].get("readyReplicas") == 3'
}

# Question 6: one Route behind front: /api without its prefix to api, /old redirected, the rest to site.
q6() {
  json "$C1" -n "$WEB" httproute shop -- '
s = d["spec"]
assert any(p["name"] == "front" and p.get("namespace") == "c2-edge" for p in s["parentRefs"])
assert s.get("hostnames") == ["shop.c2.test"]
st = [c for p in d["status"]["parents"] for c in p["conditions"] if c["type"] in ("Accepted", "ResolvedRefs")]
assert len(st) >= 2 and all(c["status"] == "True" for c in st)' || return 1
  [[ "$(front shop.c2.test /hostname)" == site-* ]] || return 1
  [[ "$(front shop.c2.test /prices/hostname -o /dev/null -w '%{http_code}')" == 200 ]] || return 1
  [[ "$(front shop.c2.test /api/hostname)" == api-* ]] || return 1
  [[ "$(front shop.c2.test '/api/echo?msg=c2')" == c2 ]] || return 1
  [[ "$(front shop.c2.test /old -o /dev/null -w '%{http_code} %header{location}')" =~ ^301\ ([a-z]+://shop\.c2\.test)?/new$ ]] || return 1
  # Only /old itself is redirected: a longer path is the site's (which has no such page, and says so with a 200).
  [[ "$(front shop.c2.test /old/hostname -o /dev/null -w '%{http_code}')" == 200 ]] || return 1
  [[ "$(front other.c2.test /hostname -o /dev/null -w '%{http_code}')" == 404 ]]
}

# Question 7: every CoreDNS replica of kbook2 answers <name>.legacy.corp with the
# Service <name> of c2-legacy, under the name that was asked.
dig_at() { sh_in "$C2" "$CORE" probe dig +tries=1 +time=2 "$@"; }
legacy_names() {
  local name ip svc want api n=0
  api="$(k2 -n default get service kubernetes -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
  [[ -n "$api" ]] || return 1
  while read -r name ip; do
    for svc in db cache; do
      want="$(k2 -n "$LEGACY" get service "$svc" -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
      [[ -n "$want" && "$(dig_at +noall +answer "@${ip}" "${svc}.legacy.corp" A | awk '{print $1, $4, $5}')" == "${svc}.legacy.corp. A ${want}" ]] || return 1
    done
    [[ "$(dig_at "@${ip}" nosuch.legacy.corp A)" == *"status: NXDOMAIN"* ]] || return 1
    [[ "$(dig_at +short "@${ip}" kubernetes.default.svc.cluster.local A)" == "$api" ]] || return 1
    n=$((n + 1))
  done < <(coredns_pods)
  ((n >= 1))
}
q7() {
  local conf
  conf="$(corefile)"
  [[ "$conf" == *legacy.corp* && "$conf" == *"multicluster clusterset.local"* ]] || return 1
  eventually 90 legacy_names || return 1
  [[ "$(body "$C2" "$CORE" probe http://db.legacy.corp/hostname)" == db-* ]]
}

# Question 8: stock is one global Service; kbook uses both clusters, kbook2 prefers its own.
q8() {
  local c
  for c in "$C1" "$C2"; do
    [[ "$(kc "$c" -n "$SHOP" get service stock -o jsonpath='{.metadata.annotations.service\.cilium\.io/global}' 2>/dev/null)" == true ]] || return 1
    json "$c" -n "$SHOP" deployment "stock-${c#kind-}" -- 'assert d["metadata"]["generation"] == 1 and d["status"].get("readyReplicas") == 1' || return 1
  done
  [[ "$(k2 -n "$SHOP" get service stock -o jsonpath='{.metadata.annotations.service\.cilium\.io/affinity}' 2>/dev/null)" == local ]] || return 1
  [[ "$(k1 -n "$SHOP" get service stock -o jsonpath='{.metadata.annotations.service\.cilium\.io/affinity}' 2>/dev/null)" =~ ^(none)?$ ]] || return 1
  [[ "$(seen "$C1" "http://stock.${SHOP}/hostname" 30)" == "stock-${N1} stock-${N2}" ]] || return 1
  [[ "$(seen "$C2" "http://stock.${SHOP}/hostname" 20)" == "stock-${N2}" ]]
}

# Question 9: reports is exported from kbook2, and kbook reaches it by its clusterset name.
q9() {
  [[ -n "$(k2 -n "$DATA" get serviceexports.multicluster.x-k8s.io reports -o name 2>/dev/null)" ]] || return 1
  [[ -z "$(k2 -n "$DATA" get service reports -o jsonpath='{.metadata.annotations.service\.cilium\.io/global}' 2>/dev/null)" ]] || return 1
  unchanged "$C2" "$DATA" deployment "reports-${N2}" || return 1
  [[ -z "$(k1 -n "$DATA" get pods -o name 2>/dev/null)" ]] || return 1
  [[ "$(seen "$C1" "http://reports.${DATA}.svc.clusterset.local/hostname" 5)" == "reports-${N2}" ]]
}

# Question 10: the pool chat selects its model servers, and a fifth of the requests goes to chat-v2.
# llm_ask <requests>: "<pod> <picked|-> <status>" for each completion asked through llm-gw
llm_ask() {
  # shellcheck disable=SC2016 # expanded by the Pod's shell
  k1 -n "$CORE" exec deploy/probe -c shell -- sh -c 'i=0; while [ "$i" -lt "$1" ]; do
  curl -s -m 10 -o /dev/null -D - -w "status %{http_code}\n" "$2/v1/completions" -H "Content-Type: application/json" \
    -d "{\"model\": \"kbook/chat-8b\", \"prompt\": \"Hello\", \"max_tokens\": 2, \"ignore_eos\": true}"; i=$((i + 1)); done' sh "$1" "$LLM_GW" 2>/dev/null </dev/null |
    tr -d '\r' | awk '/^x-inference-pod:/ {p=$2} /^x-went-into-resp-headers:/ {e="picked"} /^status / {print (p ? p : "-"), (e ? e : "-"), $2; p=""; e=""}'
}
q10() {
  local out
  json "$C1" -n "$LLM" inferencepools.inference.networking.k8s.io chat -- '
s = d["spec"]
e = s["endpointPickerRef"]
assert s["selector"]["matchLabels"] == {"app": "chat"} and [p["number"] for p in s["targetPorts"]] == [8000]
assert e["name"] == "chat-epp" and e["port"]["number"] == 9002 and e.get("failureMode", "FailClose") == "FailClose"' || return 1
  json "$C1" -n "$LLM" httproute chat -- '
r, = d["spec"]["rules"]
b = sorted((x.get("group"), x.get("kind"), x["name"], x.get("weight", 1)) for x in r["backendRefs"])
g = "inference.networking.k8s.io"
assert b == [(g, "InferencePool", "chat", 4), (g, "InferencePool", "chat-v2", 1)]' || return 1
  out="$(llm_ask 48)"
  [[ "$(grep -c ' picked 200$' <<<"$out")" == 48 ]] || return 1
  grep -q '^chat-v2-' <<<"$out" && grep -q '^chat-[a-z0-9]*-[a-z0-9]* ' <<<"$out"
}

# Question 11: who may ask records for what.
q11() {
  local u="http://records.${CLINIC}"
  [[ "$(statuses "$C1" "$CLINIC" doctor "GET ${u}/patients/7" "POST ${u}/patients/7" "GET ${u}/patients/sealed/1" \
    "GET ${u}/audit" "GET ${u}/hostname")" == "200 200 403 403 403" ]] || return 1
  [[ "$(statuses "$C1" "$CLINIC" nurse "GET ${u}/patients/7" "POST ${u}/patients/7" "GET ${u}/patients/sealed/1" \
    "GET ${u}/audit")" == "200 403 403 403" ]] || return 1
  [[ "$(statuses "$C1" "$AUDIT" auditor "GET ${u}/audit" "POST ${u}/audit" "GET ${u}/patients/7" \
    "GET ${u}/audit/log")" == "200 403 403 403" ]] || return 1
  [[ "$(statuses "$C1" "$CORE" probe "GET ${u}/patients/7" "GET ${u}/audit")" == "403 403" ]]
}

# Question 12: the reporters of both clusters reach vault, the strangers of neither.
q12() {
  unchanged "$C1" "$VAULT" networkpolicy vault || return 1
  [[ "$(body "$C1" "$VAULT" reporter http://vault/hostname)" == vault-* ]] || return 1
  [[ "$(body "$C2" "$VAULT" reporter http://vault/hostname)" == vault-* ]] || return 1
  [[ "$(status "$C1" "$VAULT" stranger http://vault/hostname)" == 000 ]] || return 1
  [[ "$(status "$C2" "$VAULT" stranger http://vault/hostname)" == 000 ]]
}

# Question 13: c2-pay takes only mutual TLS, except ledger's port 9090; teller still gets through.
q13() {
  json "$C1" -n "$PAY" peerauthentications.security.istio.io -- '
assert any(not i["spec"].get("selector") and (i["spec"].get("mtls") or {}).get("mode") == "STRICT" for i in d["items"])' || return 1
  unchanged "$C1" "$PAY" deployment ledger && unchanged "$C1" "$PAY" deployment teller || return 1
  [[ "$(status "$C1" "$CORE" probe "http://ledger.${PAY}/hostname")" == 000 ]] || return 1
  [[ "$(body "$C1" "$CORE" probe "http://ledger.${PAY}:9090/hostname")" == ledger-* ]] || return 1
  [[ "$(body "$C1" "$PAY" teller http://ledger/hostname)" == ledger-* ]] || return 1
  [[ "$(body "$C1" "$PAY" teller http://ledger:9090/hostname)" == ledger-* ]]
}

# Question 14: the Gateway speaks TLS to archive and checks its certificate.
q14() {
  json "$C1" -n "$ARCHIVE" backendtlspolicies.gateway.networking.k8s.io archive -- '
s = d["spec"]
v = s["validation"]
assert [(t.get("group", ""), t["kind"], t["name"]) for t in s["targetRefs"]] == [("", "Service", "archive")]
assert v["hostname"] == "archive.c2.internal"
assert [(c.get("group", ""), c["kind"], c["name"]) for c in v["caCertificateRefs"]] == [("", "ConfigMap", "archive-ca")]' || return 1
  unchanged "$C1" "$ARCHIVE" httproute archive && unchanged "$C1" "$ARCHIVE" deployment archive || return 1
  [[ -z "$(k1 -n "$ARCHIVE" get destinationrules.networking.istio.io -o name 2>/dev/null)" ]] || return 1
  [[ "$(front archive.c2.test /hostname)" == archive-* ]]
}

# Question 15: every request in c2-quotes is traced, and the traces show who calls rates too often.
# jaeger <service>: Jaeger's traces of that service from the last five minutes (JSON)
jaeger() {
  sh_in "$C1" "$CORE" probe curl -s -m 5 -G "http://jaeger.${OBS}:16686/api/v3/traces" \
    --data-urlencode "query.service_name=$1" --data-urlencode query.num_traces=20 \
    --data-urlencode "query.start_time_min=$(date -u -d '-5 minutes' +%Y-%m-%dT%H:%M:%SZ)" \
    --data-urlencode "query.start_time_max=$(date -u -d '+1 minute' +%Y-%m-%dT%H:%M:%SZ)"
}
traced() { jaeger "rates.${QUOTES}" | python3 -c 'import json, sys; sys.exit(not json.load(sys.stdin).get("result", {}).get("resourceSpans"))' 2>/dev/null; }
q15() {
  json "$C1" -n "$QUOTES" telemetries.telemetry.istio.io tracing -- '
s = d["spec"]
assert not s.get("selector") and not s.get("targetRefs")
assert any(t.get("randomSamplingPercentage") == 100 and not t.get("disableSpanReporting")
           and [p["name"] for p in t.get("providers") or []] == ["c2-jaeger"] for t in s["tracing"])' || return 1
  eventually 30 traced || return 1
  is_state 15/caller q15-caller && is_state 15/calls q15-calls
}

# Question 16: what fx's sidecar counts.
q16() { is_state 16/busiest q16-busiest && is_state 16/failing q16-failing && is_state 16/status q16-status; }

# Question 17: who in the other cluster knocks at vault, and where.
q17() { is_state 17/visitor q17-visitor && is_state 17/port q17-port; }
