# Mock exam: Part IX simulator

> **Exams:** CKNE (performance-based style)
> **Covers:** Chapters 64 to 68 (Part IX: Network Security)
> **Time:** 60 minutes · **Questions:** 8 · **Pass mark:** 67%
> **Lab tier:** 1 (kind, profile `cilium-kpr`, with Istio and cert-manager installed by the setup)

This is a timed, scored simulator in the style of killer.sh: weighted
questions, scored all at once, harder and more hurried than the real exam. It
uses only what Chapters 64 to 68 teach. Do it after Chapter 68.

## How it works

```bash
make mock EXAM=part9          # build the exam (about five minutes); the clock starts when it is ready
make mock-score EXAM=part9    # score your answers, as often as you like
make mock-reset EXAM=part9    # start over from scratch
make mock-teardown EXAM=part9 # remove the exam
```

The exam runs on the `cilium-kpr` cluster: Cilium replaces kube-proxy, with
LB-IPAM, L2 announcements, and Gateway API switched on. The setup installs
Istio (sidecar mode) and cert-manager if they are missing, and removes at
teardown only what it installed. It also turns Cilium's encryption off, and
teardown turns it off again. `make mock` builds the cluster if the current one
runs another profile.

- **Context.** The exam creates the context `p9-a`. Each question starts with
  the command to switch to it; run it every time, as in the real exam.
- **Pods.** Every Pod the questions name has a container called `shell` with
  `curl` and `dig`: `kubectl -n p9-shop exec deploy/web -c shell -- curl -s -m 3 http://api/hostname`.
  The servers (`api`, `db`, `ledger`, `catalog`, `web`, `payroll`) listen on
  port 8080; their Services listen on port 80.
