# Chapter 56 lab: solutions

Try each task before reading its solution. Tasks 1, 2, 3, and 5 are all
Corefile changes, so you can make them in one edit. Save the Corefile first:

```bash
kubectl -n kube-system get configmap coredns -o yaml > /tmp/coredns-backup.yaml
kubectl -n ch56-dns get service corp-dns      # its ClusterIP, for Task 2
kubectl -n kube-system edit configmap coredns
```

## Tasks 1, 3, and 5: the .:53 block

Add these lines to the `.:53` block, for example after `ready`:

```text
    log
    hosts {
       10.10.10.10 legacy-db.corp.internal
       fallthrough
    }
    rewrite name regex (.+)\.shop\.internal\.$ {1}.ch56-dns.svc.cluster.local. answer auto
```

- `hosts` answers `legacy-db.corp.internal`; `fallthrough` passes every other
  name on to the next plugins, so cluster names keep working.
- `rewrite` turns `cart.shop.internal.` into `cart.ch56-dns.svc.cluster.local.`
  before the `kubernetes` plugin sees it; `answer auto` puts the asked name
  back into the answer.
- `log` writes a line per query.

## Task 2: the corp.example block

Add a server block of its own, after the closing `}` of `.:53`, with the
ClusterIP of `corp-dns`:

```text
corp.example:53 {
    errors
    cache 30
    forward . <ClusterIP of corp-dns>
}
```

## Apply and test

Restart CoreDNS instead of waiting for the `reload` plugin, and check that the
new Pods become ready (a broken Corefile shows up here):

```bash
kubectl -n kube-system rollout restart deployment coredns
kubectl -n kube-system rollout status deployment coredns
kubectl -n kube-system logs -l k8s-app=kube-dns --prefix | grep -i error
kubectl -n ch56-dns exec client -- dig +noall +answer legacy-db.corp.internal api.corp.example www.corp.example cart.shop.internal pay.shop.internal
kubectl -n ch56-dns exec client -- dig +short kubernetes.default.svc.cluster.local
kubectl -n kube-system logs -l k8s-app=kube-dns --prefix --tail=5
```

To test one replica, ask it directly: `kubectl -n kube-system get pods -l
k8s-app=kube-dns -o wide` lists their addresses, and
`kubectl -n ch56-dns exec client -- dig +short @<address> <name>` asks one.

## Task 4: A Pod with its own resolver

```bash
kubectl -n ch56-dns apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: tool
spec:
  dnsPolicy: None
  dnsConfig:
    nameservers: ["10.96.0.10"]
    searches: ["ch56-dns.svc.cluster.local", "svc.cluster.local", "corp.example"]
    options:
      - name: ndots
        value: "2"
  containers:
    - name: tool
      image: nicolaka/netshoot:v0.14
      command: ["sleep", "infinity"]
YAML
kubectl -n ch56-dns exec tool -- cat /etc/resolv.conf
```

With `dnsPolicy: None`, `dnsConfig` is the whole configuration. With Task 2
done, `kubectl -n ch56-dns exec tool -- dig +noall +answer +search api` finds
`api.corp.example` through the third search domain.
