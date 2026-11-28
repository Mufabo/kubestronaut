# Chapter 56: CoreDNS

> **Exams:** CKNE · D2 Service Networking and DNS (Customizing coreDNS for Services)
> **Difficulty:** Intermediate
> **Time:** ~50 min reading, ~45 min lab
> **Lab tier:** 1 (kind, profile `cilium`)
> **Prerequisites:** Chapter 43 (DNS), Chapter 53 (L4 Services), Chapter 21 for the short version

## Learning objectives

After this chapter you can:

- Explain how a Pod's name lookup reaches CoreDNS, and why `ndots:5` sends several queries per name
- Read a Corefile: server blocks, plugins, and what each default plugin does
- Add host entries, forward a zone to another DNS server (a stub domain), and rewrite names
- Apply a Corefile change, and know how long it takes to reach every replica
- Give a Pod its own resolver settings with `dnsPolicy` and `dnsConfig`
- Turn on query logging, and explain what NodeLocal DNSCache changes

## Concepts

### The cluster's DNS server

Chapter 43 built DNS from the ground up: stub resolvers, recursive resolvers,
zones, and records. In a Kubernetes cluster, one program plays the recursive
resolver for every Pod: **CoreDNS**, a DNS server written in Go. It runs as
the Deployment `coredns` in `kube-system` (two replicas by default), behind
the Service `kube-dns` with the ClusterIP `10.96.0.10`. The name `kube-dns`
is older than CoreDNS and was kept so that nothing had to change.

Every Pod learns that address from the kubelet. The kubelet's configuration
holds `clusterDNS` (the address) and `clusterDomain` (`cluster.local`), and it
writes them into each Pod's `/etc/resolv.conf`:

```text
search demo.svc.cluster.local svc.cluster.local cluster.local localdomain
nameserver 10.96.0.10
options ndots:5
```

The search list starts with the Pod's own namespace, so `cart` finds the
Service `cart` next door, and `cart.demo` finds it from anywhere. The last
entry comes from the node's own `resolv.conf` and differs between clusters.

`ndots:5` means: a name with fewer than five dots goes through the search list
first (Chapter 43). That is why `cart.demo` costs two queries: first
`cart.demo.demo.svc.cluster.local` (NXDOMAIN), then
`cart.demo.svc.cluster.local`. A name outside the cluster, such as
`api.example.com`, costs four NXDOMAIN answers before the real one. Ending a
name with a dot (`api.example.com.`) skips the search list.

### The Corefile

CoreDNS is configured by a **Corefile**, which kubeadm (and kind) keeps in the
ConfigMap `coredns`, key `Corefile`. The Deployment mounts it at
`/etc/coredns/Corefile`. A Corefile is a list of **server blocks**. Each one
starts with the zones it serves and a port, `.:53` for every name, and holds
a list of **plugins**. CoreDNS is little more than its plugins: each one
handles one job, and together they answer a query. The default block:

```text
.:53 {
    errors
    health {
       lameduck 5s
    }
    ready
    kubernetes cluster.local in-addr.arpa ip6.arpa {
       pods insecure
       fallthrough in-addr.arpa ip6.arpa
       ttl 30
    }
    prometheus :9153
    forward . /etc/resolv.conf {
       max_concurrent 1000
    }
    cache 30 {
       disable success cluster.local
       disable denial cluster.local
    }
    loop
    reload
    loadbalance
}
```

| Plugin | What it does |
| --- | --- |
| `errors` | logs errors |
| `health`, `ready` | the liveness (`:8080/health`) and readiness (`:8181/ready`) endpoints for the Pod's probes; `lameduck` keeps answering for 5 seconds during shutdown |
| `kubernetes` | answers names under `cluster.local` from Services, EndpointSlices, and Pods; `ttl 30` is the TTL of its answers |
| `prometheus` | metrics on port 9153 |
| `forward` | sends every other name to an **upstream server**; here, those in the CoreDNS Pod's own `/etc/resolv.conf`, which comes from the node |
| `cache` | caches answers for up to 30 seconds, except names in `cluster.local`, which the `kubernetes` plugin answers from memory anyway |
| `loop` | stops CoreDNS if it detects that it forwards queries to itself |
| `reload` | rereads the Corefile when it changes |
| `loadbalance` | shuffles the order of A records in each answer |

