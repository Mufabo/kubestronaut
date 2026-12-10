# Chapter 65 lab: solutions

Test from the Pods themselves, for example
`kubectl -n ch65-shop exec deploy/web -c shell -- curl -s -m 2 -w ' %{http_code}\n' http://api/clientip`.
A policy reports `VALID True` as soon as it parses; give the agents a second
or two before testing.

## Task 1: Only some requests reach the api

```bash
kubectl -n ch65-shop apply -f - <<'YAML'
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
YAML
for p in /hostname "/echo?msg=hi" /clientip; do
  kubectl -n ch65-shop exec deploy/web -c shell -- curl -s -o /dev/null -m 2 -w "$p %{http_code}\n" "http://api$p"
done
```

The path is a regular expression that must match the whole path, query
string included, so `/echo` alone would refuse `/echo?msg=hi`. The port is the
Pod's (8080), not the Service's. `stranger` is not in any rule, so its
connections are dropped before they reach Envoy.

## Task 2: The partner, and nothing else outside

```bash
kubectl -n ch65-shop apply -f - <<'YAML'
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
kubectl -n ch65-shop exec deploy/api -c shell -- curl -s -m 2 http://api.partner.example:8080/hostname; echo
```

The `dns` rule sends api's lookups through Cilium's DNS proxy, which records
the partner's address for the `toFQDNs` rule. `matchPattern: "*"` keeps
cluster names resolvable.

## Task 3: Backups talk to the API server

```bash
kubectl -n ch65-ops apply -f - <<'YAML'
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
kubectl -n ch65-ops exec deploy/backup -c shell -- curl -sk -m 2 https://kubernetes.default.svc/version
```

The `kubernetes` Service (port 443) sends to the API server on 6443, and the
policy sees the translated destination. A `toCIDR` with the control plane's
address would not match: Cilium knows that address as the entity
`kube-apiserver`.

## Task 4: No metadata service for the shop

```bash
kubectl apply -f - <<'YAML'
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
kubectl -n ch65-ops exec deploy/monitor -c shell -- curl -s -m 2 http://172.18.65.254:8080/hostname; echo "exit $?"
```

The deny wins over `monitor-egress`. Without `enableDefaultDeny`, the policy
would isolate every selected Pod for egress, and `stranger` would lose the
partner (and DNS). Without the namespace selector, it would select every Pod
in the cluster, `ch65-dev` included.

## Task 5: Reports cannot reach the file server

```bash
kubectl -n ch65-ops get ciliumnetworkpolicy reports-egress -o yaml
kubectl -n ch65-ops patch ciliumnetworkpolicy reports-egress --type=json \
  -p '[{"op": "add", "path": "/spec/egress/0/toPorts/0/rules", "value": {"dns": [{"matchPattern": "*"}]}}]'
kubectl -n ch65-ops exec deploy/reports -c shell -- curl -s -m 2 http://files.partner.example:8080/hostname; echo
```

The rule for port 53 had no `dns` section, so the lookups went straight to
CoreDNS: the name resolved, but Cilium never learned its address, and the
`toFQDNs` rule matched nothing. `hubble observe --type l7 --from-pod
ch65-ops/reports` shows no DNS records until the fix.