- **Outside the cluster.** Three containers on the kind network: a partner
  server at `172.18.90.10` (port 8080), a stand-in for a cloud metadata
  service at `172.18.90.254` (port 80), and `p9-client` (netshoot, with the
  exam CA's certificate in `/tmp/ca.crt`: `docker exec p9-client curl ...`).
- **Cilium.** `kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg ...`.
  The nodes are `kbook-control-plane`, `kbook-worker`, and `kbook-worker2`.
- **Answer files.** Answers that are files go under `/tmp/kbook/part9/<question>/`.
  The folders already exist; Question 8's holds the files it names.
- **Documentation.** Allowed: `kubectl explain`, `--help`, kubernetes.io/docs,
  docs.cilium.io, istio.io, cert-manager.io/docs, and
  gateway-api.sigs.k8s.io. Not allowed: this book's chapters and the
  solutions file, until you have scored.
- **Weights.** A question counts only when everything it asks for is right.

When you are done, run `make mock-score EXAM=part9`, then read
[`lab/solutions.md`](lab/solutions.md) for every question you missed.

> **Exam tip:** Question 5 restarts every Cilium agent, and with them every
> policy's enforcement for a few seconds; Istio's webhook can be unreachable
> for a moment afterwards. Do it early, not in the last five minutes.

---

## Question 1 | Three tiers, nothing else

Task weight: 14%

Use context: `kubectl config use-context p9-a`

In `p9-shop`, `web` calls `api`, and `api` calls `db`. Nothing else should
talk to them, and they should talk to nothing else. Use Kubernetes
NetworkPolicies.

- `p9-shop` has at least one NetworkPolicy and no CiliumNetworkPolicy
- `web` gets an answer from `http://api.p9-shop/hostname`, and `api` from `http://db.p9-shop/hostname`
- `web` gets no answer from `db`, `db` none from `api`, and `tester` in `p9-dev` none from `api`
- `web` and `db` can still resolve names (for example `kubernetes.default.svc.cluster.local`)
- `web` and `api` get no answer from the partner at `http://172.18.90.10:8080/hostname`

## Question 2 | The ledger's visitors

Task weight: 10%

Use context: `kubectl config use-context p9-a`

In `p9-pay`, the NetworkPolicy `ledger-ingress` is meant to let the `monitor`
Pods in `p9-ops` reach `ledger`. Their requests time out.

- `ledger-ingress` is still the only NetworkPolicy in `p9-pay`
- The labels of the namespace `p9-ops` are not changed (it keeps `team=operations`)
- `monitor` in `p9-ops` gets an answer from `http://ledger.p9-pay/hostname`
- `backup` in `p9-ops` and `tester` in `p9-dev` get no answer from it

## Question 3 | Read-only catalog

Task weight: 12%

Use context: `kubectl config use-context p9-a`

In `p9-web`, the `frontend` may read two pages of `catalog`, and nothing
else; `scraper` may not reach it at all.

- A CiliumNetworkPolicy `catalog` in `p9-web`
- `frontend` gets `200` for `GET /hostname` and `GET /clientip` at `http://catalog.p9-web`
- `frontend` gets `403` for `POST /hostname` and for `GET /echo?msg=p9`
- `scraper` gets no answer from `catalog`

## Question 4 | No metadata for the untrusted

Task weight: 12%

Use context: `kubectl config use-context p9-a`

Namespaces labelled `trust=low` (today `p9-dev` and `p9-guest`) must not
reach the metadata service at `172.18.90.254`. Nothing else about their
traffic should change.

- A CiliumClusterwideNetworkPolicy `block-metadata` that selects the Pods by their namespace's label `trust=low`
- `tester` in `p9-dev` and `guest` in `p9-guest` get no answer from `http://172.18.90.254/hostname`
- Both still get an answer from the partner at `http://172.18.90.10:8080/hostname`, and `guest` can still resolve names
- `monitor` in `p9-ops` still gets an answer from the metadata service

## Question 5 | Encrypt the wire

Task weight: 12%

Use context: `kubectl config use-context p9-a`

Traffic between Pods on different nodes must be encrypted with WireGuard.
Change only the encryption settings of the Helm release `cilium` in
`kube-system` (chart repository `https://helm.cilium.io`, the version that is
installed).

- Every Cilium agent reports WireGuard encryption (`cilium-dbg encrypt status`)
- `/tmp/kbook/part9/5/peer-key` contains the WireGuard public key of `kbook-worker2`

## Question 6 | The bank speaks only mTLS

Task weight: 10%

Use context: `kubectl config use-context p9-a`

The namespace `p9-bank` is labelled for Istio's sidecars, but its Pods were
started before that.

- Every Pod of `teller` and `ledger` in `p9-bank` runs the `istio-proxy` sidecar and is Ready
- A PeerAuthentication for the whole namespace (no selector) requires mutual TLS (`STRICT`)
- `teller` gets an answer from `http://ledger.p9-bank/hostname`
- `tester` in `p9-dev` (no sidecar) gets no answer from it

## Question 7 | HTTPS for the store

Task weight: 16%

Use context: `kubectl config use-context p9-a`

In `p9-store`, the Gateway `store` serves `store.p9.test` over plain HTTP
only. The store must also answer over HTTPS, with a certificate that
cert-manager issues and renews.

```bash
docker exec p9-client curl -s --cacert /tmp/ca.crt --resolve store.p9.test:443:<address> https://store.p9.test/hostname
```

- The Gateway `store` has an HTTPS listener for `store.p9.test` on port 443 that uses the Secret `store-tls`
- A cert-manager Certificate in `p9-store` writes `store-tls`, issued by the ClusterIssuer `p9-ca`, valid for 1440 hours
- `p9-client` gets an answer from `web` at `https://store.p9.test/hostname` (trusting `/tmp/ca.crt`), and still over plain HTTP
- The certificate the Gateway sends for `store.p9.test` is the one in `store-tls`

## Question 8 | Who may see the payroll

Task weight: 14%

Use context: `kubectl config use-context p9-a`

In `p9-hr` (in the mesh), `payroll` holds salaries. The company's identity
provider issues tokens as `https://auth.p9.test`; its public keys are in
`/tmp/kbook/part9/8/jwks.json`. The same folder holds four tokens to test
with: `finance.jwt`, `staff.jwt` (no `finance` group), `expired.jwt`, and
`forged.jwt`.

- Requests to `payroll` with a forged or expired token get `401`
- `portal` (service account `portal`) may send `GET` requests without a token; its `POST` requests get `403`
- A request with a valid token whose `groups` claim contains `finance` is answered, `GET` or `POST`, from any caller (try it from `tester` in `p9-dev`)
- Every other request gets `403`: `intern`, `tester` without a token, and `staff.jwt`