The order of plugins inside a block does not matter: CoreDNS runs them in a
fixed order chosen when it was built. A query passes from plugin to plugin
until one answers. `fallthrough` tells a plugin to pass on names it has no
answer for, instead of answering NXDOMAIN.

### Customizing it

Most changes are a few lines in the Corefile:

- **Fixed host entries.** The `hosts` plugin answers from a list in the
  Corefile (or a hosts file), for names that live in no DNS server. Add
  `fallthrough`, or every other name gets NXDOMAIN from `hosts`.
- **A stub domain.** A **stub domain** is a zone whose queries go to a DNS
  server of your choice, such as a company's internal server for
  `corp.example`. It is a server block of its own:

  ```text
  corp.example:53 {
      errors
      cache 30
      forward . 10.96.56.54
  }
  ```

  CoreDNS picks the block whose zone matches the query most closely, so
  `api.corp.example` goes to this block and every other name to `.:53`. The
  `forward` target must be an address, not a name.
- **A different upstream.** Change `forward . /etc/resolv.conf` to
  `forward . 192.0.2.53` to send all outside names to a server of your choice.
- **Rewriting names.** The `rewrite` plugin changes the question before the
  other plugins see it. `rewrite name regex (.+)\.shop\.internal\.$
  {1}.demo.svc.cluster.local. answer auto` turns `cart.shop.internal` into
  `cart.demo.svc.cluster.local`, so short company names reach Services.
  `answer auto` rewrites the answer back to the name the client asked, which
  stub resolvers insist on.
- **A query log.** The `log` plugin writes one line per query: client,
  question, response code, and time taken.

### Applying a change

The `reload` plugin checks the Corefile every 30 seconds (plus up to 15
seconds of random jitter) and switches to it when it has changed. Before
that, the kubelet must first update the mounted ConfigMap in each Pod, which
can take a minute on its own. The Kubernetes documentation says to allow two
minutes. Each replica reloads on its own schedule, so for a while the
replicas answer differently: the walkthrough shows one at 67 seconds and the
other at 89. To apply a change at once, restart the Deployment with
`kubectl -n kube-system rollout restart deployment coredns`.

A Corefile with a syntax error is not loaded by `reload`; the replicas keep
the old one and log the error. A restart with a broken Corefile is worse: the
new Pods crash, and the rollout stops with only the old replicas it has not
yet replaced still answering. Check the logs after every change.

### A Pod's own DNS settings

`dnsPolicy` on a Pod chooses where its `resolv.conf` comes from:

| `dnsPolicy` | `/etc/resolv.conf` |
| --- | --- |
| `ClusterFirst` (the default) | CoreDNS and the cluster search list, as above |
| `Default` | the node's own resolver configuration: no cluster names at all, despite the name |
| `ClusterFirstWithHostNet` | for Pods with `hostNetwork: true`, which would otherwise get `Default` |
| `None` | only what `dnsConfig` says |

`dnsConfig` adds to whatever the policy produced: `nameservers` (at most
three), `searches` (appended to the search list), and `options` (such as
`ndots`, which replace the defaults). With `dnsPolicy: None`, `dnsConfig`
is the whole configuration and must name at least one nameserver. A lower
`ndots` is the usual fix for applications that look up many outside names.

### NodeLocal DNSCache

On a busy cluster, every DNS query is a UDP packet to a ClusterIP: it is
DNATed (Chapter 46), and conntrack keeps an entry for each one. That costs
latency, fills the conntrack table, and occasionally loses queries to races
in conntrack. **NodeLocal DNSCache** puts a small caching DNS server (a
DaemonSet, `node-local-dns`, built on CoreDNS) on every node, on a link-local
address such as `169.254.20.10`. Pods ask the cache on their own node; only
its misses go on to CoreDNS, over TCP.

