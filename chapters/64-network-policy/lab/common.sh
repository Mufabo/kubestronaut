# shellcheck shell=bash
# shellcheck disable=SC2034  # the names are used by the scripts that source this file
# Shared names and helpers for the Chapter 64 lab. Sourced by the lab scripts.
NAMESPACES=(ch64-shop ch64-ops ch64-dev)
OUTSIDE=(ch64-partner ch64-other)
PARTNER_IP=172.18.64.10
OTHER_IP=172.18.64.20

# reach <ns>/<deployment> <service>   an HTTP request from that Pod's shell
# container to the Service's ClusterIP in ch64-shop gets an answer (3 s)
reach() {
  local ip
  ip="$(kubectl -n ch64-shop get service "$2" -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
  [[ -n "$ip" ]] && kubectl -n "${1%/*}" exec "deploy/${1#*/}" -c shell -- curl -s -o /dev/null --max-time 3 "http://${ip}/" >/dev/null 2>&1
}
# reach_url <ns>/<deployment> <url>
reach_url() { kubectl -n "${1%/*}" exec "deploy/${1#*/}" -c shell -- curl -s -o /dev/null --max-time 3 "$2" >/dev/null 2>&1; }
# resolves <ns>/<deployment> <name>   a DNS lookup from that Pod returns an address
resolves() {
  local out
  out="$(kubectl -n "${1%/*}" exec "deploy/${1#*/}" -c shell -- dig +short +time=2 +tries=1 "$2" 2>/dev/null)"
  [[ "$out" =~ [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ ]]
}
