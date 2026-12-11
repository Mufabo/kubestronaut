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

check 1 "catalog, which no other policy opens, answers web and tester with 403" \
  "one AuthorizationPolicy with an empty spec in ch68-shop: it selects every workload there and allows nothing" t1
check 2 "api answers web's GET /hostname and GET /echo, and gives 403 to web's POST /echo and GET /clientip, to checkout, and to tester" \
  "principals are cluster.local/ns/<namespace>/sa/<service account>; methods and paths go in to.operation" t2
check 3 "checkout's POST to orders gets 200, and web's and tester's get 403" \
  "compare the policy's ports with the port orders' container listens on: the sidecar sees the connection after the Service" t3
check 4 "reports answers outsider with finance.jwt (200), refuses staff.jwt and no token (403), and rejects forged.jwt and expired.jwt (401)" \
  "a RequestAuthentication with the issuer and jwks.json, and an AuthorizationPolicy with requestPrincipals and a when on request.auth.claims[groups]" t4
check 5 "every CiliumNetworkPolicy rule that lets teller into vault requires authentication; teller gets 200, intruder no answer, and the agent on kbook-worker2 lists vault and teller as authenticated" \
  "authentication: {mode: required} on the rule; cilium-dbg bpf auth list in the agent on kbook-worker2" t5
finish_checks
