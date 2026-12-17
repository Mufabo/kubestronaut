#!/usr/bin/env bash
# Build the CKNE simulator on the cilium-kpr cluster: Hubble's metrics, seven
# containers outside the cluster (a router, a client, and five servers), an
# extra address on kbook-worker2, two blocks more in CoreDNS's Corefile,
# twelve namespaces with their apps and faults, and two exam contexts.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_cmd helm openssl python3

rm -f "${STATE}/start"
cluster_require "$LAB_PROFILE"
for ns in "${NAMESPACES[@]}"; do lab_teardown_ns "$ns"; done
remove_cluster_objects
restore_corefile
save_corefile
cilium_exam
kind_preload "$AGNHOST_IMAGE" "$NETSHOOT_IMAGE"
for ns in "${NAMESPACES[@]}"; do lab_create_ns "$ns"; done
kubectl label namespace "$OPS" team=ops >/dev/null
lab_course_reset "$COURSE" 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17

# What this attempt hides: the answers of Questions 15 to 17, a name only
# corp-dns knows, and where beacon sends.
servers=(orders stock prices)
callers=(web mobile partner)
failing="$(pick "${servers[@]}")"
status="$(pick 500 502 503)"
errclient="$(pick "${callers[@]}")"
deleter="$(pick "${callers[@]}")"
delpath="/items/$((RANDOM % 9000 + 1000))"
deltarget="$(pick "${servers[@]}")"
legacy="$(pick mobile partner)"
legacy_port="$(pick 8080 9090)"
others=()
for s in "${servers[@]}"; do [[ "$s" == "$failing" ]] || others+=("$s"); done
noise="$(pick "${others[@]}")"
probe_name="host-${RANDOM}.corp.test"
probe_ip="192.0.2.$((RANDOM % 100 + 100))"
beacon_target="$(pick "$PARTNER_IP" "$OTHER_IP")"
echo "$failing" >"${STATE}/failing"
echo "$status" >"${STATE}/status"
echo "$errclient" >"${STATE}/errclient"
echo "$deleter" >"${STATE}/deleter"
echo "$delpath" >"${STATE}/delpath"
echo "$legacy" >"${STATE}/legacy"
echo "$legacy_port" >"${STATE}/legacy-port"
echo "${probe_name} ${probe_ip}" >"${STATE}/dns-probe"

