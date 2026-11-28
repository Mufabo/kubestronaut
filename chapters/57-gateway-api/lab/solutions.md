# Chapter 57 lab: solutions

Try each task before reading its solution. Test from outside with
`docker exec ch57-outside curl -H 'Host: <name>' http://<address>/hostname`,
where `<address>` comes from `kubectl -n ch57-gateway get gateway shop`.

## Task 1: A Gateway

```bash
kubectl apply -f - <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: shop
  namespace: ch57-gateway
spec:
  gatewayClassName: cilium
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: All
YAML
kubectl -n ch57-gateway get gateway shop
```

`PROGRAMMED` turns `True` and `ADDRESS` shows an address from
`172.18.57.16/28` within a few seconds. Cilium created the Service
`cilium-gateway-shop` for it.

## Tasks 2 and 3: The storefront

One HTTPRoute with three rules. The `/beta` rule and the header rule are more
specific than the rule without matches, so they win when they match.

```bash
kubectl apply -f - <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: storefront
  namespace: ch57-gateway
spec:
  parentRefs:
    - name: shop
  hostnames: ["shop.example"]
  rules:
    - matches:
        - path: {type: PathPrefix, value: /beta}
      filters:
        - type: URLRewrite
          urlRewrite:
            path: {type: ReplacePrefixMatch, replacePrefixMatch: /}
      backendRefs:
        - {name: web-v2, port: 80}
    - matches:
        - headers:
            - {name: x-canary, value: "yes"}
      backendRefs:
        - {name: web-v2, port: 80}
    - backendRefs:
        - {name: web-v1, port: 80, weight: 90}
        - {name: web-v2, port: 80, weight: 10}
YAML
addr=$(kubectl -n ch57-gateway get gateway shop -o jsonpath='{.status.addresses[0].value}')
for i in $(seq 10); do docker exec ch57-outside curl -s -H 'Host: shop.example' http://$addr/hostname; echo; done | sort | uniq -c
docker exec ch57-outside curl -s -H 'Host: shop.example' -H 'x-canary: yes' http://$addr/hostname; echo
docker exec ch57-outside curl -s -H 'Host: shop.example' http://$addr/beta/hostname; echo
```

## Task 4: The old host name

```bash
kubectl apply -f - <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: legacy
  namespace: ch57-gateway
spec:
  parentRefs:
    - name: shop
  hostnames: ["old.shop.example"]
  rules:
    - filters:
        - type: RequestRedirect
          requestRedirect: {hostname: shop.example, statusCode: 301}
YAML
docker exec ch57-outside curl -s -i -H 'Host: old.shop.example' http://$addr/cart | head -2
```

## Tasks 5 and 6: Backends in ch57-backend

Both Routes live in `ch57-gateway` and name Services in `ch57-backend`, so
`ch57-backend` needs one ReferenceGrant that allows both Route kinds:

```bash
kubectl apply -f - <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: api
  namespace: ch57-gateway
spec:
  parentRefs:
    - name: shop
  hostnames: ["api.shop.example"]
  rules:
    - backendRefs:
        - {name: api, namespace: ch57-backend, port: 80}
---
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata:
  name: health
  namespace: ch57-gateway
spec:
  parentRefs:
    - name: shop
  hostnames: ["grpc.shop.example"]
  rules:
    - matches:
        - method: {service: grpc.health.v1.Health}
      backendRefs:
        - {name: grpc, namespace: ch57-backend, port: 5000}
---
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata:
  name: routes-from-gateway
  namespace: ch57-backend
spec:
  from:
    - {group: gateway.networking.k8s.io, kind: HTTPRoute, namespace: ch57-gateway}
    - {group: gateway.networking.k8s.io, kind: GRPCRoute, namespace: ch57-gateway}
  to:
    - {group: "", kind: Service}
YAML
kubectl -n ch57-gateway get httproute api -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
docker exec ch57-outside curl -s -H 'Host: api.shop.example' http://$addr/hostname; echo
docker exec ch57-outside grpcurl -plaintext -import-path /tmp -proto health.proto -authority grpc.shop.example $addr:80 grpc.health.v1.Health/Check
```

Without the grant, `ResolvedRefs` is `False` with reason `RefNotPermitted`, and
the Gateway answers HTTP 500 for `api.shop.example`.