How Pods reach it depends on what implements Services. With kube-proxy in
iptables mode, the cache also listens on the `kube-dns` ClusterIP and adds
rules that skip the DNAT and conntrack, so Pods need no change. With IPVS
mode, the kubelet's `clusterDNS` must point at the link-local address. With
Cilium, a Pod's query to the ClusterIP is translated before it ever reaches
the node (Chapter 54), so the cache would be bypassed; Cilium's Local
Redirect Policy (`localRedirectPolicies.enabled=true`) sends those queries to
the cache Pod on the same node instead.

> **Why this matters for Kubernetes:** every Service name a Pod uses is a DNS
> query to CoreDNS first, so a broken Corefile looks like every Service being
> down at once. When names fail, look at CoreDNS (its Pods, its logs, its
> Corefile) before you look at any Service.

### Packet walk: a Pod resolves a short name in a stub domain

The Pod `custom` has `dnsPolicy: None` with the search list
`demo.svc.cluster.local svc.cluster.local corp.example` and `ndots:2`. It looks
up `api`. CoreDNS forwards the zone `corp.example` to `corp-dns`
(`10.96.56.54`).

```mermaid
sequenceDiagram
    participant P as resolver in custom
    participant D as CoreDNS (via 10.96.0.10)
    participant C as corp-dns (10.96.56.54)
    P->>D: A? api.demo.svc.cluster.local (search list, 1st entry)
    D->>P: NXDOMAIN (kubernetes plugin: no such Service)
    P->>D: A? api.svc.cluster.local (2nd entry)
    D->>P: NXDOMAIN
    P->>D: A? api.corp.example (3rd entry)
    Note over D: server block corp.example:53 matches<br>forward . 10.96.56.54
    D->>C: A? api.corp.example
    C->>D: A 192.0.2.10
    Note over D: cache 30 keeps the answer
    D->>P: api.corp.example A 192.0.2.10
```

*Text description:* `api` has no dots, fewer than `ndots:2`, so the resolver
in the Pod tries the search list in order. The first two candidates fall in
`cluster.local`, and the `kubernetes` plugin answers NXDOMAIN at once. The
third, `api.corp.example`, matches the server block for `corp.example`, whose
`forward` plugin asks `corp-dns`. CoreDNS caches the answer and returns it;
each query is a UDP packet to the `kube-dns` ClusterIP, translated to one of
the CoreDNS Pods like any Service connection.

## Guided walkthrough

The walkthrough needs the `cilium` cluster (`make cluster PROFILE=cilium`, or
any lab that uses it). Step 5 changes the cluster's CoreDNS; the cleanup puts
the original Corefile back.

### Step 1: Where CoreDNS lives

```bash
kubectl -n kube-system get deployment,service -l k8s-app=kube-dns
docker exec kbook-worker grep -A1 clusterDNS /var/lib/kubelet/config.yaml
kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}'
```

```text
NAME                      READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/coredns   2/2     2            2           21m

NAME               TYPE        CLUSTER-IP   EXTERNAL-IP   PORT(S)                  AGE
service/kube-dns   ClusterIP   10.96.0.10   <none>        53/UDP,53/TCP,9153/TCP   21m
clusterDNS:
- 10.96.0.10
```

The Corefile is the default block shown in the Concepts section.

### Step 2: A Pod's lookups

[`manifests/demo.yaml`](manifests/demo.yaml) creates the namespace `demo` with
a netshoot Pod `client`, two Pods with their own DNS settings (`custom` and
`merged`), two Services without Pods (`cart` and `pay`: DNS answers for a
Service whether or not it has endpoints), and `corp-dns`, a second CoreDNS
that plays a company DNS server for `corp.example` on the fixed ClusterIP
`10.96.56.54`.

```bash
kubectl apply -f chapters/56-coredns/manifests/demo.yaml
kubectl -n demo exec client -- cat /etc/resolv.conf
kubectl -n demo exec client -- nslookup -debug cart.demo | grep -E -- '->|NXDOMAIN|^Name|^Address'
```

