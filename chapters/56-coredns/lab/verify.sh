#!/usr/bin/env bash
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

ns=$LAB_NS
# The checks ask every CoreDNS replica directly: each one reloads the Corefile
# on its own schedule, and every Pod's queries can reach either of them.
# ask <server> <name>   the IPv4 addresses the server answers for the name
ask() {
  kubectl -n "$ns" exec client -- dig +short +time=2 +tries=1 "@$1" "$2" 2>/dev/null | grep -E '^[0-9.]+$' | sort | xargs
}
# every_replica <name> <answer>   every CoreDNS replica answers the name with exactly that
every_replica() {
  local n=0 name ip
  while read -r name ip; do
    [[ -n "$ip" && "$(ask "$ip" "$1")" == "$2" ]] || return 1
    n=$((n + 1))
  done < <(coredns_pods)
  ((n > 0))
}
cluster_ip() { kubectl -n "$ns" get service "$1" -o jsonpath='{.spec.clusterIP}' 2>/dev/null; }
# corp_forward   the forward target of the Corefile's server block for corp.example
corp_forward() {
  corefile | python3 -c '
import re, sys
text, depth, inside = sys.stdin.read(), 0, False
for line in text.splitlines():
    s = line.strip()
    if depth == 0 and re.match(r"corp\.example\.?(:53)?\s*\{$", s):
        inside = True
    if inside and depth >= 1:
        m = re.match(r"forward\s+\.\s+(\S+)", s)
        if m:
            print(m.group(1).removeprefix("dns://").removesuffix(":53"))
    depth += s.count("{") - s.count("}")
    if depth == 0:
        inside = False'
}
# rewritten <server> <svc>   the server answers <svc>.shop.internal with the Service's
# ClusterIP, under the name that was asked
rewritten() {
  local got
  got="$(kubectl -n "$ns" exec client -- dig +noall +answer +time=2 +tries=1 "@$1" "$2.shop.internal" 2>/dev/null | awk '$4 == "A" {print $1, $5}')"
  [[ "$got" == "$2.shop.internal. $(cluster_ip "$2")" ]]
}

t1() {
  every_replica legacy-db.corp.internal 10.10.10.10 &&
    every_replica kubernetes.default.svc.cluster.local "$(kubectl get service kubernetes -o jsonpath='{.spec.clusterIP}')"
}
t2() {
  local corp; corp="$(cluster_ip corp-dns)"
  [[ -n "$corp" && " $(corp_forward | xargs) " == *" ${corp} "* ]] &&
    every_replica api.corp.example 192.0.2.10 && every_replica www.corp.example 192.0.2.11
}
t3() {
  local name ip n=0
  while read -r name ip; do
    rewritten "$ip" cart && rewritten "$ip" pay || return 1
    n=$((n + 1))
  done < <(coredns_pods)
  ((n > 0))
}
t4() {
  local conf
  [[ "$(kubectl -n "$ns" get pod tool -o jsonpath='{.spec.dnsPolicy} {.status.phase}' 2>/dev/null)" == "None Running" ]] || return 1
  conf="$(kubectl -n "$ns" exec tool -- cat /etc/resolv.conf 2>/dev/null)"
  [[ "$(awk '$1 == "nameserver" {print $2}' <<<"$conf" | xargs)" == 10.96.0.10 ]] &&
    [[ "$(awk '$1 == "search" {$1 = ""; print}' <<<"$conf" | xargs)" == "${ns}.svc.cluster.local svc.cluster.local corp.example" ]] &&
    [[ " $(awk '$1 == "options" {$1 = ""; print}' <<<"$conf" | xargs) " == *" ndots:2 "* ]]
}
t5() {
  local name ip q n=0
  while read -r name ip; do
    [[ -n "$ip" ]] || return 1
    q="log-check-${RANDOM}${RANDOM}.${ns}.svc.cluster.local"
    ask "$ip" "$q" >/dev/null
    [[ "$(kubectl -n kube-system logs "$name" --since=2m 2>/dev/null | grep -c "$q")" -ge 1 ]] || return 1
    n=$((n + 1))
  done < <(coredns_pods)
  ((n > 0))
}

check 1 "every CoreDNS replica answers legacy-db.corp.internal with 10.10.10.10, and still answers cluster names" \
  "The hosts plugin in the .:53 block, with fallthrough; CoreDNS reloads within two minutes, or restart it: kubectl -n kube-system rollout restart deployment coredns" t1
check 2 "the Corefile forwards the zone corp.example to corp-dns's ClusterIP, and every replica answers api and www.corp.example" \
  "A server block of its own: corp.example:53 { forward . <ClusterIP of corp-dns> }" t2
check 3 "every replica answers cart.shop.internal and pay.shop.internal with those Services' ClusterIPs, under the .shop.internal names" \
  "rewrite name regex (.+)\\.shop\\.internal\\.\$ {1}.${ns}.svc.cluster.local. answer auto" t3
check 4 "Pod tool (dnsPolicy None) runs with nameserver 10.96.0.10, search ${ns}.svc.cluster.local svc.cluster.local corp.example, and ndots:2" \
  "spec.dnsPolicy: None with spec.dnsConfig: nameservers, searches, options [{name: ndots, value: \"2\"}]" t4
check 5 "every CoreDNS replica logs the queries it answers" \
  "Add the log plugin to the .:53 block; read the logs with kubectl -n kube-system logs -l k8s-app=kube-dns" t5
finish_checks
