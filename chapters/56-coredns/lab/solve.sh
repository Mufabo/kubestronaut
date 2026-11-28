#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster
ns=$LAB_NS
corp="$(kubectl -n "$ns" get service corp-dns -o jsonpath='{.spec.clusterIP}')"

# Tasks 1, 3, and 5 go into the .:53 server block, after "ready"; task 2 is a
# server block of its own. (The order of plugins inside a block does not
# matter: CoreDNS runs them in a fixed order.)
new="$(mktemp)"
trap 'rm -f "$new"' EXIT
corefile | NS="$ns" CORP="$corp" python3 -c '
import os, sys
ns, corp = os.environ["NS"], os.environ["CORP"]
out = []
for line in sys.stdin.read().rstrip("\n").splitlines():
    out.append(line)
    if line.strip() == "ready":
        out += ["    log",
                "    hosts {",
                "       10.10.10.10 legacy-db.corp.internal",
                "       fallthrough",
                "    }",
                "    rewrite name regex (.+)\\.shop\\.internal\\.$ {1}.%s.svc.cluster.local. answer auto" % ns]
out += ["corp.example:53 {", "    errors", "    cache 30", "    forward . %s" % corp, "}"]
print("\n".join(out))' > "$new"
kubectl -n kube-system create configmap coredns --from-file=Corefile="$new" \
  --dry-run=client -o yaml | kubectl replace -f - >/dev/null
# Do not wait up to two minutes for the reload plugin: restart CoreDNS.
kubectl -n kube-system rollout restart deployment coredns >/dev/null
kubectl -n kube-system rollout status deployment coredns --timeout=180s >/dev/null
old_gone() { [[ "$(coredns_pods | wc -l)" -eq "$(kubectl -n kube-system get pods -l k8s-app=kube-dns -o name | wc -l)" ]]; }
wait_for "the old CoreDNS Pods to be gone" 120 old_gone

# Task 4: a Pod with its own resolver configuration.
kubectl -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: tool
spec:
  terminationGracePeriodSeconds: 0
  dnsPolicy: None
  dnsConfig:
    nameservers: ["10.96.0.10"]
    searches: ["${ns}.svc.cluster.local", "svc.cluster.local", "corp.example"]
    options:
      - name: ndots
        value: "2"
  containers:
    - name: tool
      image: ${NETSHOOT_IMAGE}
      command: ["sleep", "infinity"]
YAML
kubectl -n "$ns" wait --for=condition=Ready pod/tool --timeout=120s >/dev/null