```text
search demo.svc.cluster.local svc.cluster.local cluster.local localdomain
nameserver 10.96.0.10
options ndots:5
Address:	10.96.0.10#53
    ->  cluster.local
** server can't find cart.demo.demo.svc.cluster.local: NXDOMAIN
Address:	10.96.0.10#53
    ->  cart.demo.svc.cluster.local
Name:	cart.demo.svc.cluster.local
Address: 10.96.160.1
```

`cart.demo` has one dot, fewer than five, so the resolver tried
`cart.demo.demo.svc.cluster.local` first and got NXDOMAIN, then found
`cart.demo.svc.cluster.local`.

### Step 3: dnsPolicy and dnsConfig

```bash
kubectl -n demo exec custom -- cat /etc/resolv.conf
kubectl -n demo exec merged -- cat /etc/resolv.conf
```

```text
search demo.svc.cluster.local svc.cluster.local corp.example
nameserver 10.96.0.10
options ndots:2
search demo.svc.cluster.local svc.cluster.local cluster.local localdomain corp.example
nameserver 10.96.0.10
options ndots:2
```

`custom` (`dnsPolicy: None`) has exactly what its `dnsConfig` lists. `merged`
keeps the default `ClusterFirst`: its `dnsConfig` appended `corp.example` to
the search list and replaced `ndots`. A Pod with `dnsPolicy: Default` would
show the node's own resolver configuration, with no cluster names at all.

### Step 4: The company DNS server

```bash
kubectl -n demo exec client -- dig +short @10.96.56.54 api.corp.example
kubectl -n demo exec client -- dig +short @10.96.56.54 www.corp.example
```

```text
192.0.2.10
192.0.2.11
```

`corp-dns` knows the zone, but the cluster's CoreDNS does not: asked without
`@`, it forwards `corp.example` to its upstream, which has never heard of it.

### Step 5: Change the Corefile

[`manifests/Corefile`](manifests/Corefile) is the default Corefile plus four
changes: `log`, a `hosts` entry for `legacy-db.corp.internal`, a `rewrite` for
`*.shop.internal`, and a server block for `corp.example`. Save the original,
then replace the ConfigMap's Corefile with it:

```bash
kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' > /tmp/Corefile.orig
kubectl -n kube-system create configmap coredns --from-file=Corefile=chapters/56-coredns/manifests/Corefile \
  --dry-run=client -o yaml | kubectl replace -f -
```

`create --dry-run=client -o yaml | kubectl replace -f -` writes a whole new
ConfigMap from a file; `kubectl -n kube-system edit configmap coredns` does
the same by hand. Now ask each CoreDNS replica directly for
`legacy-db.corp.internal`, every few seconds (`kubectl -n kube-system get pods
-l k8s-app=kube-dns -o wide` lists their addresses). A capture of that, with
`none` for no answer, trimmed:

```text
t=2s: none none
t=7s: none none
...
t=62s: none none
t=67s: none 10.10.10.10
t=71s: none 10.10.10.10
...
t=85s: none 10.10.10.10
t=89s: 10.10.10.10 10.10.10.10
```

The second replica reloaded after 67 seconds, the first after 89; in between,
the same question got different answers depending on which replica the
Service picked. A restart applies a change everywhere at once:

```bash
kubectl -n kube-system rollout restart deployment coredns
kubectl -n kube-system rollout status deployment coredns
kubectl -n demo exec client -- dig +noall +answer legacy-db.corp.internal api.corp.example www.corp.example cart.shop.internal pay.shop.internal
kubectl -n demo get services cart pay
```

```text
deployment "coredns" successfully rolled out
legacy-db.corp.internal. 30	IN	A	10.10.10.10
api.corp.example.	30	IN	A	192.0.2.10
www.corp.example.	30	IN	A	192.0.2.11
cart.shop.internal.	30	IN	A	10.96.160.1
pay.shop.internal.	30	IN	A	10.96.58.47
NAME   TYPE        CLUSTER-IP    EXTERNAL-IP   PORT(S)   AGE
cart   ClusterIP   10.96.160.1   <none>        80/TCP    103s
pay    ClusterIP   10.96.58.47   <none>        80/TCP    103s
```