# The exam contexts: the same cluster and user as kind-kbook.
cluster="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"kind-${CLUSTER_NAME}\")].context.cluster}")"
user="$(kubectl config view -o "jsonpath={.contexts[?(@.name==\"kind-${CLUSTER_NAME}\")].context.user}")"
kubectl config set-context "$CTX_A" --cluster="$cluster" --user="$user" >/dev/null
kubectl config set-context "$CTX_B" --cluster="$cluster" --user="$user" --namespace="$SHOP" >/dev/null

# --- outside the cluster -------------------------------------------------
conf="$(mktemp -d)"
trap 'rm -rf "$conf"' EXIT
cat >"${conf}/daemons" <<'EOF'
bgpd=yes
vtysh_enable=yes
zebra_options="  -A 127.0.0.1 -s 90000000"
bgpd_options="   -A 127.0.0.1"
EOF
cat >"${conf}/frr.conf" <<EOF
frr defaults traditional
hostname ${ROUTER}
log stdout
!
router bgp ${ROUTER_ASN}
 bgp router-id ${ROUTER_IP}
 no bgp ebgp-requires-policy
 neighbor CLUSTER peer-group
 neighbor CLUSTER remote-as ${CLUSTER_ASN}
 bgp listen range 172.18.0.0/16 peer-group CLUSTER
 !
 address-family ipv4 unicast
  maximum-paths 8
 exit-address-family
!
EOF
: >"${conf}/vtysh.conf"
docker create --name "$ROUTER" --label kubestronaut.io/lab=outside --network kind --ip "$ROUTER_IP" \
  --privileged --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.conf.all.send_redirects=0 \
  "$FRR_IMAGE" >/dev/null
docker cp "${conf}/daemons" "${ROUTER}:/etc/frr/daemons" >/dev/null
docker cp "${conf}/frr.conf" "${ROUTER}:/etc/frr/frr.conf" >/dev/null
docker cp "${conf}/vtysh.conf" "${ROUTER}:/etc/frr/vtysh.conf" >/dev/null
docker start "$ROUTER" >/dev/null
bgp_up() { [[ "$(router 'show bgp summary')" == *"No BGP neighbors"* || "$(router 'show bgp summary')" == *"Neighbor"* ]]; }
wait_for "the router's BGP daemon" 60 bgp_up
docker run -d --name "$CLIENT" --label kubestronaut.io/lab=outside --network kind --ip "$CLIENT_IP" \
  --cap-add NET_ADMIN "$NETSHOOT_IMAGE" sleep infinity >/dev/null
docker exec "$CLIENT" ip route add 10.244.0.0/16 via "$ROUTER_IP"
outside_server() { # <container> <address>: answers /hostname with its own name
  docker run -d --name "$1" --hostname "$1" --label kubestronaut.io/lab=outside --network kind --ip "$2" \
    "$AGNHOST_IMAGE" netexec --http-port=8080 >/dev/null
}
outside_server "$PARTNER" "$PARTNER_IP"
outside_server "$OTHER" "$OTHER_IP"
outside_server "$WAREHOUSE" "$WAREHOUSE_IP"
outside_server "$BANK" "$BANK_IP"
outside_server "$MONITOR" "$MONITOR_IP"
# Question 10: the address the clearing house expects, on kbook-worker2.
node_exec "$W2" ip address add "${EGRESS_IP}/16" dev eth0 </dev/null

# Question 14: the exam's CA, and two certificates from it. The client outside
# the cluster trusts the CA; the candidate gets a copy.
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=ckne exam CA" \
  -keyout "${conf}/ca.key" -out "${conf}/ca.crt" 2>/dev/null
leaf() { # <file name> <host name>
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$2" -keyout "${conf}/$1.key" -out "${conf}/$1.csr" 2>/dev/null
  openssl x509 -req -in "${conf}/$1.csr" -CA "${conf}/ca.crt" -CAkey "${conf}/ca.key" -CAcreateserial -days 30 \
    -out "${conf}/$1.crt" -extfile <(printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$2") 2>/dev/null
}
leaf portal portal.ckne.test
leaf internal internal.ckne.test
kubectl -n "$CERTS" create secret tls portal-tls --cert="${conf}/portal.crt" --key="${conf}/portal.key" >/dev/null
kubectl -n "$CERTS" create secret tls internal-tls --cert="${conf}/internal.crt" --key="${conf}/internal.key" >/dev/null
docker exec -i "$CLIENT" sh -c 'cat > /tmp/ca.crt' <"${conf}/ca.crt"
cp "${conf}/ca.crt" "${COURSE}/14/ca.crt"

# --- building blocks -----------------------------------------------------
on_node() { # <node>: schedule there (the control plane included)
  cat <<YAML
      nodeSelector: {kubernetes.io/hostname: $1}
      tolerations:
        - {key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}
YAML
}
app() { # app <name> <replicas> [<labels>]: an agnhost Deployment on port 8080
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: $2
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {${3:-app: $1}}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: main
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          ports: [{name: http, containerPort: 8080}]
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
YAML
}
service() { # service <name> [<selector>] [<port>]
  cat <<YAML
---
apiVersion: v1
kind: Service
metadata:
  name: $1
spec:
  selector: {${2:-app: $1}}
  ports:
    - {name: http, port: ${3:-80}, targetPort: 8080}
YAML
}
shell() { # shell <name> [<node>] [<labels>] [<ndots>]: a netshoot Deployment, container shell
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: 1
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {${3:-app: $1}}
    spec:
      terminationGracePeriodSeconds: 0
$([[ -z "${2:-}" ]] || on_node "$2")
$([[ -z "${4:-}" ]] || printf '      dnsConfig:\n        options:\n          - {name: ndots, value: "%s"}\n' "$4")
      containers:
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
YAML
}
two_ports() { # two_ports <name>: one Pod that answers on 8080 and on 9090, with a shell
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: 1
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {app: $1}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: main
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
        - name: second
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=9090", "--udp-port=8082"]
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
---
apiVersion: v1
kind: Service
metadata:
  name: $1
spec:
  selector: {app: $1}
  ports:
    - {name: http, port: 8080, targetPort: 8080}
    - {name: second, port: 9090, targetPort: 9090}
YAML
}

# --- ckne-core: Questions 1, 2, 3, and 13 --------------------------------
kubectl -n "$CORE" create configmap exam-scripts --from-file="${here}/pod-beacon.sh" >/dev/null
kubectl -n "$CORE" apply -f - >/dev/null <<YAML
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
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - topologyKey: kubernetes.io/hostname
              labelSelector:
                matchLabels: {app: web}
      containers:
        - name: main
          image: ${AGNHOST_IMAGE}
          args: ["netexec", "--http-port=8080"]
          readinessProbe:
            httpGet: {path: /, port: 8080}
            periodSeconds: 2
$(shell probe "$W1")
---
apiVersion: v1
kind: Pod
metadata:
  name: beacon
  labels: {app: beacon}
spec:
  nodeSelector: {kubernetes.io/hostname: ${W1}}
  terminationGracePeriodSeconds: 0
  containers:
    - name: beacon
      image: ${NETSHOOT_IMAGE}
      command: ["bash", "/opt/exam/pod-beacon.sh"]
      env:
        - {name: TARGET, value: "${beacon_target}"}
      volumeMounts: [{name: scripts, mountPath: /opt/exam}]
  volumes:
    - name: scripts
      configMap: {name: exam-scripts}
$(app db 1)
$(service db "" 8080)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: report
spec:
  replicas: 1
  selector:
    matchLabels: {app: report}
  template:
    metadata:
      labels: {app: report}
    spec:
      terminationGracePeriodSeconds: 0
      hostAliases:
        - ip: 10.96.99.99
          hostnames: ["db"]
      containers:
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sleep", "infinity"]
---
apiVersion: v1
kind: Pod
metadata:
  name: sniffer
  labels: {app: sniffer}
spec:
  nodeSelector: {kubernetes.io/hostname: ${W1}}
  hostNetwork: true
  terminationGracePeriodSeconds: 0
  containers:
    - name: sniffer
      image: ${NETSHOOT_IMAGE}
      command: ["sleep", "infinity"]
      securityContext:
        capabilities:
          add: ["NET_ADMIN", "NET_RAW"]
---
apiVersion: v1
kind: Pod
metadata:
  name: hostweb
  labels: {app: hostweb}
spec:
  nodeSelector: {kubernetes.io/hostname: ${W2}}
  hostNetwork: true
  terminationGracePeriodSeconds: 0
  containers:
    - name: main
      image: ${AGNHOST_IMAGE}
      args: ["netexec", "--http-port=${HOST_PORT}", "--udp-port=$((HOST_PORT + 1))"]
YAML

# --- ckne-shop: Questions 4, 5, and 7 ------------------------------------
kubectl -n "$SHOP" apply -f - >/dev/null <<YAML
$(shell client)
$(app quotes 3 "app: quotes, tier: backend")
$(app audit 1 "app: audit, tier: backend")
$(service quotes "tier: backend")
$(app storefront 1)
$(service storefront)
$(app preview 1)
$(service preview)
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: shop
spec:
  parentRefs:
    - {name: edge, namespace: ${GW}}
  hostnames: ["shop.ckne.test"]
  rules:
    - backendRefs:
        - {name: storefront, port: 80}
YAML

# --- ckne-dns and the Corefile: Questions 6 and 12 -----------------------
# Two DNS servers, each with a zone of its own. Pods cannot ask Docker's DNS
# on this profile (BPF host routing passes the rule kind relies on), so the
# partner's names come from a server in the cluster too.
img="$(kubectl -n kube-system get deployment coredns -o jsonpath='{.spec.template.spec.containers[0].image}')"
dns_server() { # dns_server <name> <zone> <hosts lines>
  local pad="            "
  cat <<YAML
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: $1
data:
  Corefile: |
    $2:53 {
        hosts {
${pad}${3//$'\n'/$'\n'"$pad"}
        }
        errors
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: 1
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {app: $1}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: coredns
          image: ${img}
          args: ["-conf", "/etc/coredns/Corefile"]
          volumeMounts: [{name: conf, mountPath: /etc/coredns}]
      volumes:
        - name: conf
          configMap: {name: $1}
---
apiVersion: v1
kind: Service
metadata:
  name: $1
spec:
  selector: {app: $1}
  ports:
    - {name: dns, port: 53, protocol: UDP}
    - {name: dns-tcp, port: 53, protocol: TCP}
YAML
}
kubectl -n "$DNSNS" apply -f - >/dev/null <<YAML
$(dns_server corp-dns corp.test "192.0.2.20 api.corp.test
192.0.2.21 intranet.corp.test
${probe_ip} ${probe_name}")
$(dns_server partner-dns partner.test "${PARTNER_IP} ${PARTNER_NAME}
${OTHER_IP} ${OTHER_NAME}")
YAML
# The cluster's CoreDNS forwards partner.test to its server, and corp.test to
# the address corp-dns had before it "moved".
corp_ip="$(kubectl -n "$DNSNS" get service corp-dns -o jsonpath='{.spec.clusterIP}')"
partner_dns="$(kubectl -n "$DNSNS" get service partner-dns -o jsonpath='{.spec.clusterIP}')"
stale=10.96.120.53
[[ "$corp_ip" != "$stale" && "$partner_dns" != "$stale" ]] || stale=10.96.120.54
[[ "$corp_ip" != "$stale" && "$partner_dns" != "$stale" ]] || stale=10.96.120.55
{
  cat "$COREFILE_ORIG"
  printf '\npartner.test:53 {\n    errors\n    cache 30\n    forward . %s\n}\n' "$partner_dns"
  printf '\ncorp.test:53 {\n    errors\n    cache 30\n    forward . %s\n}\n' "$stale"
} >"${conf}/Corefile"
set_corefile "${conf}/Corefile"
corefile >"$COREFILE_EXAM"

# --- Gateways (Questions 7 and 14), their addresses, and the LAN pool (Question 9)
kubectl apply -f - >/dev/null <<YAML
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: ckne-gw-pool
spec:
  blocks:
    - cidr: ${GW_POOL}
  serviceSelector:
    matchLabels: {exposure: gateway}
---
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: ckne-lan-pool
spec:
  blocks:
    - cidr: ${LAN_POOL}
  serviceSelector:
    matchLabels: {exposure: lan}
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: ckne-gw
spec:
  serviceSelector:
    matchLabels: {exposure: gateway}
  interfaces: ["^eth0\$"]
  loadBalancerIPs: true
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: ckne-lan
spec:
  serviceSelector:
    matchLabels: {exposure: lan}
  nodeSelector:
    matchExpressions:
      - {key: node-role.kubernetes.io/control-plane, operator: DoesNotExist}
  interfaces: ["^ens[0-9]+\$"]
  loadBalancerIPs: true
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: edge
  namespace: ${GW}
spec:
  gatewayClassName: cilium
  infrastructure:
    labels: {exposure: gateway}
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: Selector
          selector:
            matchLabels: {edge-access: granted}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: portal
  namespace: ${PORTAL}
spec:
  gatewayClassName: cilium
  infrastructure:
    labels: {exposure: gateway}
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      hostname: portal.ckne.test
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: portal
  namespace: ${PORTAL}
spec:
  parentRefs:
    - {name: portal}
  hostnames: ["portal.ckne.test"]
  rules:
    - backendRefs:
        - {name: portal, port: 80}
YAML
kubectl -n "$PORTAL" apply -f - >/dev/null <<YAML
$(app portal 1)
$(service portal)
YAML

# --- ckne-edge: Questions 8 and 9 ----------------------------------------
kubectl -n "$EDGE" apply -f - >/dev/null <<YAML
$(app dash 1)
$(app kiosk 1)
---
apiVersion: v1
kind: Service
metadata:
  name: kiosk
  labels: {exposure: lan}
spec:
  type: LoadBalancer
  selector: {app: kiosk}
  ports:
    - {name: http, port: 80, targetPort: 8080}
YAML
# The peering has the wrong local AS, and the advertisement a label nobody asks for.
kubectl apply -f - >/dev/null <<YAML
apiVersion: cilium.io/v2
kind: CiliumBGPClusterConfig
metadata:
  name: ckne
spec:
  nodeSelector:
    matchLabels: {kubernetes.io/os: linux}
  bgpInstances:
    - name: ckne
      localASN: 65102
      peers:
        - name: router
          peerASN: ${ROUTER_ASN}
          peerAddress: ${ROUTER_IP}
          peerConfigRef:
            name: ckne
---
apiVersion: cilium.io/v2
kind: CiliumBGPPeerConfig
metadata:
  name: ckne
spec:
  families:
    - afi: ipv4
      safi: unicast
      advertisements:
        matchLabels: {advertise: ckne}
---
apiVersion: cilium.io/v2
kind: CiliumBGPAdvertisement
metadata:
  name: ckne-pods
  labels: {advertise: ckne-pods}
spec:
  advertisements:
    - advertisementType: PodCIDR
YAML

# --- ckne-pay: Question 10 -----------------------------------------------
kubectl -n "$PAY" apply -f - >/dev/null <<YAML
$(shell teller "$W1")
$(shell batch "$CP")
$(shell export "$W1")
YAML

# --- ckne-ledger and ckne-ops: Question 11 -------------------------------
kubectl -n "$LEDGER" apply -f - >/dev/null <<YAML
$(two_ports ledger)
$(shell clerk)
YAML
kubectl -n "$OPS" apply -f - >/dev/null <<YAML
$(shell monitor)
$(shell stranger)
YAML

# --- ckne-sync: Question 12 ----------------------------------------------
# ndots:2 makes sync look api.partner.test up as it is. With the default of 5
# the resolver first tries the search domains, the node's own among them, and
# those go to a DNS server that Pods cannot reach on this profile.
kubectl -n "$SYNC" apply -f - >/dev/null <<YAML
$(shell sync "" "" 2)
$(app queue 1)
$(service queue)
YAML

# --- ckne-apps: Questions 15 to 17 ---------------------------------------
caller() { # caller <name>: a client with the loop of pod-client.sh
  local fail="" code="" del="" archive="" labels="app: $1"
  [[ "$1" != "$errclient" ]] || { fail=$failing code=$status; }
  [[ "$1" != "$deleter" ]] || del="${deltarget}${delpath}"
  [[ "$1" != web ]] || archive=archive:8080
  [[ "$1" != "$legacy" ]] || archive="archive:${legacy_port}"
  [[ "$1" == web ]] || labels="app: $1, legacy: \"true\""
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: 1
  selector:
    matchLabels: {app: $1}
  template:
    metadata:
      labels: {${labels}}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: shell
          image: ${NETSHOOT_IMAGE}
          command: ["sh", "/opt/exam/pod-client.sh"]
          env:
            - {name: NOISE, value: "${noise}"}
            - {name: FAIL, value: "${fail}"}
            - {name: FAIL_CODE, value: "${code}"}
            - {name: DELETE, value: "${del}"}
            - {name: ARCHIVE, value: "${archive}"}
          volumeMounts: [{name: scripts, mountPath: /opt/exam}]
      volumes:
        - name: scripts
          configMap: {name: exam-scripts}
YAML
}
kubectl -n "$APPS" create configmap exam-scripts --from-file="${here}/pod-client.sh" >/dev/null
kubectl -n "$APPS" apply -f - >/dev/null <<YAML
$(app orders 1 "app: orders, tier: api")
$(service orders)
$(app stock 1 "app: stock, tier: api")
$(service stock)
$(app prices 1 "app: prices, tier: api")
$(service prices)
$(two_ports archive)
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: api-http
spec:
  endpointSelector:
    matchLabels: {tier: api}
  ingress:
    - fromEndpoints:
        - {}
      toPorts:
        - ports:
            - {port: "8080", protocol: TCP}
          rules:
            http:
              - method: GET
              - method: POST
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: archive-clients
spec:
  podSelector:
    matchLabels: {app: archive}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: web}
      ports:
        - {protocol: TCP, port: 8080}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: legacy-access
spec:
  podSelector:
    matchLabels: {app: archive}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {legacy: "true"}
      ports:
        - {protocol: TCP, port: 8080}
        - {protocol: TCP, port: 9090}
$(caller web)
$(caller mobile)
$(caller partner)
YAML

for ns in "${NAMESPACES[@]}"; do
  [[ -z "$(kubectl -n "$ns" get deployments -o name)" ]] ||
    kubectl -n "$ns" wait --for=condition=Available deployment --all --timeout=300s >/dev/null
done
kubectl -n "$CORE" wait --for=condition=Ready pod/beacon pod/sniffer pod/hostweb --timeout=300s >/dev/null
kubectl -n "$GW" wait --for=condition=Programmed gateway/edge --timeout=300s >/dev/null
kubectl -n "$PORTAL" wait --for=condition=Programmed gateway/portal --timeout=300s >/dev/null
beacon_runs() { [[ -n "$(kubectl -n "$CORE" exec beacon -- cat /run/beacon 2>/dev/null)" ]]; }
wait_for "beacon to choose its port" 60 beacon_runs
portal_answers() { [[ "$(outside --resolve "portal.ckne.test:80:$(gw_addr "$PORTAL" portal)" http://portal.ckne.test/hostname)" == portal-* ]]; }
wait_for "the Gateway portal to answer from outside the cluster" 120 portal_answers
wait_for "the partner's name to resolve in the cluster" 120 resolves "$SYNC" sync "$PARTNER_NAME"

date +%s >"${STATE}/start"       # the clock starts when setup ends
info "Exam ready. You have ${EXAM_MINUTES} minutes; the pass mark is ${EXAM_PASS_PERCENT}%."
info "Questions: mock-exams/ckne/ckne.md. Score with: make mock-score EXAM=ckne"
