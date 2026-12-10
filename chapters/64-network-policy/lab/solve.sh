#!/usr/bin/env bash
# Reference solution for the Chapter 64 lab.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

kubectl -n ch64-shop apply -f - >/dev/null <<'YAML'
# Task 1: deny everything, then let DNS out to CoreDNS only.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
---
# Task 2: web -> api -> db, each flow at both ends.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: web-egress
spec:
  podSelector:
    matchLabels: {app: web}
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: api}
      ports:
        - port: http
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: api-ingress
spec:
  podSelector:
    matchLabels: {app: api}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: web}
      ports:
        - port: http
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: api-egress
spec:
  podSelector:
    matchLabels: {app: api}
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: db}
      ports:
        - protocol: TCP
          port: 5432
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: db-ingress
spec:
  podSelector:
    matchLabels: {app: db}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: api}
      ports:
        - protocol: TCP
          port: 5432
---
# Task 3: the monitor in ch64-ops (and only it) on every Pod's http port.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-monitor
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: ch64-ops
          podSelector:
            matchLabels: {app: monitor}
      ports:
        - port: http
---
# Task 4: the partners' network, without 172.18.64.20.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: api-partners
spec:
  podSelector:
    matchLabels: {app: api}
  policyTypes: ["Egress"]
  egress:
    - to:
        - ipBlock:
            cidr: 172.18.64.0/24
            except: ["172.18.64.20/32"]
      ports:
        - protocol: TCP
          port: 8080
YAML
# Task 5: the namespace has no label name=ch64-ops, and port 80 is the Service's.
kubectl -n ch64-shop patch networkpolicy api-reports --type=json -p '[
  {"op": "replace", "path": "/spec/ingress/0/from/0/namespaceSelector/matchLabels", "value": {"kubernetes.io/metadata.name": "ch64-ops"}},
  {"op": "replace", "path": "/spec/ingress/0/ports/0/port", "value": 8080}]' >/dev/null

settled() { reach ch64-shop/web api && reach ch64-ops/reports api && ! reach ch64-shop/stranger web; }
wait_for "the policies to take effect" 60 settled
