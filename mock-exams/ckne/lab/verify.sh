#!/usr/bin/env bash
# Score the CKNE simulator. Read-only. One check per question (all or nothing),
# then the weighted score against the pass mark. The checks are in common.sh.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

check_weighted 1 5 "Cilium's MTU is 1400 on every node and in the web Pods of ckne-core, which still answer probe" \
  "helm upgrade with --reuse-values and the value MTU, then restart the agents (the cilium DaemonSet)" q1
check_weighted 2 5 "${COURSE}/2/destination and 2/source: where beacon's datagrams go, and the address they leave kbook-worker with" \
  "tcpdump in sniffer (kbook-worker's own network): -i any udp shows both sides of the masquerading; eth0 shows what leaves" q2
check_weighted 3 5 "ckne-core: report reaches db by name, with no entry for db in its /etc/hosts" \
  "dig and curl disagree: curl reads /etc/hosts first, and hostAliases in the Pod template writes that file" q3
check_weighted 4 6 "ckne-shop: the Service warehouse has no selector, and its only endpoint is 172.18.120.20:8080" \
  "a Service without a selector plus an EndpointSlice labelled kubernetes.io/service-name; the port names must match" q4
check_weighted 5 6 "ckne-shop: only the three quotes Pods are behind the Service quotes, and twenty requests in a row reach them" \
  "kubectl get endpointslices shows one Pod too many: compare the Service's selector with the Pods' labels" q5
check_weighted 6 6 "every CoreDNS replica answers corp.test through corp-dns, vpn.corp.test with 192.0.2.99, and cluster names" \
  "the forward address is not corp-dns's ClusterIP; a hosts block with fallthrough in the same server block adds the name" q6
check_weighted 7 7 "shop.ckne.test reaches storefront through edge, which keeps its namespace selector; preview.ckne.test reaches preview with the header x-preview: true" \
  "the Route's status says NotAllowedByListeners: label the namespace; a RequestHeaderModifier filter sets the header" q7
check_weighted 8 7 "every node has a BGP session with ckne-router, which has a route to each Pod CIDR; ckne-client reaches dash at its Pod address" \
  "the router expects AS 65120; the peer config asks for advertisements labelled advertise: ckne" q8
check_weighted 9 6 "ckne-client reaches kiosk at its LoadBalancer address, and only kbook-worker2 answers ARP for it; ckne-lan keeps its Service selector" \
  "the policy names interfaces the nodes do not have; its nodeSelector can match kubernetes.io/hostname" q9
check_weighted 10 7 "every Pod of ckne-pay reaches the bank from 172.18.120.50 through kbook-worker2 and the monitor from its own node" \
  "label the node; one selector with io.kubernetes.pod.namespace; destinationCIDRs, excludedCIDRs, and egressIP" q10
check_weighted 11 6 "ckne-ledger: one NetworkPolicy ledger: clerk on 8080, monitor of ckne-ops on 9090, out to the bank and DNS only" \
  "namespaceSelector and podSelector in one from entry; ipBlock for the bank; DNS to kube-dns on port 53, UDP and TCP" q11
check_weighted 12 6 "ckne-sync: sync-egress lets sync reach api.partner.test by name, its own namespace, and DNS, and nothing else" \
  "a DNS rule (rules.dns) on the way to kube-dns, toFQDNs with matchName, and toEndpoints for the namespace" q12
check_weighted 13 6 "WireGuard, with node encryption: requests between Pods and between the workers cross kbook-worker's eth0 encrypted" \
  "encryption.enabled, encryption.type=wireguard, and encryption.nodeEncryption, then restart the agents" q13
check_weighted 14 7 "portal.ckne.test over HTTPS with portal-tls from ckne-certs (one ReferenceGrant for that Secret); HTTP answers 301 to HTTPS" \
  "certificateRefs with a namespace needs a ReferenceGrant there; attach the Routes to one listener each with sectionName" q14
check_weighted 15 5 "${COURSE}/15/workload, 15/status, and 15/client: which server answers with a 5xx, with which status, and to whom" \
  "curl localhost:9965/metrics on every node (docker exec) and look at hubble_http_requests_total and its status label" q15
check_weighted 16 5 "${COURSE}/16/client and 16/path: who sends DELETE requests in ckne-apps, and for which path" \
  "hubble observe --server <relay>:80 --namespace ckne-apps --protocol http --http-method DELETE" q16
check_weighted 17 5 "${COURSE}/17/client and 17/port: who still uses the NetworkPolicy legacy-access, and on which port" \
  "hubble observe --type policy-verdict --print-policy-names --to-label app=archive" q17

echo
report_elapsed "${STATE}/start" "$EXAM_MINUTES"
KBOOK_PASS_PERCENT=$EXAM_PASS_PERCENT finish_checks