All four changes work: the host entry, both names of the stub domain, and the
rewrite, whose answers carry the names that were asked. Cluster names still
work, and so does the packet walk's lookup from `custom`:

```bash
kubectl -n demo exec client -- dig +noall +answer kubernetes.default.svc.cluster.local
kubectl -n demo exec custom -- dig +noall +answer +search api
```

```text
kubernetes.default.svc.cluster.local. 30 IN A	10.96.0.1
api.corp.example.	30	IN	A	192.0.2.10
```

### Step 6: The query log

```bash
kubectl -n demo exec client -- dig +short find-me.shop.internal
kubectl -n kube-system logs -l k8s-app=kube-dns --prefix | grep find-me
kubectl -n demo logs deployment/corp-dns | tail -2
```

```text
[pod/coredns-6db8657db6-r42k6/coredns] [INFO] 10.244.1.251:52306 - 20859 "A IN find-me.shop.internal. udp 62 false 1232" NXDOMAIN qr,aa,rd 132 0.000330048s
[INFO] 10.244.2.68:59305 - 57208 "A IN www.corp.example. udp 57 false 1232" NOERROR qr,aa,rd 66 0.000183088s
[INFO] 10.244.1.249:40247 - 42418 "A IN api.corp.example. udp 57 false 1232" NOERROR qr,aa,rd 66 0.000123174s
```

Each line has the client's address and port, the query ID, the question (type,
class, name), the transport and size, the response code, the flags, the
answer's size, and the time taken. `find-me.shop.internal` was rewritten to a
Service that does not exist, so it got NXDOMAIN. In `corp-dns`'s log the
clients are CoreDNS Pods (`10.244.x.x`): the stub domain's queries arrive
from the cluster's CoreDNS, not from `client`.

Clean up: put the original Corefile back, restart CoreDNS, and remove the
namespace.

