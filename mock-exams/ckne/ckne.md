# Mock exam: CKNE simulator

> **Exams:** CKNE (performance-based style)
> **Covers:** all five CKNE domains, weighted as in the curriculum: Core Infrastructure and CNI 15%, Service Networking and DNS 25%, Advanced Traffic Management 20%, Network Security and Policy 25%, Observability 15%
> **Time:** 120 minutes · **Questions:** 17 · **Pass mark:** 67%
> **Lab tier:** 1 (kind, profile `cilium-kpr`), with Docker and Helm on your path

This is the full CKNE simulator, in the style of killer.sh: weighted
questions, scored all at once, and **harder and more hurried than the real
exam**. Take it after Parts V to X, their six mock exams (`part5` to
`part10`), and Chapters 72 and 73; Chapter 74's CKNE plan puts it in the last
two weeks.

Everything here is done with Kubernetes and Cilium: there is no service mesh
in this simulator. It asks about 14 of the curriculum's 22 competencies.

## How it works

```bash
make mock EXAM=ckne           # build the exam (about ten minutes); the clock starts when it is ready
make mock-score EXAM=ckne     # score your answers, as often as you like
make mock-reset EXAM=ckne     # start over from scratch
make mock-teardown EXAM=ckne  # remove the exam and put Cilium and CoreDNS back
```

The exam runs on the `cilium-kpr` cluster; `make mock` builds it if the
current cluster runs another profile. The setup switches on Hubble's HTTP and
drop metrics, starts seven containers next to the nodes, and adds two blocks
to CoreDNS's Corefile. Teardown removes all of it and puts Cilium's MTU,
encryption, and metrics back as the profile installs them.

- **Contexts.** The exam creates two contexts, `ckne-a` and `ckne-b`, on your
  lab cluster. Each question names the context to use. Run that command
  first, every time. `ckne-b` has a default namespace (`ckne-shop`); `ckne-a`
  does not.
- **Shells.** Clients are Deployments with a container named `shell` that has
  `curl`, `dig`, and `tcpdump`:
  `kubectl -n ckne-shop exec deploy/client -c shell -- curl -s -m 3 http://quotes/hostname`.
  Every server answers `/hostname` with its own name and `/clientip` with the
  address it sees the client at.
- **Outside the cluster**, on the nodes' network (`172.18.0.0/16`), are
  `ckne-router` (FRR, `172.18.120.254`), `ckne-client` (`curl`, `ip`,
  `arping`; its route to `10.244.0.0/16` goes through the router), and the
  servers `ckne-warehouse`, `ckne-partner`, `ckne-other`, `ckne-bank`, and
  `ckne-monitor`, all on port 8080. Reach them with `docker exec`, for example
  `docker exec ckne-client curl -s -m 3 http://172.18.120.100:8080/hostname`
  and `docker exec ckne-router vtysh -c 'show bgp summary'`. They belong to
  other teams: look, but do not change them.
- **Nodes.** `kbook-control-plane`, `kbook-worker`, and `kbook-worker2`
  (`docker exec <node> ...`).
- **Cilium** is the Helm release `cilium` in `kube-system`. `helm upgrade`
  needs `--repo https://helm.cilium.io`, the installed version
  (`helm -n kube-system list`), and `--reuse-values`. The agents read their
  configuration only when they start.
- **Hubble.** The `hubble` command is in every agent:
  `kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe ...`
  shows one node's flows; add `--server <ClusterIP of hubble-relay>:80` for
  all nodes. Each node serves Hubble's metrics on port 9965 (`/metrics`).
  There is no Prometheus.
- **What the clients do** is in plain sight in their configuration. Answer
  from captures, metrics, and flows instead: that is the exam.
- **Answer files.** Answers that are files go under
  `/tmp/kbook/ckne/<question>/`. The folders already exist. An answer is one
  line with the value and nothing else.
- **Documentation.** Allowed: `kubectl explain`, `--help`, kubernetes.io/docs,
  kubernetes.io/blog, docs.cilium.io, and istio.io/latest/docs. Not allowed:
  this book's chapters and the solutions file, until you have scored.
- **Weights.** Every question has a task weight. A question counts only when
  everything it asks for is right; then you earn its whole weight.
- **Time.** `make mock-score` shows the time used. It never stops you.

When you are done, run `make mock-score EXAM=ckne`, then read
[`lab/solutions.md`](lab/solutions.md) for every question you missed.

