#!/usr/bin/env bash
# Reference solution for every task of the Chapter 65 lab.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

kubectl -n ch65-shop apply -f - >/dev/null <<'YAML'
# Task 1: only GET /hostname and GET /echo (with any query string) from web.
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: api-http
spec:
  endpointSelector:
    matchLabels:
      app: api
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: web
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
          rules:
            http:
              - method: GET
                path: /hostname
              - method: GET
                path: '/echo(\?.*)?'
---
# Task 2: DNS through the proxy, then the partner by name.
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: api-egress
spec:
  endpointSelector:
    matchLabels:
      app: api
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: kube-dns
      toPorts:
        - ports:
            - port: "53"
              protocol: ANY
          rules:
            dns:
              - matchPattern: "*"
    - toFQDNs:
        - matchName: api.partner.example
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
YAML
kubectl -n ch65-ops apply -f - >/dev/null <<'YAML'
# Task 3: DNS, then the API server by its entity (an address rule cannot match it).
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: backup-egress
spec:
  endpointSelector:
    matchLabels:
      app: backup
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s:k8s-app: kube-dns
      toPorts:
        - ports:
            - port: "53"
              protocol: ANY
    - toEntities:
        - kube-apiserver
      toPorts:
        - ports:
            - port: "6443"
              protocol: TCP
YAML
kubectl apply -f - >/dev/null <<'YAML'
# Task 4: a deny that wins over any allow, without default deny for the rest.
apiVersion: cilium.io/v2
kind: CiliumClusterwideNetworkPolicy
metadata:
  name: block-metadata
spec:
  endpointSelector:
    matchExpressions:
      - key: k8s:io.kubernetes.pod.namespace
        operator: In
        values: [ch65-shop, ch65-ops]
  enableDefaultDeny:
    egress: false
  egressDeny:
    - toCIDR:
        - 172.18.65.254/32
YAML
# Task 5: without a dns rule the lookups bypass the DNS proxy, so Cilium never
# learns the file server's address.
kubectl -n ch65-ops patch ciliumnetworkpolicy reports-egress --type=json \
  -p '[{"op": "add", "path": "/spec/egress/0/toPorts/0/rules", "value": {"dns": [{"matchPattern": "*"}]}}]' >/dev/null

settled() {
  [[ "$(http_status ch65-shop/web 'http://api/echo?msg=hi')" == 200 ]] &&
    [[ "$(http_status ch65-shop/web http://api/clientip)" == 403 ]] &&
    answers ch65-shop/api http://api.partner.example:8080/hostname &&
    ! answers ch65-ops/monitor "http://${METADATA_IP}:8080/hostname" &&
    answers ch65-ops/reports http://files.partner.example:8080/hostname
}
wait_for "the policies to take effect" 90 settled
