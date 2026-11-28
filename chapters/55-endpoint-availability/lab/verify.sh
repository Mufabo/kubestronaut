#!/usr/bin/env bash
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster

ns=$LAB_NS
svc() { kubectl -n "$ns" get service "$1" -o jsonpath="$2" 2>/dev/null; }
from_client() { kubectl -n "$ns" exec client -- curl -s --max-time 3 "$1" 2>/dev/null; }
node_ip() { kubectl get node "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null; }
# pods <app>   "name ip node" of every Pod of the app that is not terminating
pods() {
  kubectl -n "$ns" get pods -l "app=$1" -o json 2>/dev/null | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    if not p["metadata"].get("deletionTimestamp"):
        print(p["metadata"]["name"], p["status"].get("podIP", ""), p["spec"].get("nodeName", ""))'
}
pod_ips() { pods "$1" | awk '{print $2}' | sort | xargs; }
pod_on() { pods "$1" | awk -v n="$2" '$3 == n {print $1}'; }
# ready_ips <service>   addresses of the Service's endpoints whose ready condition is true
ready_ips() {
  kubectl -n "$ns" get endpointslices -l "kubernetes.io/service-name=$1" \
    -o jsonpath='{range .items[*].endpoints[?(@.conditions.ready==true)]}{.addresses[0]}{"\n"}{end}' 2>/dev/null | sort | xargs
}
resolves() { kubectl -n "$ns" exec client -- dig +short +time=2 +tries=1 "$1" 2>/dev/null | sort | xargs; }
# all_from <want> <n> <command...>   n answers from the command, every one equal to want
all_from() {
  local want=$1 n=$2 i got; shift 2
  [[ -n "$want" ]] || return 1
  for ((i = 0; i < n; i++)); do
    got="$("$@")"
    [[ "$got" == "$want" ]] || return 1
  done
}

t1() {
  local port ips
  port="$(kubectl -n "$ns" get deployment api -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet.port}' 2>/dev/null)"
  [[ "$port" == 8080 || "$port" == http ]] || return 1
  ips="$(pod_ips api)"
  [[ "$(wc -w <<<"$ips")" -eq 3 && "$(ready_ips api)" == "$ips" ]] &&
    [[ "$(from_client http://api/hostname)" == api-* ]]
}
t2() {
  local ips
  [[ "$(svc db '{.spec.clusterIP} {.spec.publishNotReadyAddresses}')" == "None true" ]] || return 1
  [[ "$(kubectl -n "$ns" get statefulset db -o jsonpath='{.spec.replicas} {.spec.template.spec.containers[0].readinessProbe.tcpSocket.port}' 2>/dev/null)" == "3 5432" ]] || return 1
  ips="$(pod_ips db)"
  [[ "$(wc -w <<<"$ips")" -eq 3 && "$(resolves "db.${ns}.svc.cluster.local")" == "$ips" ]] &&
    [[ -n "$(pods db | awk '$1 == "db-0" {print $2}')" ]] &&
    [[ "$(resolves "db-0.db.${ns}.svc.cluster.local")" == "$(pods db | awk '$1 == "db-0" {print $2}')" ]]
}
t3() {
  local node out seen
  [[ "$(svc web-np '{.spec.type} {.spec.ports[0].nodePort} {.spec.externalTrafficPolicy}')" == "NodePort 30055 Local" ]] || return 1
  node="$(pods web | awk 'NR == 1 {print $3}')"
  out="$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' ch55-outside 2>/dev/null)"
  [[ -n "$node" && -n "$out" ]] || return 1
  seen="$(docker exec ch55-outside curl -s --max-time 3 "http://$(node_ip "$node"):30055/clientip" 2>/dev/null)"
  [[ "${seen%:*}" == "$out" ]]
}
t4() {
  [[ "$(svc agent '{.spec.internalTrafficPolicy}')" == Local ]] &&
    all_from "$(pod_on agent "${CLUSTER_NAME}-worker")" 8 from_client http://agent/hostname
}
t5() {
  local n ip hints
  [[ "$(svc cache '{.spec.trafficDistribution}')" == PreferSameNode ]] || return 1
  hints="$(kubectl -n "$ns" get endpointslices -l kubernetes.io/service-name=cache \
    -o jsonpath='{range .items[*].endpoints[*]}{.nodeName}={.hints.forNodes[0].name}{"\n"}{end}' 2>/dev/null)"
  [[ "$(wc -l <<<"$hints")" -eq 3 ]] || return 1
  while IFS='=' read -r n ip; do [[ -n "$n" && "$n" == "$ip" ]] || return 1; done <<<"$hints"
  ip="$(svc cache '{.spec.clusterIP}')"
  for n in "${CLUSTER_NAME}-control-plane" "${CLUSTER_NAME}-worker" "${CLUSTER_NAME}-worker2"; do
    all_from "$(pod_on cache "$n")" 4 node_exec "$n" curl -s --max-time 3 "http://${ip}/hostname" || return 1
  done
}
t6() {
  local want="15 45" p ips
  [[ "$(kubectl -n "$ns" get deployment checkout -o jsonpath='{.spec.template.spec.containers[0].lifecycle.preStop.sleep.seconds} {.spec.template.spec.terminationGracePeriodSeconds}' 2>/dev/null)" == "$want" ]] || return 1
  for p in $(pods checkout | awk '{print $1}'); do
    [[ "$(kubectl -n "$ns" get pod "$p" -o jsonpath='{.spec.containers[0].lifecycle.preStop.sleep.seconds} {.spec.terminationGracePeriodSeconds}' 2>/dev/null)" == "$want" ]] || return 1
  done
  ips="$(pod_ips checkout)"
  [[ "$(wc -w <<<"$ips")" -eq 2 && "$(ready_ips checkout)" == "$ips" ]]
}

check 1 "the api Pods pass a readiness probe on port 8080, all three are ready endpoints of api, and client gets an answer at http://api/hostname" \
  "Compare the probe's port with the port the container listens on: kubectl -n ${ns} describe pod -l app=api, and the Unhealthy events" t1
check 2 "db.${ns}.svc.cluster.local resolves to all three db Pods, and db-0.db.${ns}.svc.cluster.local to db-0, while the StatefulSet stays unchanged" \
  "A headless Service publishes only ready Pods unless spec.publishNotReadyAddresses is true (DNS answers can take 30 seconds to change)" t2
check 3 "web-np (NodePort 30055) has externalTrafficPolicy Local, and web sees ch55-outside's own address" \
  "kubectl -n ${ns} patch service web-np -p '{\"spec\":{\"externalTrafficPolicy\":\"Local\"}}'; test on the node that runs web" t3
check 4 "agent has internalTrafficPolicy Local, and client always reaches the agent on its own node (kbook-worker)" \
  "spec.internalTrafficPolicy: Local" t4
check 5 "cache has trafficDistribution PreferSameNode, its endpoints carry node hints, and each node reaches its own cache Pod" \
  "spec.trafficDistribution: PreferSameNode; check the hints with kubectl get endpointslices -o yaml; test from a node: docker exec kbook-worker curl http://<ClusterIP>/hostname" t5
check 6 "checkout's Pods wait 15 seconds in a preStop sleep and have a 45-second grace period, and both are ready endpoints" \
  "lifecycle.preStop.sleep.seconds: 15 on the container, terminationGracePeriodSeconds: 45 on the Pod template" t6
finish_checks