> **Exam tip:** Seven minutes per question. Questions 1 and 13 both change
> Cilium's Helm release, and each restart of the agents costs a few minutes:
> one upgrade can carry both changes. While the agents restart, read the next
> question.

---

## Question 1 | A smaller MTU

Task weight: 5%

Use context: `kubectl config use-context ckne-a`

The network between the nodes will soon run through another tunnel, and
packets of more than 1400 bytes will no longer fit. Set Cilium's MTU to 1400.

- The Helm release `cilium` sets the MTU: the ConfigMap `cilium-config` has `mtu: "1400"`
- The release keeps its other settings (kube-proxy replacement, Gateway API, L2 announcements, the BGP control plane, and the egress gateway stay on)
- The device `cilium_vxlan` has an MTU of 1400 on every node
- `eth0` has an MTU of 1400 in both `web` Pods of `ckne-core`, and both still answer `probe` on port 8080

## Question 2 | Where does it go?

Task weight: 5%

Use context: `kubectl config use-context ckne-a`

The Pod `beacon` in `ckne-core` runs on `kbook-worker` and sends a UDP
datagram every two seconds. Nobody remembers where to. The Pod `sniffer` in
the same Namespace runs in `kbook-worker`'s own network and has `tcpdump`.

- `/tmp/kbook/ckne/2/destination` contains where the datagrams go, as `address:port`
- `/tmp/kbook/ckne/2/source` contains the source address the datagrams have when they leave `kbook-worker` through `eth0`

## Question 3 | A report without its database

Task weight: 5%

Use context: `kubectl config use-context ckne-a`

In `ckne-core`, the Deployment `report` no longer gets an answer from
`http://db:8080/hostname`: the request runs into its timeout. Other Pods of
the Namespace reach `db` without trouble.

- From `report`, `http://db:8080/hostname` answers with the name of the `db` Pod
- `report` finds `db` through the cluster's DNS: its `/etc/hosts` has no entry for `db`
- The Service `db` and the Deployment `db` are not changed

## Question 4 | A Service for a server outside the cluster

Task weight: 6%

Use context: `kubectl config use-context ckne-b`

The warehouse system runs outside the cluster, at `172.18.120.20` on port
8080. It will move into the cluster next year. Until then the Pods of
`ckne-shop` should already reach it as `http://warehouse/`, through a Service
with an address of its own.

- A Service `warehouse` in `ckne-shop` of type ClusterIP, with a cluster IP, port 80, and no selector
- Its only endpoint is `172.18.120.20` on port 8080
- From `client`, `http://warehouse/hostname` answers `ckne-warehouse`

## Question 5 | An answer from the wrong Pod

Task weight: 6%

Use context: `kubectl config use-context ckne-b`

Clients of the Service `quotes` in `ckne-shop` complain: about one answer in
four does not come from `quotes`.

- Only the three Pods of the Deployment `quotes` are endpoints of the Service `quotes`
- Twenty requests in a row from `client` to `http://quotes/hostname` are all answered by `quotes` Pods
- The Deployments `quotes` and `audit` are not changed, and all their Pods stay ready

## Question 6 | The company's zone

Task weight: 6%

Use context: `kubectl config use-context ckne-a`

The zone `corp.test` belongs to the DNS server `corp-dns` in `ckne-dns` (a
Service, port 53). The cluster's CoreDNS forwards the zone to it, but since
`corp-dns` was moved last week, Pods wait in vain for names such as
`api.corp.test`. (The zone `partner.test` next to it works, and Question 12
needs it: leave it as it is.)

- Every CoreDNS replica answers the names of `corp.test` with what `corp-dns` says, for every name `corp-dns` knows now or later (`api.corp.test` is `192.0.2.20`, `intranet.corp.test` is `192.0.2.21`)
- Every CoreDNS replica answers `vpn.corp.test` with `192.0.2.99` by itself; `corp-dns` is not changed and does not know that name
- Cluster names such as `kubernetes.default.svc.cluster.local` still resolve

## Question 7 | Routes through a shared Gateway

Task weight: 7%

Use context: `kubectl config use-context ckne-b`

The Gateway `edge` in `ckne-gw` is shared by several teams. The shop team's
HTTPRoute `shop` in `ckne-shop` is attached to it, but requests for
`shop.ckne.test` get a 404. From outside the cluster, test with
`docker exec ckne-client curl -s -H 'Host: shop.ckne.test' http://<address of the Gateway>/hostname`.