```bash
kubectl -n kube-system create configmap coredns --from-file=Corefile=/tmp/Corefile.orig \
  --dry-run=client -o yaml | kubectl replace -f -
kubectl -n kube-system rollout restart deployment coredns
kubectl delete namespace demo
```

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}'` | show the Corefile |
| `kubectl -n kube-system edit configmap coredns` | change it by hand |
| `kubectl -n kube-system rollout restart deployment coredns` | apply a Corefile change at once |
| `kubectl -n kube-system logs -l k8s-app=kube-dns --prefix` | CoreDNS logs from every replica (errors, reloads, and queries with `log`) |
| `kubectl exec <pod> -- cat /etc/resolv.conf` | a Pod's resolver settings |
| `dig +short @<server> <name>` | ask one DNS server directly, such as one CoreDNS Pod |
| `dig +search <name>` / `nslookup -debug <name>` | follow the search list as a program would |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=56
```

The lab changes the cluster's own CoreDNS. `make lab` saves its Corefile
first, and `make reset` and `make teardown` put it back. The namespace
`ch56-dns` contains:

- the Pod `client`, a netshoot Pod to test from: `kubectl -n ch56-dns exec client -- dig <name>`
- the Services `cart` and `pay`
- `corp-dns`, a second CoreDNS behind the Service `corp-dns`: the company's DNS server for the zone `corp.example`

The checks ask every CoreDNS replica directly, so a change counts only once
all of them have it. CoreDNS reloads the Corefile within about two minutes,
or at once with `kubectl -n kube-system rollout restart deployment coredns`.
Type `make check CH=56` after each task. Solutions:
`chapters/56-coredns/lab/solutions.md`.

### Task 1: A host entry

An old database has no DNS record. Make every Pod resolve its name.

- Every CoreDNS replica answers `legacy-db.corp.internal` with `10.10.10.10`
- Every replica still answers cluster names, such as `kubernetes.default.svc.cluster.local`

### Task 2: The company zone

Send every query for the zone `corp.example` to the company's DNS server.

- The Corefile has a server block for `corp.example` that forwards to the ClusterIP of the Service `corp-dns`
- Every replica answers `api.corp.example` with `192.0.2.10` and `www.corp.example` with `192.0.2.11`

### Task 3: Short names for the shop

The shop's documentation calls its Services `<name>.shop.internal`. Make those
names work for every Service in `ch56-dns`.

- Every replica answers `cart.shop.internal` and `pay.shop.internal` with the ClusterIPs of the Services `cart` and `pay`
- The answers carry the names that were asked (`cart.shop.internal.`), not the Services' own names

### Task 4: A Pod with its own resolver

Create a Pod `tool` in `ch56-dns` (image `nicolaka/netshoot:v0.14`, command
`sleep infinity`) that ignores the cluster's DNS defaults and uses exactly
this resolver configuration.

- `dnsPolicy: None`
- Nameserver `10.96.0.10`, and no other
- Search list `ch56-dns.svc.cluster.local svc.cluster.local corp.example`, in that order
- Option `ndots:2`

### Task 5: A query log

Make CoreDNS log every query it answers.

- Every CoreDNS replica writes a log line for each query it answers

## Exam tips

> **Exam tip:** Before you change the Corefile, save it:
> `kubectl -n kube-system get configmap coredns -o yaml > coredns.yaml`. A
> typo can take DNS away from the whole cluster, and the saved copy is the
> fastest way back.

> **Exam tip:** After editing the Corefile, restart CoreDNS
> (`kubectl -n kube-system rollout restart deployment coredns`) instead of
> waiting for `reload`, then read the new Pods' logs. A Pod that does not
> become ready means a broken Corefile.

> **Exam tip:** To test one change, ask one server directly:
> `dig @<CoreDNS Pod IP> <name>`. Through the Service, you may hit a replica
> that has not reloaded yet.

> **Exam tip:** A stub domain is its own server block (`zone:53 { forward .
> <IP> }`), not a line inside `.:53`. The `forward` target must be an IP
> address.

## Common mistakes

- **A `hosts` block without `fallthrough`.** Every name not in the list gets
  NXDOMAIN, cluster names included.
- **Testing right after editing the ConfigMap.** The change can take two
  minutes to reach every replica, and the replicas do not reload together.
- **A name instead of an address in `forward`.** CoreDNS does not resolve
  names for stub domains and upstreams; give it an IP.
- **`rewrite` without `answer auto`.** The answer then carries the rewritten
  name, and many resolvers drop an answer that does not match the question.
- **`dnsPolicy: Default` to get the cluster defaults.** `Default` means the
  node's resolver; the cluster default is `ClusterFirst`.
- **`dnsPolicy: None` without nameservers.** The API server rejects the Pod.
- **Forgetting the trailing dot.** `api.example.com` with `ndots:5` first
  tries every search domain; `api.example.com.` goes straight out.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` A Pod in namespace `shop` with the default `ndots:5` looks up `api.example.com`. Which query does its resolver send first?

- **A.** `api.example.com.`
- **B.** `api.example.com.shop.svc.cluster.local.`
- **C.** `api.shop.svc.cluster.local.`
- **D.** Nothing: names with dots go to the upstream server directly

**2.** `CKNE` Where does the kubelet get the nameserver it writes into Pods' `/etc/resolv.conf`?

- **A.** From the CoreDNS ConfigMap
- **B.** From its own configuration: `clusterDNS` (the `kube-dns` ClusterIP) and `clusterDomain`
- **C.** From the node's `/etc/resolv.conf`
- **D.** From the Pod's ServiceAccount

**3.** `CKNE` Which plugin in the default Corefile answers `cart.shop.svc.cluster.local`?

- **A.** `forward`
- **B.** `cache`
- **C.** `kubernetes`, from the Services and EndpointSlices it watches
- **D.** `hosts`

**4.** `CKNE` You add a `hosts` block with one entry to the `.:53` server block. Now every cluster name returns NXDOMAIN. What is missing?

- **A.** `fallthrough` in the `hosts` block
- **B.** A restart of the kubelet
- **C.** A second `kubernetes` plugin
- **D.** `reload` in the `hosts` block

