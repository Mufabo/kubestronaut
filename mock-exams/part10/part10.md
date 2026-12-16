# Mock exam: Part X simulator

> **Exams:** CKNE (performance-based style)
> **Covers:** Chapters 69 to 71 (Part X: Observability)
> **Time:** 60 minutes · **Questions:** 8 · **Pass mark:** 67%
> **Lab tier:** 1 (kind, profile `cilium-kpr`, with Istio, Prometheus, and Jaeger installed by the setup)

This is a timed, scored simulator in the style of killer.sh: weighted
questions, scored all at once, harder and more hurried than the real exam. It
uses only what Chapters 69 to 71 teach. Do it after Chapter 71.

## How it works

```bash
make mock EXAM=part10          # build the exam (about ten minutes); the clock starts when it is ready
make mock-score EXAM=part10    # score your answers, as often as you like
make mock-reset EXAM=part10    # start over from scratch
make mock-teardown EXAM=part10 # remove the exam
```

The exam runs on the `cilium-kpr` cluster. The setup installs Istio (sidecar
mode, with a tracing provider and JSON access logs) and Prometheus, switches
on Hubble's flow export, and switches off Hubble's metrics. If Istio is
already there with other settings, setup stops and asks you to remove it
first. Teardown puts Cilium and CoreDNS back as they were and removes the
rest. `make mock` builds the cluster if the current one runs another profile.

- **Context.** The exam creates the context `p10-a`. Each question starts with
  the command to switch to it; run it every time, as in the real exam.
- **`p10-mon`.** `prometheus` (Service port 80, scraping every 10 seconds),
  `jaeger` (UI and API on port 16686), `otel-collector`, and `tools`, a shell
  with `curl` and `dig`. From your machine:
  `kubectl -n p10-mon port-forward service/prometheus 9090:80` and
  `kubectl -n p10-mon port-forward service/jaeger 16686:16686`.
- **`p10-mesh`** (sidecars). `web` calls `catalog`, then `orders`; `orders`
  calls `stock`, then `payment`. `loadgen` sends requests to `web` (for the
  customers `acme`, `globex`, and `initech`, in the header `x-customer`) and
  to `refunds`, all the time. Some of them fail; that is intended, except
  where a question says otherwise. Use its shell for requests of your own:
  `kubectl -n p10-mesh exec deploy/loadgen -c shell -- curl -s http://web/`.
  The sidecars send their spans to Jaeger directly.
- **`p10-shop`, `p10-bank`, `p10-ops`** (no mesh). Servers and busy clients;
  every client is a Deployment with one Pod.
- **Cilium** is the Helm release `cilium` in `kube-system`; `helm upgrade`
  needs `--repo https://helm.cilium.io`, the installed version, and
  `--reuse-values`. The nodes are `kbook-control-plane`, `kbook-worker`, and
  `kbook-worker2` (`docker exec <node> ...`).
- **What the clients do** is in plain sight in their configuration. Answer
  from metrics, traces, and logs instead: that is the exam.
- **Answer files.** Answers that are files go under `/tmp/kbook/part10/<question>/`.
  The folders already exist. A PromQL answer is a file with one query in it;
  the check runs it next to its own query, at the same moment, and compares
  the series and values.
- **Documentation.** Allowed: `kubectl explain`, `--help`, kubernetes.io/docs,
  docs.cilium.io, istio.io, prometheus.io/docs, opentelemetry.io/docs,
  jaegertracing.io/docs, and coredns.io. Not allowed: this book's chapters
  and the solutions file, until you have scored.
- **Weights.** A question counts only when everything it asks for is right.

When you are done, run `make mock-score EXAM=part10`, then read
[`lab/solutions.md`](lab/solutions.md) for every question you missed.

> **Exam tip:** Questions 1 and 6 both change Cilium. A `helm upgrade` puts
> back every part of the release that was edited by hand, so a ConfigMap you
> fixed for Question 6 is lost when you upgrade for Question 1 afterwards. Do
> Question 1 first, or put both into the values.

---

## Question 1 | Refused and dropped

Task weight: 14%

Use context: `kubectl config use-context p10-a`

Four clients in `p10-shop` call `depot`. One of them also tries a port where
nothing listens, and one is turned away by a policy. Let the metrics say who.

