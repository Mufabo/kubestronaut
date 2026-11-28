# Part VII simulator: solutions

Read these after scoring. Every answer starts with
`kubectl config use-context p7-a`.

## Question 1 | A NodePort for the store

```bash
kubectl -n p7-store expose deployment store --name=store-np --type=NodePort --port=80 --target-port=8080 \
  --dry-run=client -o yaml > store-np.yaml
# edit store-np.yaml: add nodePort: 30070 under the port
kubectl apply -f store-np.yaml
for ip in $(kubectl get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}'); do
  docker exec p7-outside curl -s -m 3 http://$ip:30070/hostname; echo
done
```

Chapter 53.

## Question 2 | An address from a pool

```bash
kubectl apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: p7-pool
spec:
  blocks:
    - cidr: 172.18.70.0/29
YAML
kubectl -n p7-store expose deployment store --name=store-lb --type=LoadBalancer --port=80 --target-port=8080
kubectl -n p7-store get service store-lb      # EXTERNAL-IP from 172.18.70.0/29
kubectl -n p7-store get service store-lb -o jsonpath='{.status.loadBalancer.ingress[0].ip}' > /tmp/kbook/part7/2/ip
kubectl -n p7-store exec client -- curl -s http://$(cat /tmp/kbook/part7/2/ip)/hostname
```

`p7-gw-pool` has a `serviceSelector` for `p7-gw`, so only `p7-pool` can serve
`store-lb`. Chapter 53.

## Question 3 | Who handles Services

```bash
kubectl -n kube-system get pods -l k8s-app=kube-proxy -o name | wc -l > /tmp/kbook/part7/3/kube-proxy
kubectl -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName=kbook-worker -o name
kubectl -n p7-store get service inventory -o jsonpath='{.spec.clusterIP}'; echo
kubectl -n kube-system exec <cilium Pod> -c cilium-agent -- cilium-dbg service list | grep -A2 <ClusterIP>:80
```

The file gets `0`: Cilium replaces kube-proxy. Write the two `address:port`
backends after `=>`, without `/TCP`, one per line. Chapter 54.

## Question 4 | The api never gets ready

```bash
kubectl -n p7-api get events --field-selector reason=Unhealthy | tail -2
kubectl -n p7-api patch deployment api --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/port","value":8080}]'
kubectl -n p7-api rollout status deployment api
```

The probe asked port 9090. Chapter 55.

## Question 5 | The local agent

```bash
kubectl -n p7-node patch service node-agent -p '{"spec":{"internalTrafficPolicy":"Local"}}'
```

"Never one elsewhere" is a rule, not a preference, so `internalTrafficPolicy`,
not `trafficDistribution`. Chapter 55.

## Question 6 | The partner's DNS

```bash
kubectl -n p7-dns get service partner-dns       # its ClusterIP
kubectl -n kube-system get configmap coredns -o yaml > coredns-backup.yaml
kubectl -n kube-system edit configmap coredns
```

In the `.:53` block, after `ready`:

```text
    hosts {
       10.70.0.10 legacy.p7.internal
       fallthrough
    }
```

After the `.:53` block:

```text
partner.example:53 {
    errors
    cache 30
    forward . <ClusterIP of partner-dns>
}
```

```bash
kubectl -n kube-system rollout restart deployment coredns
kubectl -n kube-system rollout status deployment coredns
kubectl -n p7-store exec client -- dig +short api.partner.example legacy.p7.internal
```

The check asks every replica, so restart instead of waiting for `reload`.
Chapter 56.

## Question 7 | The edge Gateway

```bash
kubectl apply -f - <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: edge
  namespace: p7-gw
spec:
  gatewayClassName: cilium
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: All
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: shop
  namespace: p7-gw
spec:
  parentRefs:
    - name: edge
  hostnames: ["shop.p7.example"]
  rules:
    - matches:
        - path: {type: PathPrefix, value: /search}
      filters:
        - type: URLRewrite
          urlRewrite:
            path: {type: ReplacePrefixMatch, replacePrefixMatch: /}
      backendRefs:
        - {name: search, namespace: p7-api, port: 80}
    - backendRefs:
        - {name: store, namespace: p7-store, port: 80}
---
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: routes-from-p7-gw
  namespace: p7-api
spec:
  from:
    - {group: gateway.networking.k8s.io, kind: HTTPRoute, namespace: p7-gw}
  to:
    - {group: "", kind: Service}
---
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: routes-from-p7-gw
  namespace: p7-store
spec:
  from:
    - {group: gateway.networking.k8s.io, kind: HTTPRoute, namespace: p7-gw}
  to:
    - {group: "", kind: Service}
YAML
addr=$(kubectl -n p7-gw get gateway edge -o jsonpath='{.status.addresses[0].value}')
docker exec p7-outside curl -s -H 'Host: shop.p7.example' http://$addr/hostname; echo
docker exec p7-outside curl -s -H 'Host: shop.p7.example' http://$addr/search/hostname; echo
```

Both backends live outside `p7-gw`, so each namespace needs its own grant.
Chapter 57.

## Question 8 | Checkout is down

Three faults, one after another:

```bash
kubectl -n p7-shop get services -o wide
kubectl -n p7-shop get endpointslices
kubectl -n p7-shop get pods --show-labels
```

The selector is `app=chekout` (no endpoints, exit code 7). After fixing it,
the endpoints use port 9090, where nothing listens (still exit code 7). After
that, the connection times out: Hubble shows the policy drop.

```bash
kubectl -n p7-shop patch service checkout --type=json -p '[
  {"op":"replace","path":"/spec/selector","value":{"app":"checkout"}},
  {"op":"replace","path":"/spec/ports/0/targetPort","value":"http"}]'
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
kubectl -n kube-system exec ds/cilium -c cilium-agent -- \
  hubble observe --server $relay:80 --namespace p7-shop --verdict DROPPED --last 2 -o compact
kubectl -n p7-shop patch networkpolicy checkout-ingress --type=json -p '[{"op":"add","path":"/spec/ingress/-","value":
  {"from":[{"podSelector":{"matchLabels":{"app":"client"}}}],"ports":[{"protocol":"TCP","port":8080}]}}]'
kubectl -n p7-shop exec client -- curl -s -m 3 http://checkout/hostname; echo
kubectl -n p7-shop exec stranger -- curl -s -m 3 http://checkout/hostname; echo " exit $?"
```

Chapter 58.
