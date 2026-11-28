# shellcheck shell=bash
# shellcheck disable=SC2034  # variables are used by the sourcing scripts
# Shared by the Chapter 60 lab scripts. The lab adds an address to one node
# (kbook-worker2) and the reader labels nodes, so every script can undo both.
GW_NODE="${CLUSTER_NAME}-worker2"
EGRESS_IP=172.18.60.50
PARTNER=ch60-partner
PARTNER_IP=172.18.60.100
MONITOR=ch60-monitor
MONITOR_IP=172.18.60.101

undo_cluster_changes() {
  local n
  kubectl delete ciliumegressgatewaypolicies.cilium.io billing-egress reports-egress --ignore-not-found >/dev/null
  for n in $(kind_nodes); do kubectl label node "$n" egress-gateway- >/dev/null 2>&1 || true; done
  node_exec "$GW_NODE" ip address del "${EGRESS_IP}/16" dev eth0 2>/dev/null || true
  docker rm -f "$PARTNER" "$MONITOR" >/dev/null 2>&1 || true
}
# seen_by <server ip> <ns> <pod>   the source address the server sees from the Pod
seen_by() {
  local got
  got="$(kubectl -n "$2" exec "$3" -- curl -s -m 3 "http://${1}:8080/clientip" 2>/dev/null)"
  printf '%s' "${got%:*}"
}
node_ip() { kubectl get node "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null; }
