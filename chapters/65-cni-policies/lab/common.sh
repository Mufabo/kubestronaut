# shellcheck shell=bash
# shellcheck disable=SC2034  # the names are used by the scripts that source this file
# Shared names and helpers for the Chapter 65 lab. Sourced by the lab scripts.
NAMESPACES=(ch65-shop ch65-ops ch65-dev)
OUTSIDE=(ch65-partner ch65-other ch65-files ch65-metadata)
PARTNER_IP=172.18.65.10
OTHER_IP=172.18.65.20
FILES_IP=172.18.65.30
METADATA_IP=172.18.65.254

# http_status <ns>/<deployment> [curl options...] <url>   the HTTP status a request
# from that Pod's shell container gets; 000 when nothing answers within 3 s
http_status() {
  local who="$1" out
  shift
  out="$(kubectl -n "${who%/*}" exec "deploy/${who#*/}" -c shell -- \
    curl -s -o /dev/null --max-time 3 -w '%{http_code}' "$@" 2>/dev/null)"
  if [[ "$out" =~ ^[0-9]{3}$ ]]; then echo "$out"; else echo 000; fi
}
# answers <ns>/<deployment> <url>   any HTTP answer at all
answers() { [[ "$(http_status "$@")" != 000 ]]; }
# resolves <ns>/<deployment> <name>   a DNS lookup from that Pod returns an address
resolves() {
  local out
  out="$(kubectl -n "${1%/*}" exec "deploy/${1#*/}" -c shell -- dig +short +time=2 +tries=1 "$2" 2>/dev/null)"
  [[ "$out" =~ [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ ]]
}
# forget_files   drop files.partner.example from every Cilium agent's DNS cache, so
# that only a lookup through the DNS proxy can teach Cilium its address again
forget_files() {
  local agent
  for agent in $(kubectl -n kube-system get pods -l k8s-app=cilium -o name); do
    kubectl -n kube-system exec "$agent" -c cilium-agent -- \
      cilium-dbg fqdn cache clean -f -p files.partner.example >/dev/null
  done
}