- Requests for `shop.ckne.test` through `edge` reach `storefront`
- The Gateway `edge` is not changed: its listener still admits Routes only from Namespaces with the label it asks for
- An HTTPRoute `preview` in `ckne-shop`, attached to `edge`, sends requests for the host `preview.ckne.test` to the Service `preview` on port 80
- Requests for `preview.ckne.test` arrive with the request header `x-preview: true` (the path `/header?key=x-preview` prints the header as the server received it); requests for `shop.ckne.test` do not

## Question 8 | The router learns nothing

Task weight: 7%

Use context: `kubectl config use-context ckne-a`

`ckne-router` (`172.18.120.254`, AS 65000) is set up to peer with every node
of the cluster and to learn the Pod networks from them. On the cluster's side
there are a CiliumBGPClusterConfig `ckne`, a CiliumBGPPeerConfig `ckne`, and
a CiliumBGPAdvertisement `ckne-pods`, written in a hurry: no session comes up.
`docker exec ckne-router vtysh -c 'show running-config'` shows what the
router expects.

- Every node has an established BGP session with `ckne-router`
- The router has a route to each node's Pod CIDR, through that node
- `ckne-client` reaches the `dash` Pod of `ckne-edge` at its Pod address, port 8080
- The router's configuration is not changed

## Question 9 | An address nobody answers for

Task weight: 6%

Use context: `kubectl config use-context ckne-a`

The Service `kiosk` in `ckne-edge` has an address from the pool
`ckne-lan-pool`, and the CiliumL2AnnouncementPolicy `ckne-lan` should
announce it on the nodes' network. Yet `ckne-client` gets no answer from that
address. While you are at it: `kbook-worker` will move to another network
segment, so from now on only `kbook-worker2` may announce. Select it by a
label it already has, such as `kubernetes.io/hostname`: teardown does not
remove labels you add to nodes.

- `ckne-client` gets the name of the `kiosk` Pod from `http://<kiosk's address>/hostname`
- `kbook-worker2`, and no other node, answers ARP requests for the address (`arping` in `ckne-client`)
- The policy `ckne-lan` selects `kbook-worker2` and no other node
- The policy still selects only Services with the label `exposure: lan`

## Question 10 | One address towards the clearing house

Task weight: 7%

Use context: `kubectl config use-context ckne-a`

The clearing house (`172.18.120.96/28`, with the bank at `172.18.120.100`)
accepts connections from one address only: `172.18.120.50`. `kbook-worker2`
already has that address on `eth0`. The monitoring server at
`172.18.120.110` is in the same range, but it must keep seeing which node a
connection comes from.

- `kbook-worker2`, and no other node, has the label `egress-gateway=true`
- A CiliumEgressGatewayPolicy `pay-egress` with the destination `172.18.120.96/28`, the excluded range `172.18.120.110/32`, the gateway nodes selected by the label `egress-gateway: "true"`, and the egress address `172.18.120.50`
- It applies to all Pods of the Namespace `ckne-pay`: `teller`, `batch`, and `export` reach the bank from `172.18.120.50` (`http://172.18.120.100:8080/clientip`)
- The same Pods still reach the monitor from the address of their own node
- Pods of other Namespaces still reach the bank from the address of their own node

## Question 11 | One policy around the ledger

Task weight: 6%

Use context: `kubectl config use-context ckne-a`

In `ckne-ledger`, the `ledger` Pod serves bookings on port 8080 and metrics
on port 9090. Today anybody can reach both, and `ledger` can reach anything.

- One NetworkPolicy `ledger` in `ckne-ledger` that selects the `ledger` Pods, for ingress and egress; it is the only NetworkPolicy in the Namespace, and there is no CiliumNetworkPolicy
- In: Pods with the label `app: clerk` of the same Namespace, on TCP port 8080 only
- In: Pods with the label `app: monitor` of the Namespace `ckne-ops`, on TCP port 9090 only; other Pods of `ckne-ops`, such as `stranger`, reach neither port
- Out: the bank at `172.18.120.100` on TCP port 8080, and DNS
- Nothing else out: neither the monitoring server at `172.18.120.110` nor Services of other Namespaces, such as `storefront.ckne-shop`

## Question 12 | By name only

Task weight: 6%

Use context: `kubectl config use-context ckne-a`

