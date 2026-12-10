# Chapter 61 lab: solutions

Try each task before reading its solution.

## Task 1: Into the mesh

```bash
kubectl label namespace ch61-shop istio-injection=enabled
kubectl -n ch61-shop rollout restart deployment
kubectl -n ch61-shop rollout status deployment client
kubectl -n ch61-shop get pods
```

Wait until the old Pods are gone and all five new ones are `2/2`. The label
alone changes nothing: sidecars are added when a Pod is created.

## Tasks 2 and 3: A canary for web, with a deadline

```bash
kubectl -n ch61-shop apply -f - <<'YAML'
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: web
spec:
  host: web
  subsets:
    - name: v1
      labels: {version: v1}
    - name: v2
      labels: {version: v2}
---
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: web
spec:
  hosts: [web]
  http:
    - timeout: 1s
      route:
        - destination: {host: web, subset: v1}
          weight: 80
        - destination: {host: web, subset: v2}
          weight: 20
YAML
for i in $(seq 20); do kubectl -n ch61-shop exec deploy/client -c main -- curl -s http://web/hostname; echo; done | sort | uniq -c
kubectl -n ch61-shop exec deploy/client -c main -- curl -s -o /dev/null -w '%{http_code} after %{time_total}s\n' 'http://web/shell?cmd=sleep%203'
```

The slow request ends with `504` after about a second.

## Task 4: Retries for flaky

```bash
kubectl -n ch61-shop apply -f - <<'YAML'
apiVersion: networking.istio.io/v1
kind: VirtualService
metadata:
  name: flaky
spec:
  hosts: [flaky]
  http:
    - retries:
        attempts: 3
        retryOn: 5xx
      route:
        - destination: {host: flaky}
YAML
for i in $(seq 10); do kubectl -n ch61-shop exec deploy/client -c main -- curl -s -o /dev/null -w '%{http_code}\n' http://flaky/hostname; done | sort | uniq -c
```

`flaky-bad`'s responses come back as `502`, which Istio's default retry
policy does not retry; `retryOn: 5xx` does, and the retry goes to
`flaky-good`.

## Task 5: Eject the broken endpoint

```bash
kubectl -n ch61-shop apply -f - <<'YAML'
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: flaky
spec:
  host: flaky
  trafficPolicy:
    outlierDetection:
      consecutive5xxErrors: 2
      interval: 1s
      baseEjectionTime: 60s
      maxEjectionPercent: 50
YAML
for i in $(seq 8); do kubectl -n ch61-shop exec deploy/client -c main -- curl -s -o /dev/null http://flaky/hostname; done
istioctl proxy-config endpoint deploy/client -n ch61-shop --cluster 'outbound|80||flaky.ch61-shop.svc.cluster.local'
kubectl -n ch61-shop get pods -l app=flaky -o wide
```

`flaky-bad`'s address shows `OUTLIER CHECK FAILED`. After 60 seconds without
traffic it returns, and the next two failures eject it again (for longer).

## Task 6: Ambient, with a deadline

```bash
kubectl label namespace ch61-amb istio.io/dataplane-mode=ambient
istioctl waypoint apply -n ch61-amb --enroll-namespace --wait
kubectl -n ch61-amb apply -f - <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: web
spec:
  parentRefs:
    - group: ""
      kind: Service
      name: web
      port: 80
  rules:
    - timeouts:
        request: 1s
      backendRefs:
        - name: web
          port: 80
YAML
kubectl -n ch61-amb get httproute web -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} {end}'; echo
kubectl -n ch61-amb exec deploy/client -c main -- curl -s -o /dev/null -w '%{http_code} after %{time_total}s\n' 'http://web/shell?cmd=sleep%203'
```

No restart: the Pods keep `1/1`, and ztunnel takes over their traffic. The
waypoint (`kubectl -n ch61-amb get gateway waypoint`) applies the timeout.
