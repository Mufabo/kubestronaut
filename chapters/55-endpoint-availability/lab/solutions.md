# Chapter 55 lab: solutions

Try each task before reading its solution. Every command passes
`-n ch55-endpoints`.

## Task 1: Make api ready

```bash
kubectl -n ch55-endpoints get pods -l app=api
kubectl -n ch55-endpoints get events --field-selector reason=Unhealthy | grep api | tail -2
```

The Pods are `0/1` ready, and the events say why: the probe asks port 9090,
and nothing listens there (`connect: connection refused`). The container
listens on 8080. Point the probe there and wait for the new Pods:

```bash
kubectl -n ch55-endpoints patch deployment api --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/port","value":8080}]'
kubectl -n ch55-endpoints rollout status deployment api
kubectl -n ch55-endpoints get endpointslices -l kubernetes.io/service-name=api
kubectl -n ch55-endpoints exec client -- curl -s http://api/hostname; echo
```

`"value":"http"` works too: the container port is named `http`.

## Task 2: Let db find its peers

```bash
kubectl -n ch55-endpoints patch service db -p '{"spec":{"publishNotReadyAddresses":true}}'
kubectl -n ch55-endpoints get endpointslices -l kubernetes.io/service-name=db \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]} {.conditions}{"\n"}{end}'
kubectl -n ch55-endpoints exec client -- dig +short db.ch55-endpoints.svc.cluster.local
kubectl -n ch55-endpoints exec client -- dig +short db-0.db.ch55-endpoints.svc.cluster.local
```

Every endpoint is now `ready: true` (still `serving: false`), so CoreDNS
publishes all three and the per-Pod names. If `dig` still returns nothing,
CoreDNS is serving a cached negative answer; ask again within 30 seconds.

## Task 3: Keep the client's address

```bash
kubectl -n ch55-endpoints patch service web-np -p '{"spec":{"externalTrafficPolicy":"Local"}}'
kubectl -n ch55-endpoints get pods -l app=web -o wide          # web runs on kbook-worker2
addr=$(kubectl get node kbook-worker2 -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' ch55-outside
docker exec ch55-outside curl -s http://$addr:30055/clientip; echo
```

The address before the colon is now `ch55-outside`'s own. The other nodes no
longer answer on 30055, because they have no `web` Pod.

## Task 4: Talk to the local agent

```bash
kubectl -n ch55-endpoints patch service agent -p '{"spec":{"internalTrafficPolicy":"Local"}}'
kubectl -n ch55-endpoints get pods -l app=agent -o wide
for i in 1 2 3 4 5 6 7 8; do kubectl -n ch55-endpoints exec client -- curl -s http://agent/hostname; echo; done | sort | uniq -c
```

All eight answers come from the `agent` Pod on `kbook-worker`, where `client`
runs.

## Task 5: Prefer the local cache

```bash
kubectl -n ch55-endpoints patch service cache -p '{"spec":{"trafficDistribution":"PreferSameNode"}}'
kubectl -n ch55-endpoints get endpointslices -l kubernetes.io/service-name=cache \
  -o jsonpath='{range .items[*].endpoints[*]}{.nodeName} {.hints}{"\n"}{end}'
ip=$(kubectl -n ch55-endpoints get service cache -o jsonpath='{.spec.clusterIP}')
for n in kbook-control-plane kbook-worker kbook-worker2; do
  echo "$n: $(for i in 1 2 3 4; do docker exec $n curl -s http://$ip/hostname; echo; done | sort -u | xargs)"
done
```

Each node gets only its own `cache` Pod: kube-proxy follows the node hints.
Requests from Pods are load-balanced by Cilium, which ignores hints in this
cluster, which is why the task tests from the nodes. `internalTrafficPolicy:
Local` would also keep the traffic local, but it would not fall back to
another node when a node has no `cache` Pod.

## Task 6: Shut checkout down gracefully

```bash
kubectl -n ch55-endpoints patch deployment checkout --type=strategic -p '{"spec":{"template":{"spec":{
  "terminationGracePeriodSeconds":45,
  "containers":[{"name":"checkout","lifecycle":{"preStop":{"sleep":{"seconds":15}}}}]}}}}'
kubectl -n ch55-endpoints rollout status deployment checkout
kubectl -n ch55-endpoints get pods -l app=checkout \
  -o jsonpath='{range .items[*]}{.metadata.name} {.spec.terminationGracePeriodSeconds} {.spec.containers[0].lifecycle.preStop}{"\n"}{end}'
```

Or `kubectl -n ch55-endpoints edit deployment checkout` and add, under the
Pod template's `spec`, `terminationGracePeriodSeconds: 45`, and under the
container:

```yaml
lifecycle:
  preStop:
    sleep:
      seconds: 15
```