**5.** `CKNE` Queries for `corp.example` must go to the company's DNS server at `10.20.0.53`. Which Corefile change does that?

- **A.** `forward . 10.20.0.53` in the `.:53` block
- **B.** A new server block `corp.example:53 { forward . 10.20.0.53 }`
- **C.** `hosts { 10.20.0.53 corp.example }`
- **D.** `rewrite name corp.example 10.20.0.53`

**6.** `CKNE` You edit the `coredns` ConfigMap. One minute later, half of your test queries see the change and half do not. Why?

- **A.** The change is lost on one node
- **B.** Each CoreDNS replica picks up the changed Corefile on its own schedule (ConfigMap update plus the `reload` plugin's interval and jitter), and the Service spreads queries over both
- **C.** The `cache` plugin always serves the old answers for 30 minutes
- **D.** kube-proxy caches DNS answers

**7.** `CKNE` What does `answer auto` add to a `rewrite name` rule?

- **A.** It rewrites the answer back to the name the client asked, so the answer matches the question
- **B.** It answers automatically with the ClusterIP of every Service
- **C.** It turns the rewrite off when the answer is NXDOMAIN
- **D.** It caches rewritten answers

**8.** `CKNE` A Pod has `dnsPolicy: Default`. Which statement is true?

- **A.** It is the default policy and uses CoreDNS
- **B.** It uses the node's resolver configuration, so cluster names such as `kubernetes.default` do not resolve
- **C.** It uses only the settings in `dnsConfig`
- **D.** It is required for Pods with `hostNetwork: true`

**9.** `CKNE` A Pod keeps `dnsPolicy: ClusterFirst` and adds `dnsConfig` with `searches: [corp.example]` and `options: [{name: ndots, value: "2"}]`. What does its `resolv.conf` look like?

- **A.** Only `search corp.example` and `options ndots:2`, with no nameserver
- **B.** The cluster nameserver and search list, with `corp.example` appended to the search list and `ndots:2` instead of `ndots:5`
- **C.** The API server rejects the Pod: `dnsConfig` needs `dnsPolicy: None`
- **D.** The node's resolver configuration plus `corp.example`

**10.** `CKNE` What does NodeLocal DNSCache change?

- **A.** It replaces CoreDNS with a DNS server on every node
- **B.** Pods ask a caching DNS server on their own node (a DaemonSet on a link-local address), so most queries skip the DNAT and conntrack of the `kube-dns` Service; misses go to CoreDNS
- **C.** It caches DNS answers inside each Pod
- **D.** It stores DNS records in etcd instead of the API

**11. (Task)** `CKNE` Make every Pod in the cluster resolve `nas.lab.internal` to `192.168.50.10`, without breaking any other name, and apply the change at once.

**12. (Task)** `CKNE` Forward all queries for the zone `partner.example` to the DNS server `10.40.0.2`, and show that CoreDNS loaded the change.

**13. (Task)** `CKNE` Create a Pod `batch` (image `busybox:1.36`, command `sleep 3600`) whose resolver uses only `ndots:1` instead of the cluster's `ndots:5`, and otherwise the cluster's DNS settings.

<details>
<summary>Answers</summary>

**1. B.** `api.example.com` has two dots, fewer than five, so the resolver tries the search list first, starting with the Pod's namespace domain. Only after every search domain has answered NXDOMAIN does it ask for the name itself. A trailing dot (`api.example.com.`) or a lower `ndots` avoids those queries.

**2. B.** For Pods with the default `dnsPolicy: ClusterFirst`, the kubelet writes `nameserver` from `clusterDNS` and builds the search list from `clusterDomain` and the Pod's namespace. CoreDNS itself runs with `dnsPolicy: Default`, so its `forward . /etc/resolv.conf` uses the node's resolvers.

**3. C.** The `kubernetes` plugin serves `cluster.local` (and the reverse zones) from the API: Services, EndpointSlices, and, with `pods insecure`, Pod names. `forward` handles every other name, and `cache` is disabled for `cluster.local` in the default Corefile.

**4. A.** `hosts` runs before `kubernetes` in CoreDNS's fixed plugin order. Without `fallthrough`, it answers NXDOMAIN for every name it does not know instead of passing the query on.

**5. B.** A stub domain is a server block for that zone; CoreDNS sends each query to the block with the most specific matching zone. Changing `forward .` in `.:53` would send every outside name to the company server, and `hosts` would make `corp.example` itself resolve to the server's address.

**6. B.** The kubelet updates each Pod's mounted ConfigMap with some delay, and `reload` checks every 30 seconds plus up to 15 seconds of jitter. Allow two minutes, or apply the change everywhere at once with `kubectl -n kube-system rollout restart deployment coredns`.

**7. A.** `rewrite` changes the question before the other plugins see it, so the answer is for the new name. Stub resolvers expect the name they asked; `answer auto` maps the rewritten name in the answer back to the original.

**8. B.** Despite its name, `Default` copies the node's resolver settings. The default policy is `ClusterFirst`. Pods with `hostNetwork: true` need `ClusterFirstWithHostNet` to use CoreDNS, and `None` uses only `dnsConfig`.

**9. B.** `dnsConfig` merges with whatever the policy produced: nameservers and search domains are added, and options replace the defaults of the same name. Only `dnsPolicy: None` makes `dnsConfig` the whole configuration.

**10. B.** The node-local cache cuts latency and the conntrack entries that every UDP DNS query creates, and it reaches CoreDNS over TCP. CoreDNS still answers what the cache does not know. With Cilium, a Local Redirect Policy steers Pods' queries to the cache, because Cilium translates the ClusterIP before the node sees it.

**11.**

```bash
kubectl -n kube-system get configmap coredns -o yaml > coredns-backup.yaml
kubectl -n kube-system edit configmap coredns
```

Add to the `.:53` block:

```text
hosts {
   192.168.50.10 nas.lab.internal
   fallthrough
}
```

Then:

```bash
kubectl -n kube-system rollout restart deployment coredns
kubectl -n kube-system rollout status deployment coredns
kubectl run t --rm -it --image=nicolaka/netshoot:v0.14 --restart=Never -- dig +short nas.lab.internal
```

**12.**

```bash
kubectl -n kube-system edit configmap coredns
```

Add a server block after the `.:53` block:

```text
partner.example:53 {
    errors
    cache 30
    forward . 10.40.0.2
}
```

```bash
kubectl -n kube-system rollout restart deployment coredns
kubectl -n kube-system rollout status deployment coredns
kubectl -n kube-system logs -l k8s-app=kube-dns --prefix | grep -iE 'error|partner'
```

A broken Corefile shows up as errors in the logs and Pods that never become ready.

**13.**

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: batch
spec:
  dnsConfig:
    options:
      - name: ndots
        value: "1"
  containers:
    - name: batch
      image: busybox:1.36
      command: ["sleep", "3600"]
```

`dnsPolicy` stays `ClusterFirst`, so the nameserver and search list are the cluster's; the `ndots` option replaces the default. Check with `kubectl exec batch -- cat /etc/resolv.conf`.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Kubernetes documentation: [Customizing DNS Service](https://kubernetes.io/docs/tasks/administer-cluster/dns-custom-nameservers/) and [DNS for Services and Pods](https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/)
- Kubernetes documentation: [Using NodeLocal DNSCache in Kubernetes Clusters](https://kubernetes.io/docs/tasks/administer-cluster/nodelocaldns/)
- CoreDNS documentation: [Plugins](https://coredns.io/plugins/), in particular [kubernetes](https://coredns.io/plugins/kubernetes/), [forward](https://coredns.io/plugins/forward/), [rewrite](https://coredns.io/plugins/rewrite/), [hosts](https://coredns.io/plugins/hosts/), and [reload](https://coredns.io/plugins/reload/)
- Cilium documentation: [Local Redirect Policy](https://docs.cilium.io/en/stable/network/kubernetes/local-redirect-policy/), including node-local DNS
