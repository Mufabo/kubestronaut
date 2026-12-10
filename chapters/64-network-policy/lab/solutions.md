# Chapter 64 lab: solutions

Test from the Pods themselves, for example
`kubectl -n ch64-shop exec deploy/web -c shell -- curl -s -m 2 http://api/hostname`.

## Task 1: Lock the shop

```bash
kubectl -n ch64-shop apply -f - <<'YAML'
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
YAML
for d in web api db stranger; do
  kubectl -n ch64-shop exec deploy/$d -c shell -- dig +short kubernetes.default.svc.cluster.local
done
kubectl -n ch64-shop exec deploy/stranger -c shell -- curl -s -m 2 http://web/hostname; echo "exit $?"
```

The two selectors share one item: CoreDNS Pods in `kube-system`, not every
Pod there. `stranger` times out (exit 28).

## Task 2: Three tiers

```bash
kubectl -n ch64-shop apply -f - <<'YAML'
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
YAML
kubectl -n ch64-shop exec deploy/web -c shell -- curl -s -m 2 http://api/hostname; echo
kubectl -n ch64-shop exec deploy/api -c shell -- curl -s -m 2 http://db/hostname; echo
```

Each flow has an egress rule at the caller and an ingress rule at the callee,
on the Pods' ports (8080 and 5432), not the Services' port 80.

## Task 3: The monitor scrapes the shop

```bash
kubectl -n ch64-shop apply -f - <<'YAML'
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
YAML
for s in web api db; do
  kubectl -n ch64-ops exec deploy/monitor -c shell -- curl -s -m 2 http://$s.ch64-shop/hostname; echo
done
```

One peer with both selectors: monitor Pods in `ch64-ops` only. The named
port `http` is 8080 on web and api and 5432 on db. The `ch64-ops` Pods need
no egress rule, because no policy selects them.

## Task 4: The partners outside

```bash
kubectl -n ch64-shop apply -f - <<'YAML'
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
kubectl -n ch64-shop exec deploy/api -c shell -- curl -s -m 2 http://172.18.64.10:8080/clientip; echo
kubectl -n ch64-shop exec deploy/api -c shell -- curl -s -m 2 http://172.18.64.20:8080/clientip; echo "exit $?"
```

Before this task, nothing isolated api for egress, so it could reach both
servers; this policy isolates it and allows only the partners.

## Task 5: Reports cannot reach the api

```bash
kubectl -n ch64-shop describe networkpolicy api-reports
kubectl get namespace ch64-ops --show-labels
kubectl -n ch64-shop patch networkpolicy api-reports --type=json -p '[
  {"op": "replace", "path": "/spec/ingress/0/from/0/namespaceSelector/matchLabels", "value": {"kubernetes.io/metadata.name": "ch64-ops"}},
  {"op": "replace", "path": "/spec/ingress/0/ports/0/port", "value": 8080}]'
kubectl -n ch64-ops exec deploy/reports -c shell -- curl -s -m 2 http://api.ch64-shop/hostname; echo
```

Two faults. The namespace selector asked for a label `name: ch64-ops` that
the namespace does not have; `kubernetes.io/metadata.name` is the label every
namespace has. And port 80 is the Service's port; the policy sees the api
Pod's port, 8080 (or `http`). `intruder` stays out, because the Pod selector
in the same peer still requires `app: reports`.
