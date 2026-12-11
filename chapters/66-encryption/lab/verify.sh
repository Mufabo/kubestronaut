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

check 1 "every Cilium agent encrypts with WireGuard, and client's request to server crosses kbook-worker's eth0 only inside it (UDP 51871)" \
  "helm upgrade with encryption.enabled and encryption.type, restart the agents, then give it a minute or two: the first requests can still cross in plain text" t1
check 2 "a request from sniffer (kbook-worker's own network) to node-server (kbook-worker2:9066) crosses only inside WireGuard" \
  "encryption.nodeEncryption, then restart the agents; host-to-host traffic follows a minute or two later" t2
check 3 "${LAB_ANSWERS}/wire.txt has tcpdump lines of UDP 51871 between the workers, and ${LAB_ANSWERS}/peer-key holds kbook-worker2's WireGuard public key" \
  "tcpdump -nn on eth0 in sniffer, written to the file without -A; the key is an annotation on kbook-worker2's CiliumNode" t3
check 4 "client, accounts, and ledger run Istio sidecars; accounts sees client's SPIFFE identity, and outsider gets no answer from accounts" \
  "label the namespace for injection, restart the Deployments, and a PeerAuthentication with mode STRICT" t4
check 5 "ledger sees client's SPIFFE identity, and outsider gets no answer from ledger" \
  "istioctl x describe pod shows ledger's effective mTLS mode, port by port" t5
finish_checks