In `ckne-sync`, the Deployment `sync` calls the partner's API at
`http://api.partner.test:8080/`. The partner changes its addresses without
notice, so a rule with an address would break. Today `sync` can reach
anything.

- A CiliumNetworkPolicy `sync-egress` in `ckne-sync` that selects the `sync` Pods
- It allows `api.partner.test` on TCP port 8080 by its name: no rule with a CIDR and none for the entities `world` or `all`
- `sync` still resolves names and still reaches the Pods of its own Namespace (`http://queue/hostname`)
- Nothing else: `sync` reaches neither `other.partner.test` on port 8080 (by name or at `172.18.120.11`) nor Services of other Namespaces, such as `storefront.ckne-shop`

## Question 13 | Nothing in clear text between the nodes

Task weight: 6%

Use context: `kubectl config use-context ckne-a`

An audit found that traffic between the nodes can be read on the wire. Turn
on Cilium's transparent encryption with WireGuard, for Pods and for the nodes
themselves.

- The Helm release `cilium` turns on WireGuard and node encryption: `cilium-config` has `enable-wireguard: "true"` and `encrypt-node: "true"`, and every agent reports WireGuard
- The release keeps its other settings (kube-proxy replacement, Gateway API, L2 announcements, the BGP control plane, and the egress gateway stay on)
- A request from `probe` (on `kbook-worker`) to the `web` Pod on `kbook-worker2` crosses `kbook-worker`'s `eth0` as WireGuard packets, with nothing of it readable
- So does a request from `kbook-worker` itself to `kbook-worker2`'s port 9120 (the Pod `hostweb` listens there, in the node's own network)

## Question 14 | HTTPS for the portal

Task weight: 7%

Use context: `kubectl config use-context ckne-a`

The Gateway `portal` in `ckne-portal` serves `portal.ckne.test` over plain
HTTP. Its certificate is ready, as the Secret `portal-tls`, but the security
team keeps all certificates in `ckne-certs` and hands out no copies. The CA
is in `/tmp/kbook/ckne/14/ca.crt`, and `ckne-client` has it as `/tmp/ca.crt`.

- The Gateway `portal` has an HTTPS listener on port 443 for the hostname `portal.ckne.test` that terminates TLS with the Secret `portal-tls` of `ckne-certs`
- A ReferenceGrant in `ckne-certs` lets Gateways of `ckne-portal` use that one Secret; no ReferenceGrant there gives away another Secret
- From `ckne-client`, `https://portal.ckne.test/hostname` answers with the name of the `portal` Pod, with a certificate the CA signed (`curl --cacert /tmp/ca.crt --resolve portal.ckne.test:443:<address of the Gateway>`)
- Plain HTTP for `portal.ckne.test` answers with status 301 and sends the client to the same path at `https://portal.ckne.test`

## Question 15 | One server, one client, one status

Task weight: 5%

Use context: `kubectl config use-context ckne-a`

In `ckne-apps`, the clients `web`, `mobile`, and `partner` call the servers
`orders`, `stock`, and `prices`. One client keeps getting a 5xx status from
one of the servers. Find it in Hubble's metrics.

- `/tmp/kbook/ckne/15/workload` contains the name of the server that answers with a 5xx status
- `/tmp/kbook/ckne/15/status` contains that status
- `/tmp/kbook/ckne/15/client` contains the name of the client that gets it

## Question 16 | Who is trying to delete?

Task weight: 5%

Use context: `kubectl config use-context ckne-a`

The CiliumNetworkPolicy `api-http` in `ckne-apps` lets clients send only
`GET` and `POST` requests to the servers. One client keeps trying `DELETE`.
Find it in Hubble's flows.

- `/tmp/kbook/ckne/16/client` contains the name of the client that sends `DELETE` requests
- `/tmp/kbook/ckne/16/path` contains the path it wants to delete, with its leading `/`

## Question 17 | May this policy go?

Task weight: 5%

Use context: `kubectl config use-context ckne-a`

In `ckne-apps`, two NetworkPolicies let clients reach `archive`:
`archive-clients` and the older `legacy-access`, which the team wants to
delete. Two clients match `legacy-access`. Before it goes, find out from
Hubble's policy verdicts who still depends on it.

- `/tmp/kbook/ckne/17/client` contains the name of the client whose connections to `archive` are allowed by `legacy-access`
- `/tmp/kbook/ckne/17/port` contains the port of `archive` it connects to
