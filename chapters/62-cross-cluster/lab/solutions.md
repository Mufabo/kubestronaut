# Chapter 62 lab: solutions

Try each task before reading its solution.

## Task 1: Connect the clusters

```bash
cilium clustermesh connect --context kind-kbook --destination-context kind-kbook2
cilium clustermesh status --context kind-kbook --wait
kubectl --context kind-kbook2 -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep ClusterMesh
```

One `connect` joins both directions. It takes about a minute: it updates the
Cilium configuration in both clusters with the other's ClusterMesh API server
address.

## Task 2: One echo for both clusters

```bash
kubectl --context kind-kbook -n ch62-shop annotate service echo service.cilium.io/global=true
kubectl --context kind-kbook2 -n ch62-shop annotate service echo service.cilium.io/global=true
for i in $(seq 10); do kubectl --context kind-kbook -n ch62-shop exec deploy/client -c main -- curl -s http://echo/hostname; echo; done
```

The annotation is needed in both clusters: with it on one side only, each
cluster keeps using its own backends.

## Task 3: Keep cart local

```bash
kubectl --context kind-kbook -n ch62-shop annotate service cart service.cilium.io/affinity=local
kubectl --context kind-kbook2 -n ch62-shop annotate service cart service.cilium.io/affinity=local
```

To see the failover, scale `cart-kbook` to zero: `kbook`'s client then reaches
`cart-kbook2`. Scale it back to 1 before checking.

## Task 4: A ledger that is not shared

```bash
kubectl --context kind-kbook2 -n ch62-shop annotate service ledger service.cilium.io/shared=false
```

`kbook2` still uses `kbook`'s ledger backends; it only stops offering its own.

## Task 5: Export inventory

```bash
kubectl --context kind-kbook2 -n ch62-shop apply -f - <<'YAML'
apiVersion: multicluster.x-k8s.io/v1beta1
kind: ServiceExport
metadata:
  name: inventory
YAML
kubectl --context kind-kbook -n ch62-shop get serviceimports
kubectl --context kind-kbook -n ch62-shop exec deploy/client -c main -- curl -s http://inventory.ch62-shop.svc.clusterset.local/hostname
```

`kbook` has no Service `inventory`; the ServiceImport and its DNS name are
enough, because the namespace `ch62-shop` exists there.

## Task 6: Why do reports stay local?

Both Services are global and their ports match, so look at what else decides
what a cluster shares:

```bash
kubectl --context kind-kbook2 get namespace ch62-ops -o jsonpath='{.metadata.annotations}'; echo
kubectl --context kind-kbook2 annotate namespace ch62-ops clustermesh.cilium.io/global-
```

`kbook2`'s namespace `ch62-ops` was annotated `clustermesh.cilium.io/global:
"false"`, which keeps everything in it out of the mesh. Removing the
annotation (or setting it to `"true"`) brings `reports-kbook2` into `kbook`'s
answers within a few seconds.
