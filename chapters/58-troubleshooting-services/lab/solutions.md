# Chapter 58 lab: solutions

Try each task before reading its solution. Start each one with the symptom:

```bash
for s in catalog cart orders payments reviews; do
  kubectl -n ch58-shop exec client -- curl -s -m 3 -o /dev/null http://$s/hostname; echo "$s: exit $?"
done
kubectl -n ch58-shop get services -o wide
kubectl -n ch58-shop get endpointslices
kubectl -n ch58-shop get pods --show-labels
```

## Task 1: Catalog

Exit code 7, and the EndpointSlice of `catalog` is `<unset>`: the Service
selects `app=catalogue`, the Pods are labelled `app=catalog`. Fix the Service:

```bash
kubectl -n ch58-shop patch service catalog -p '{"spec":{"selector":{"app":"catalog"}}}'
```

## Task 2: Cart

Exit code 7, but `cart` has an endpoint, on port 9090. The container listens on
8080, named `http`:

```bash
kubectl -n ch58-shop patch service cart --type=json \
  -p '[{"op":"replace","path":"/spec/ports/0/targetPort","value":"http"}]'
```

## Task 3: Orders

Exit code 28, and `kubectl get services` shows `80/UDP`: there is no TCP port
for curl's connection.

```bash
kubectl -n ch58-shop patch service orders --type=json \
  -p '[{"op":"replace","path":"/spec/ports/0/protocol","value":"TCP"}]'
```

## Task 4: Payments

Exit code 28, and the Service looks right. Ask Hubble what happens to the
packets:

```bash
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
kubectl -n kube-system exec ds/cilium -c cilium-agent -- \
  hubble observe --server $relay:80 --from-pod ch58-shop/client --verdict DROPPED --last 3 -o compact
kubectl -n ch58-shop describe networkpolicy payments-ingress
```

The policy lets in only Pods labelled `role=checkout`. Add a rule for `client`,
and only for it (do not relabel `client`, which would also make it look like a
checkout Pod to every other policy):

```bash
kubectl -n ch58-shop patch networkpolicy payments-ingress --type=json -p '[{"op":"add","path":"/spec/ingress/-","value":
  {"from":[{"podSelector":{"matchLabels":{"app":"client"}}}],"ports":[{"protocol":"TCP","port":8080}]}}]'
kubectl -n ch58-shop exec stranger -- curl -s -m 3 http://payments/hostname; echo " exit $?"
```

`stranger` still times out.

## Task 5: Reviews

Exit code 6: `reviews` does not resolve in `ch58-shop`, because the Service is
in `ch58-reviews`. Give it a local name:

```bash
kubectl -n ch58-shop create service externalname reviews \
  --external-name reviews.ch58-reviews.svc.cluster.local
kubectl -n ch58-shop exec client -- curl -s http://reviews/hostname; echo
```

CoreDNS answers `reviews.ch58-shop.svc.cluster.local` with a CNAME to the
Service in `ch58-reviews`.

## Task 6: Which job is dropped

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- \
  hubble observe --server $relay:80 --to-pod ch58-shop/ledger --verdict DROPPED --last 2 -o compact
```

Every few seconds, the same Pod's SYNs to `ledger` are dropped by policy: the
`ledger-ingress` policy allows only the jobs labelled `job=a` and `job=c`.
Write that Pod's name:

```bash
kubectl -n ch58-shop get pods -l app=job
echo <name of the job-b Pod> > /tmp/kbook/ch58/dropped
```
