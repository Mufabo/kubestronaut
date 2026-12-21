#!/usr/bin/env bash
# Score the second CKNE simulator. Read-only. One check per question (all or
# nothing), then the weighted score against the pass mark. The checks are in
# common.sh.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
require_cluster2

check_weighted 1 5 "${COURSE}/1/node, 1/pod, and 1/room: whose address the ticket shows, and how many nodes that cluster has room for" \
  "kubectl get pods -A -o wide in both clusters; the controller manager's --cluster-cidr and the size of a node's podCIDR" q1
check_weighted 2 5 "c2-plant: meters hands out 192.168.80.10 to .19, and all three meter Pods run with an address on net1" \
  "kubectl describe the waiting Pod: host-local has no address left; the range is in the NetworkAttachmentDefinition's config" q2
check_weighted 3 5 "c2-store: uploader reaches store on port 80 and still not on 9090; harden stays, and no policy was added" \
  "no policy selects uploader: its init container writes iptables rules, and the socket hook has already made port 80 into 8080" q3
check_weighted 4 6 "${COURSE}/4/wire-a, 4/wire-b, 4/coverage-a, and 4/coverage-b: where probe's packets to echo go in each cluster, and why" \
  "tcpdump -ni eth0 in probe while it asks echo; cilium-dbg status --verbose shows Socket LB Coverage" q4
check_weighted 5 5 "c2-quorum: all three members of quorum are ready; the Service stays headless and the StatefulSet as it was" \
  "kubectl logs: a member waits for its peers' DNS names, and a headless Service has names only for ready Pods: publishNotReadyAddresses" q5
check_weighted 6 7 "shop.c2.test through front: /api without the prefix to api, exactly /old redirected to /new with 301, the rest to site" \
  "one HTTPRoute in c2-web with three rules: URLRewrite with ReplacePrefixMatch, RequestRedirect with ReplaceFullPath" q6
check_weighted 7 7 "every CoreDNS replica of kbook2 answers <name>.legacy.corp with the Service <name> of c2-legacy, under the asked name" \
  "rewrite name suffix .legacy.corp .c2-legacy.svc.cluster.local answer auto, in the server block of the Corefile" q7
check_weighted 8 7 "c2-shop: probe in kbook gets stock from both clusters, probe in kbook2 only from its own" \
  "a global Service joins ports by name: the two Services name theirs differently; service.cilium.io/affinity: local" q8
check_weighted 9 6 "probe in kbook reaches reports.c2-data.svc.clusterset.local, exported from kbook2 and not a global Service" \
  "a ServiceExport in kbook2; the ServiceImport appears only where the namespace exists, so create c2-data in kbook" q9
check_weighted 10 7 "c2-llm: the pool chat selects its model servers on port 8000, and the Route chat sends four requests in five to it, one to chat-v2" \
  "kubectl get pods --show-labels and the containers' port against the pool's selector and targetPorts; weight on backendRefs" q10
check_weighted 11 7 "c2-clinic: doctor reads and writes /patients/, nurse reads it, c2-audit reads /audit, nobody gets /patients/sealed/, all else is refused" \
  "one ALLOW policy with three rules (principals, namespaces, methods, paths) and one DENY policy for the sealed paths" q11
check_weighted 12 6 "c2-vault: the reporters of both clusters reach vault, the strangers of neither; the NetworkPolicy vault is as it was" \
  "a selector matches only Pods of its own cluster: a CiliumNetworkPolicy with the label io.cilium.k8s.policy.cluster: kbook2" q12
check_weighted 13 6 "c2-pay: only mutual TLS, except ledger's port 9090, which probe still reaches; teller reaches both ports" \
  "a namespace-wide PeerAuthentication, one for ledger with portLevelMtls, and a DestinationRule that switches TLS off" q13
check_weighted 14 6 "archive.c2.test through front: the Gateway speaks TLS to archive and checks its certificate (BackendTLSPolicy archive)" \
  "targetRefs the Service, validation.hostname archive.c2.internal, caCertificateRefs the ConfigMap archive-ca" q14
check_weighted 15 5 "c2-quotes: the Telemetry tracing samples every request for c2-jaeger; ${COURSE}/15/caller and 15/calls" \
  "tracing with providers and randomSamplingPercentage: 100; then count the rates spans of one trace in Jaeger" q15
check_weighted 16 5 "${COURSE}/16/busiest, 16/failing, and 16/status: what fx's sidecar counts for the three desks" \
  "curl <fx's Pod address>:15020/stats/prometheus from probe: istio_requests_total by source_workload and response_code" q16
check_weighted 17 5 "${COURSE}/17/visitor and 17/port: who in kbook2 knocks at a port of vault that is not its HTTP port" \
  "hubble observe --to-pod c2-vault/<vault Pod> --verdict DROPPED in the Cilium agent on vault's node" q17

echo
report_elapsed "${STATE}/start" "$EXAM_MINUTES"
KBOOK_PASS_PERCENT=$EXAM_PASS_PERCENT finish_checks