- Cilium's Helm release has the Hubble metrics `tcp` and `drop`, each with `labelsContext` holding at least `source_app` and `destination_app`
- The release keeps its other settings (kube-proxy replacement, Gateway API, L2 announcements, and the BGP control plane stay on)
- Prometheus in `p10-mon` has the `RST` packets that `depot` sends (`hubble_tcp_flags_total`) and the packets dropped on their way to `depot` (`hubble_drop_total`), labelled with the client's app
- `/tmp/kbook/part10/1/refused` contains the name of the client whose connections are refused
- `/tmp/kbook/part10/1/dropped` contains the name of the client whose packets are dropped

## Question 2 | Two queries for the dashboard

Task weight: 12%

Use context: `kubectl config use-context p10-a`

The team that runs `p10-mesh` wants two panels, both from Istio's metrics
and over the last 2 minutes.

- `/tmp/kbook/part10/2/errors.promql` holds a query that returns the requests per second that were answered with a 5xx, one series for each pair of calling workload in `p10-mesh` and Service, as the callers' sidecars count them; its only labels are `source_workload` and `destination_service_name`
- `/tmp/kbook/part10/2/fast.promql` holds a query that returns, for each destination workload in `p10-mesh`, the share of its requests (0 to 1) that were answered within 250 ms, as its own sidecar measures it; its only label is `destination_workload`

## Question 3 | A Collector that keeps everything to itself

Task weight: 12%

Use context: `kubectl config use-context p10-a`

Another team's applications will send their spans to `otel-collector` in
`p10-mon`, some over HTTP, some over gRPC. Today, none would reach Jaeger.

- `otel-collector` accepts spans over OTLP/gRPC on port 4317 and over OTLP/HTTP on port 4318
- A span sent to it arrives in `jaeger`

## Question 4 | Traces with holes

Task weight: 12%

Use context: `kubectl config use-context p10-a`

A quarter of the requests to `web` in `p10-mesh` is traced, but most traces
in Jaeger lack some of the services. The services copy the request headers
named in their environment variable `FORWARD` to the calls they make.

- The Telemetry `tracing` in `p10-mesh` still samples 25% of the requests with the provider `p10-jaeger`
- For one request to `web`, all of `web`, `catalog`, `orders`, `stock`, and `payment` receive the same trace ID, and all five receive the same `x-request-id` (each prints both in its answer)

## Question 5 | What the traces say

Task weight: 12%

Use context: `kubectl config use-context p10-a`

Look at the traces of `p10-mesh` in Jaeger. (Whole traces are easier to read,
so solve Question 4 first if you can.)

- `/tmp/kbook/part10/5/slow` contains the name of the service that works for more than half a second itself
- `/tmp/kbook/part10/5/retried` contains the name of the service that a sidecar often calls a second time, because the first try failed
- `/tmp/kbook/part10/5/retried-trace` contains the trace ID of a request in which that happened

## Question 6 | Less noise in the audit file

Task weight: 14%

Use context: `kubectl config use-context p10-a`

Every node writes dropped flows to `/var/run/cilium/hubble/denied.log`. The
auditors only care about `p10-bank`, and there the security team's scanner
`prober` hides everyone else.

- On every node, `denied.log` gets the flows that were dropped on their way to a Pod in `p10-bank`, except the ones that come from `prober`, and no other flows
- Each line has the time, the verdict, the reason (`drop_reason_desc`), the namespace and Pod name of the source and of the destination, and the TCP destination port
- `/tmp/kbook/part10/6/denied` contains the name of the other client in `p10-bank` whose connections to `vault` are denied

## Question 7 | Refunds are down

Task weight: 12%

Use context: `kubectl config use-context p10-a`

In `p10-mesh`, every request to `refunds` is answered with a 503. Find out
why from the access log, then repair it.

- The sidecar of `loadgen` writes an access log line, as JSON, for each of its requests that is answered with a status of 500 or higher, and for no others; the other sidecars in `p10-mesh` log no requests
- `/tmp/kbook/part10/7/flag` contains the response flag that `loadgen`'s sidecar logs for `refunds` before the repair
- `loadgen` gets a `200` from `http://refunds/`

## Question 8 | The wrong name

Task weight: 12%

Use context: `kubectl config use-context p10-a`

A Pod in `p10-ops` asks for a Service that does not exist, because somebody
mistyped the name.

- Every CoreDNS replica logs the lookups of names that do not exist (`NXDOMAIN`), and does not log `A` lookups that succeed
- `/tmp/kbook/part10/8/client` contains the name of the Deployment in `p10-ops` whose Pod asks for the wrong name
- `/tmp/kbook/part10/8/service` contains the Service name it asks for, without the namespace
