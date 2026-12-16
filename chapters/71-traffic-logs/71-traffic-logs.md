# Chapter 71: Auditing traffic with logs

> **Exams:** CKNE · D5 Observability (Auditing Traffic with Logs)
> **Difficulty:** Advanced
> **Time:** ~50 min reading, ~50 min lab
> **Lab tier:** 1 (kind, profile `cilium-kpr`; the lab installs Istio itself, and changes Cilium's and CoreDNS's settings for its duration)
> **Prerequisites:** Chapter 56 (CoreDNS), Chapter 58 (Hubble), Chapter 61 (service mesh), Chapter 64 (NetworkPolicies), Chapter 65 (Cilium's policies)

## Learning objectives

After this chapter you can:

- Choose the log that answers a question about traffic: Hubble's flows, Envoy's access log, CoreDNS's query log, or the API server's audit log
- Export selected flows to files on the nodes, change the selection at runtime, and notice when a change was refused or undone
- Say which policy allowed or denied a connection, and find out who still uses an old rule
- Try out a policy in audit mode before it drops anything
- Keep tokens and passwords out of flow logs
- Switch on access logs in an Istio mesh, only for failures if you like, and read the response flags
- Log DNS queries, and trace one back to the Pod that asked
- Send the logs off the node

## Concepts

### Questions that only a log can answer

Metrics count, and traces follow single requests. Neither can say who
connected to the database last Tuesday night. For that, something must have
written down each connection at the time, and kept it. An **audit log** is
such a record: who did what, to what, when, and whether it was allowed.

A useful audit log of network traffic

- **names the parties.** An IP address is worth little when Pods come and go: an hour later, the same address can belong to another Pod;
- **records the decision**, and the rule it came from;
- **outlives its source**: the Pod, the node, and the process that wrote it;
- **leaves out what it must not know**, such as passwords;
- **is small enough** to be kept, and read.

No single component has all the information. Each one sees a different part
of a connection:

| Log | Written by | Knows | Does not know |
| --- | --- | --- | --- |
| Flows | Hubble, on every node | Pods, labels, ports, verdict, the policy; HTTP and DNS where a policy has such rules | what is inside encrypted connections |
| Access log | Envoy: a sidecar, waypoint, or gateway | each HTTP request: path, status, duration, why it failed | traffic that does not pass the proxy |
| Query log | CoreDNS | each DNS name that was asked for, and the answer's code | the Pod's name (only its address), and what happened afterwards |
| API audit log | the API server (Chapter 35) | who changed which object, such as a NetworkPolicy | any traffic between Pods |

The last one is often confused with the others. It tells you who deleted a
NetworkPolicy; it does not tell you who used the gap.

### Hubble's flows: memory, then files

Each Cilium agent keeps the latest flows in a **ring buffer** in memory: 4,095
by default. On a busy node, that is a few minutes or less, and a restart of
the agent empties it. `hubble observe` reads this buffer, so it is a tool for
now, not for last night.

To keep flows, an agent can write them to a file on its node, one JSON
object per line: the **Hubble exporter**. There are two kinds. The static
exporter has one file and is set when the agent starts. **Dynamic exporters**
are a list in the ConfigMap `cilium-flowlog-config`, which the agents read
again when it changes. Each has

- `filePath`, with a maximum size and number of old files to keep (rotation);
- `includeFilters` and `excludeFilters`: a list of filters, in the format of Hubble's API. A flow has to match all fields of one filter; several filters in the list are alternatives;
- `fieldMask`: the fields to write. A whole flow has over a thousand characters, most of them labels.

Three things can go wrong quietly. If the ConfigMap cannot be parsed, the
agents keep the old exporters and say so only in their own log. If the
filter matches nothing, the file does not even exist. And the ConfigMap
belongs to Cilium's Helm release: the next `helm upgrade` puts back what the
release's values say, so a lasting change belongs there.

For those who look at `kubectl get events` first, Cilium can also write a
Kubernetes Event for a Pod whose packets are dropped
(`hubble.dropEventEmitter.enabled`, an alpha feature). Events are deleted
after an hour by default, so they are a hint and not an audit log either.

### Which policy was it?

For every new connection that a policy applies to, Cilium records a **policy
verdict** (Chapter 64). The flow also names the policies: `ingress_allowed_by`,
`ingress_denied_by`, and the same for egress. A connection that no rule
allows has no policy to name: it was dropped because a policy selects the
Pod and none allows this traffic. Only a deny rule (Chapter 65) shows up by
name in `ingress_denied_by`.

This answers a question that comes up in every cluster that is older than a
year: "can we delete this policy?" Look for connections that it allowed.
Established connections make no new verdict, so watch long enough to see
the clients connect.

The other direction is **policy audit mode**: a policy is evaluated and its
verdict recorded, but nothing is dropped. What would have been dropped has
the verdict `AUDIT`. Cilium can do this for the whole cluster
(`policyAuditMode` in the Helm values) or for one endpoint, until its Pod is
replaced. While it is on, the Pod is not protected.

### Envoy's access log

An **access log** has one line per request. In Istio, it is off in the
minimal profile. A Telemetry resource switches it on, for the same scopes as
tracing (Chapter 70), with the built-in provider `envoy`, which writes to the
proxy container's output. `filter` takes an expression, such as
`response.code >= 500`, and keeps the volume down. The format is text unless
`meshConfig.accessLogEncoding` is `JSON`.

The most useful field for troubleshooting is `response_flags`: why Envoy
itself answered, instead of passing on an answer.

| Flag | Meaning | Look at |
| --- | --- | --- |
| `-` | nothing unusual here: the status came from the other side | the server's access log |
| `UH` | no healthy upstream | the Service's selector and endpoints |
| `UF` | the connection to the upstream failed | port, process, policy |
| `URX` | gave up after the retries | the flag beside it |
| `NR` | no route for this request | VirtualService, host name |
| `NC` | the route leads to a cluster that does not exist | a subset without a DestinationRule |
| `UO` | overflow: a circuit breaker refused | connection pool limits |
| `UT` | the upstream took too long | the timeout, and the service |
| `FI` | a fault was injected on purpose | VirtualService `fault` |
| `DC` | the client went away | the client's own timeout |

With sidecars on both sides, each request is logged twice, and the flag is
on the side that noticed. A server whose process does not listen gives `UF`
in the server's sidecar, and a plain 503 with `-` in the client's. The field
`request_id` finds the pair.

### CoreDNS's query log

Before most connections there is a DNS query, so a DNS log shows intentions:
the name that was asked for, even when the connection then failed. CoreDNS's
`log` plugin (Chapter 56) writes a line for each query:

```text
[INFO] 10.244.2.57:46957 - 57197 "A IN 6f1c0a2b9d.t.exfil.example. udp 67 false 1232" SERVFAIL qr,rd 44 0.000892257s
       client             ID     type, class, name, protocol, size...          code     flags   size duration
```

Every Pod's name lookup passes here, so logging everything is expensive. The
block `class denial error` keeps the failures: `denial` is a name that does
not exist (`NXDOMAIN`) or has no record of that type, `error` a failed
lookup (`SERVFAIL` and others). `success` is the class to leave out. The
second half of `denial` surprises people: an IPv4-only Service has no `AAAA`
record, so every `curl` of such a Service leaves a line with `AAAA` and
`NOERROR`.

Many different, long, random-looking names under one domain are a warning
sign: **DNS tunneling**. Data leaves the cluster as part of the names, and
no firewall rule for TCP sees it.

### What does not belong in a log

Logs are copied, searched, and read by more people than the systems they
come from. Two habits put secrets in them: tokens in the query string
(`/login?token=...`), and HTTP headers. Hubble writes both, `Authorization`
included, for traffic under an HTTP rule. **Redaction** removes them when the
flow is recorded: `hubble.redact` in the Helm values, with `http.urlQuery`
and lists of headers. It applies to everything that reads flows: the CLI, the
Relay, and the exported files. Envoy's access log also has the whole path;
its standard format has no `Authorization` header.

### Off the node

A file on a node is not yet an audit log. The node can be replaced, and
whoever controls the node can change the file. A log agent on every node (a
DaemonSet) reads the files and container logs and sends them to a store
elsewhere. The OpenTelemetry Collector (Chapter 70) can be that agent: its
`filelog` receiver follows files, and it exports OTLP. In practice, the store
is a log database or a SIEM with its own access rules and a retention time.

> **Exam tip:** Match the question to the log. "Which Pod was denied?" is
> Hubble. "Why did this request get a 503?" is Envoy's access log. "Which
> name did it look up?" is CoreDNS. "Who changed the policy?" is the API
> server's audit log.

### Packet walk: one request, three records

```mermaid
sequenceDiagram
    participant W as web (10.244.2.96)
    participant D as CoreDNS
    participant K as Cilium on api's node
    participant E as Cilium's Envoy
    participant A as api
    participant F as denied.log, web.log
    W->>D: A api.shop.svc.cluster.local?
    D->>D: log: 10.244.2.96 "A IN api.shop..." NOERROR
    D->>W: 10.96.6.108
    W->>K: SYN to api:8080
    K->>K: policy: api-http allows web, with an HTTP rule
    K->>F: policy verdict, ingress_allowed_by api-http
    K->>E: redirect
    W->>E: GET /login?token=s3cret
    E->>F: http-request, GET /login (query string redacted)
    E->>A: GET /login?token=s3cret
    A->>W: 200
```

*Text description:* web asks CoreDNS for the address of api; CoreDNS's query
log records the client's address, the name, and NOERROR, but not that the
client is web. web then sends a SYN to api. On api's node, Cilium checks the
policies: api-http allows web and has an HTTP rule. Cilium records a policy
verdict that names the policy, the exporter writes it to a file, and the
connection is redirected to Cilium's Envoy. Envoy reads the request, and
Hubble records it as an HTTP flow in which the query string has been
removed. The application receives the request unchanged, token included, and
answers 200.

> **Why this matters for Kubernetes:** In a cluster, the evidence
> disappears by itself. Pods are replaced, addresses are used again, and
> buffers overwrite themselves within minutes. If you want to answer
> questions about last week, the logs have to be on before anyone asks.

## Guided walkthrough

The walkthrough runs on the `cilium-kpr` profile (`make cluster
PROFILE=cilium-kpr`) with Helm, `istioctl` at the version in `versions.env`,
and `jq`. Run it from the repository's root, and clean up at the end.

### Step 1: What Hubble remembers

`api` may be called by `web`, and `batch` is not on the list:

```bash
source versions.env
kubectl create namespace shop
kubectl -n shop apply -f chapters/71-traffic-logs/manifests/shop.yaml -f chapters/71-traffic-logs/manifests/api-policy.yaml
kubectl -n shop wait --for=condition=Ready pod --all --timeout=200s
kubectl -n shop exec web -- curl -s -o /dev/null -w 'web %{http_code}\n' --max-time 2 http://api/
kubectl -n shop exec batch -- curl -s -o /dev/null -w 'batch %{http_code}\n' --max-time 2 http://api/
```

```text
...
web 200
batch 000
command terminated with exit code 28
```

`flows` is the function from Chapter 64, without a fixed output format. Ask
for the policy decisions, with the names of the policies:

```bash
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
flows() { kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server "$relay:80" "$@"; }
flows --to-label app=api --type policy-verdict --last 3 --print-policy-names
```

```text
Dec 16 12:03:49.701: shop/web:58778 (ID:16395) -> shop/api-6c9bfc6fd-gclqk:8080 (ID:46348) policy-verdict:L3-L4 INGRESS ALLOWED BY api-from-web (NetworkPolicy) (TCP Flags: SYN)
Dec 16 12:03:50.184: shop/batch:56368 (ID:21696) <> shop/api-6c9bfc6fd-gclqk:8080 (ID:46348) policy-verdict:none INGRESS DENIED (TCP Flags: SYN)
Dec 16 12:03:51.231: shop/batch:56368 (ID:21696) <> shop/api-6c9bfc6fd-gclqk:8080 (ID:46348) policy-verdict:none INGRESS DENIED (TCP Flags: SYN)
```

Who, to whom, when, the decision, and the policy it came from: everything an
audit log needs. (`batch` appears twice because curl's SYN was sent again
after a second.) Now ask the agent on api's node how long it can remember
this:

```bash
node=$(kubectl -n shop get pod -l app=api -o jsonpath='{.items[0].spec.nodeName}')
agent() { kubectl -n kube-system exec "$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName="$node" -o name)" -c cilium-agent -- "$@"; }
agent hubble status
agent hubble observe --first 1 -o compact
```

```text
Healthcheck (via unix:///var/run/cilium/hubble.sock): Ok
Current/Max Flows: 1,006/4,095 (24.57%)
Flows/s: 6.03
Dec 16 12:02:06.628: kube-system/coredns-8567cbd677-9gvv8:34438 (ID:27933) -> 172.18.0.1:53 (world) to-network FORWARDED (UDP)
```

The oldest flow is less than three minutes old, because the agent was
restarted then.
Once the buffer is full, at six flows a second, 4,095 flows are eleven
minutes. A node with real traffic sees thousands a second.

### Step 2: Export the flows

The values for Cilium's Helm release define one exporter. It writes the
flows that were dropped on their way to a Pod in `shop`, and of each flow
only some fields:

```yaml
hubble:
  export:
    dynamic:
      enabled: true
      config:
        content:
          - name: denied
            filePath: /var/run/cilium/hubble/denied.log
            fileMaxSizeMb: 10
            fileMaxBackups: 5
            fieldMask:
              - time
              - node_name
              - verdict
              - drop_reason_desc
              - source.namespace
              - source.pod_name
              - destination.namespace
              - destination.pod_name
              - l4.TCP.destination_port
            includeFilters:
              - verdict: [DROPPED]
                destination_pod: ["shop/"]
```

Switching dynamic exporters on needs a restart of the agents. Later changes
do not.

```bash
helm upgrade cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" \
  -n kube-system --reuse-values -f chapters/71-traffic-logs/manifests/hubble-export.yaml
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
kubectl -n shop exec batch -- curl -s -o /dev/null --max-time 2 http://api/
docker exec "$node" ls -l /var/run/cilium/hubble
docker exec "$node" tail -n 1 /var/run/cilium/hubble/denied.log | jq .
```

```text
...
total 4
-rw-r--r-- 1 root root 1424 Dec 16 12:05 denied.log
{
  "flow": {
    "time": "2026-12-16T12:05:58.080262261Z",
    "verdict": "DROPPED",
    "l4": {
      "TCP": {
        "destination_port": 8080
      }
    },
    "source": {
      "namespace": "shop",
      "pod_name": "batch"
    },
    "destination": {
      "namespace": "shop",
      "pod_name": "api-6c9bfc6fd-gclqk"
    },
    "node_name": "kbook-worker",
    "drop_reason_desc": "POLICY_DENIED"
  },
  "node_name": "kbook-worker",
  "time": "2026-12-16T12:05:58.080262261Z"
}
```

This line has 356 characters. The same flow without a field mask has 1,254.

The exporters are in a ConfigMap, under the key `flowlogs.yaml`:

```bash
kubectl -n kube-system get configmap cilium-flowlog-config -o jsonpath='{.data.flowlogs\.yaml}'
```

```text
flowLogs:
  - fieldMask:
    - time
...
    filePath: /var/run/cilium/hubble/denied.log
    includeFilters:
    - destination_pod:
      - shop/
      verdict:
      - DROPPED
    name: denied
```

Add a second exporter while the agents run, with `kubectl -n kube-system edit
configmap cilium-flowlog-config`. First with a mistake, the new entry two
spaces too far to the left:

```yaml
    name: denied
- name: web
  filePath: /var/run/cilium/hubble/web.log
  includeFilters: [{source_pod: ["shop/web"], event_type: [{type: 5}]}]
```

`kubectl` accepts it, because for Kubernetes the value is only text. No file
appears. A minute later, the agents' logs say why, and repeat it every five
seconds:

```bash
kubectl -n kube-system logs -l k8s-app=cilium -c cilium-agent --tail=-1 --since=20s | grep "Failed to parse dynamic" | tail -1
```

```text
time=2026-12-16T12:06:58.571133768Z level=error msg="Failed to parse dynamic exporter config" module=agent.controlplane.hubble.hubble-exporters subsys=hubble configFile=/flowlog-config/flowlogs.yaml error="failed to parse config file \"/flowlog-config/flowlogs.yaml\": failed to unmarshal yaml config: error converting YAML to JSON: yaml: line 20: did not find expected key"
```

The exporter `denied` kept working. Indent the new entry like the first one,
wait again, and send a request from `web`:

```bash
kubectl -n shop exec web -- curl -s -o /dev/null --max-time 2 http://api/
docker exec "$node" ls -l /var/run/cilium/hubble
```

```text
total 8
-rw-r--r-- 1 root root 1424 Dec 16 12:05 denied.log
-rw-r--r-- 1 root root 1530 Dec 16 12:07 web.log
```

An exporter creates its file with the first flow that matches. (Event type 5
is a policy verdict.)

### Step 3: Ask the files

Each line is one JSON object, so `jq` answers questions. Who is denied, and
how often?

```bash
docker exec "$node" cat /var/run/cilium/hubble/denied.log | jq -r '.flow | "\(.source.namespace)/\(.source.pod_name) -> \(.destination.namespace)/\(.destination.pod_name):\(.l4.TCP.destination_port) \(.drop_reason_desc)"' | sort | uniq -c
```

```text
      4 shop/batch -> shop/api-6c9bfc6fd-gclqk:8080 POLICY_DENIED
```

That was one `curl`. Its SYN was sent twice, and Hubble has two flows for
each, one for the policy's verdict and one for the drop. Use such counts to
compare clients, not to count connections.

Which policy lets `web` in?

```bash
docker exec "$node" tail -n 1 /var/run/cilium/hubble/web.log | jq -c '.flow | {time, verdict, source: .source.pod_name, destination: .destination.pod_name, ingress_allowed_by: [.ingress_allowed_by[]?.name]}'
```

```text
{"time":"2026-12-16T12:24:13.140818498Z","verdict":"FORWARDED","source":"web","destination":"api-6c9bfc6fd-wf5nd","ingress_allowed_by":["api-from-web"]}
```

Over a few weeks, this tells you which clients a policy still serves, and
whether you can delete it. The names can be missing in the first minute or
two after an agent has restarted; here they came back after 58
seconds.

### Step 4: Try out a policy without dropping anything

`api-from-web` denies `batch`. Was that intended? Before you enforce a
policy on a running system, let it run in audit mode. For one Pod, it is a
setting of its endpoint in the agent:

```bash
ep=$(kubectl -n shop get ciliumendpoints -l app=api -o jsonpath='{.items[0].status.id}')
agent cilium-dbg endpoint config "$ep" PolicyAuditMode=Enabled
```

```text
Endpoint 2037 configuration updated successfully
```

Give it ten seconds, then:

```bash
kubectl -n shop exec batch -- curl -s -o /dev/null -w 'batch %{http_code}\n' --max-time 2 http://api/
flows --verdict AUDIT --last 5
```

```text
batch 200
Dec 16 12:07:44.992: shop/batch:38668 (ID:21696) -> shop/api-6c9bfc6fd-gclqk:8080 (ID:46348) policy-verdict:none INGRESS AUDITED (TCP Flags: SYN)
```

The request got its answer, and Hubble has the verdict `AUDITED`: without
audit mode, this would have been a drop. Collect these for a while, and you
know whom the policy would lock out. Then enforce it:

```bash
agent cilium-dbg endpoint config "$ep" PolicyAuditMode=Disabled
kubectl -n shop exec batch -- curl -s -o /dev/null -w 'batch %{http_code}\n' --max-time 2 http://api/
```

```text
Endpoint 2037 configuration updated successfully
batch 000
command terminated with exit code 28
```

### Step 5: Secrets in the log

Replace the policy with one that has an HTTP rule, so that the requests go
through Cilium's proxy, and log in with two secrets, one in the URL and one
in a header:

```bash
kubectl -n shop delete networkpolicy api-from-web
kubectl -n shop apply -f chapters/71-traffic-logs/manifests/api-http.yaml
kubectl -n shop exec web -- curl -s -o /dev/null -w '%{http_code}\n' -H 'Authorization: Bearer eyJhbGciOi' 'http://api/login?token=s3cret'
flows --to-label app=api --protocol http --last 1
flows --to-label app=api --protocol http --last 1 -o json | jq -c '.flow.l7.http | {method, url, headers: [.headers[] | select(.key | test("uthor|gent"))]}'
```

```text
...
200
Dec 16 12:19:56.997: shop/web:34472 (ID:16395) -> shop/api-6c9bfc6fd-wf5nd:8080 (ID:46348) http-request FORWARDED (HTTP/1.1 GET http://api/login?token=s3cret)
{"method":"GET","url":"http://api/login?token=s3cret","headers":[{"key":"Authorization","value":"Bearer eyJhbGciOi"},{"key":"User-Agent","value":"curl/8.14.1"}]}
```

Both are there, for everyone who may read flows, and in every exported file
whose field mask includes `l7`. Switch redaction on:

```yaml
hubble:
  redact:
    enabled: true
    http:
      urlQuery: true
      headers:
        deny: [authorization]
```

```bash
helm upgrade cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" \
  -n kube-system --reuse-values -f chapters/71-traffic-logs/manifests/hubble-redact.yaml
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
kubectl -n shop exec web -- curl -s -o /dev/null -w '%{http_code}\n' -H 'Authorization: Bearer eyJhbGciOi' 'http://api/login?token=s3cret'
flows --to-label app=api --protocol http --last 1
flows --to-label app=api --protocol http --last 1 -o json | jq -c '.flow.l7.http | {method, url, headers: [.headers[] | select(.key | test("uthor|gent"))]}'
```

```text
...
200
Dec 16 12:21:25.929: shop/web:37364 (ID:16395) -> shop/api-6c9bfc6fd-wf5nd:8080 (ID:46348) http-request FORWARDED (HTTP/1.1 GET http://api/login)
{"method":"GET","url":"http://api/login","headers":[{"key":"Authorization","value":"HUBBLE_REDACTED"},{"key":"User-Agent","value":"curl/8.14.1"}]}
```

(If the Relay answers `no route to host` or `connection refused` right after
the restart, try again in a few seconds.) Look at the exporters, too:

```bash
kubectl -n kube-system get configmap cilium-flowlog-config -o jsonpath='{.data.flowlogs\.yaml}' | grep name:
```

```text
    name: denied
```

The exporter `web` is gone. You added it by hand; Helm did not know about it
and put the ConfigMap back to what the values say.

### Step 6: Envoy's access log

Install Istio with JSON as the format of access logs, and switch them on for
a namespace:

```yaml
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata: {name: access-logs}
spec:
  accessLogging:
    - providers: [{name: envoy}]
```

```bash
istioctl install -y --set profile=minimal --set meshConfig.accessLogEncoding=JSON
kubectl create namespace mesh
kubectl label namespace mesh istio-injection=enabled
kubectl -n mesh apply -f chapters/71-traffic-logs/manifests/mesh.yaml -f chapters/71-traffic-logs/manifests/access-logs.yaml
kubectl -n mesh rollout status deployment --timeout=300s
m() { kubectl -n mesh exec deploy/web -c shell -- curl -s -o /dev/null -w "%{http_code}\n" "$@"; }
m 'http://api/hostname?token=s3cret'
kubectl -n mesh logs deploy/web -c istio-proxy --tail=1 | jq .
```

```text
...
200
{
  "authority": "api",
  "bytes_received": 0,
  "bytes_sent": 20,
  "connection_termination_details": null,
  "downstream_local_address": "10.96.235.95:80",
  "downstream_remote_address": "10.244.1.65:40338",
  "duration": 61,
  "method": "GET",
  "path": "/hostname?token=s3cret",
  "protocol": "HTTP/1.1",
  "request_id": "8656a623-bc54-4442-a4aa-cc8383958294",
  "requested_server_name": null,
  "response_code": 200,
  "response_code_details": "via_upstream",
  "response_flags": "-",
  "route_name": "default",
  "start_time": "2026-12-16T12:10:34.696Z",
  "upstream_cluster": "outbound|80||api.mesh.svc.cluster.local",
  "upstream_host": "10.244.1.38:8080",
  "upstream_local_address": "10.244.1.65:37398",
  "upstream_service_time": "53",
  "upstream_transport_failure_reason": null,
  "user_agent": "curl/8.14.1",
  "x_forwarded_for": null
}
```

The Service (`downstream_local_address`), the Pod that was chosen
(`upstream_host`), and how much of the 61 milliseconds the other side needed
(`upstream_service_time`). The token is here as well: Hubble's redaction does
not cover Istio's Envoys.

The namespace has three more Services, and all three answer 503:

```bash
for h in empty no-subset wrong-port; do m http://$h/; done
kubectl -n mesh logs deploy/web -c istio-proxy --tail=3 | jq -c '{authority, response_code, response_flags, response_code_details}'
```

```text
503
503
503
{"authority":"empty","response_code":503,"response_flags":"UH","response_code_details":"no_healthy_upstream"}
{"authority":"no-subset","response_code":503,"response_flags":"NC","response_code_details":"cluster_not_found"}
{"authority":"wrong-port","response_code":503,"response_flags":"-","response_code_details":"via_upstream"}
```

Three different causes. `empty` has no endpoints, and `no-subset` is routed to
a subset that nobody defined. For `wrong-port`, `web`'s Envoy has nothing to
say: the 503 came from the other side. So ask there:

```bash
kubectl -n mesh logs deploy/api -c istio-proxy --tail=1 | jq -c '{authority, response_code, response_flags, upstream_host, upstream_transport_failure_reason}'
```

```text
{"authority":"wrong-port","response_code":503,"response_flags":"URX,UF","upstream_host":"10.244.1.38:9999","upstream_transport_failure_reason":"delayed_connect_error:_Connection_refused"}
```

Nothing listens on port 9999: the Service's `targetPort` is wrong.

Every request twice is a lot of log. With a filter, only failures are left:

```yaml
      filter: {expression: "response.code >= 500"}
```

```bash
kubectl -n mesh apply -f chapters/71-traffic-logs/manifests/access-logs-errors.yaml
```

After about fifteen seconds:

```bash
m http://api/hostname; m 'http://api/echo?code=404'; m 'http://api/echo?code=500'
kubectl -n mesh logs deploy/web -c istio-proxy --since=10s | jq -c '{path, response_code}'
```

```text
200
404
500
{"path":"/echo?code=500","response_code":500}
```

### Step 7: CoreDNS's query log

Save the Corefile, add `log` below `errors`, and restart CoreDNS so that both
replicas have it at once. `batch` then looks up a name with a typing error
(`+search` makes `dig` use the search list, as programs do):

```bash
kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' > /tmp/Corefile.orig
corefile() { kubectl -n kube-system create configmap coredns --from-file=Corefile="$1" --dry-run=client -o yaml | kubectl replace -f - && kubectl -n kube-system rollout restart deployment coredns && kubectl -n kube-system rollout status deployment coredns; }
sed 's/^    errors$/    errors\n    log/' /tmp/Corefile.orig > /tmp/Corefile
corefile /tmp/Corefile
kubectl -n shop exec web -- curl -s -o /dev/null http://api/
kubectl -n shop exec batch -- dig +short +search apii
kubectl -n kube-system logs -l k8s-app=kube-dns --since=5s | grep INFO | grep -v HINFO
kubectl -n shop get pods -o wide | awk '{print $1, $6}'
```

```text
...
[INFO] 10.244.2.172:50900 - 37175 "A IN api.shop.svc.cluster.local. udp 67 false 1232" NOERROR qr,aa,rd 86 0.0010561s
[INFO] 10.244.2.172:50900 - 39253 "AAAA IN api.shop.svc.cluster.local. udp 67 false 1232" NOERROR qr,aa,rd 137 0.00192145s
[INFO] 10.244.1.141:37165 - 51320 "A IN apii.svc.cluster.local. udp 63 false 1232" NXDOMAIN qr,aa,rd 133 0.000340023s
[INFO] 10.244.1.141:49976 - 46267 "A IN apii.shop.svc.cluster.local. udp 68 false 1232" NXDOMAIN qr,aa,rd 138 0.000565527s
[INFO] 10.244.1.141:51743 - 37274 "A IN apii.cluster.local. udp 59 false 1232" NXDOMAIN qr,aa,rd 129 0.000222479s
NAME IP
api-6c9bfc6fd-gclqk 10.244.2.152
batch 10.244.1.141
web 10.244.2.172
```

(The node's own search domain adds another line, left out here.) The log has
addresses; the last command turns them into names, as long as the Pods still
exist. One wrong name made several queries, one for each entry of the search
list, spread over the two replicas.

Now keep only the failures:

```bash
sed 's/^    errors$/    errors\n    log . {\n        class denial error\n    }/' /tmp/Corefile.orig > /tmp/Corefile
corefile /tmp/Corefile
kubectl -n shop exec web -- curl -s -o /dev/null http://api/
kubectl -n shop exec batch -- dig +short +search apii
kubectl -n kube-system logs -l k8s-app=kube-dns --since=5s | grep INFO | grep -v HINFO
```

```text
...
[INFO] 10.244.2.172:54708 - 35517 "AAAA IN api.shop.svc.cluster.local. udp 67 false 1232" NOERROR qr,aa,rd 137 0.000233956s
[INFO] 10.244.1.141:39884 - 7969 "A IN apii.shop.svc.cluster.local. udp 68 false 1232" NXDOMAIN qr,aa,rd 138 0.001207524s
[INFO] 10.244.1.141:55230 - 64544 "A IN apii.svc.cluster.local. udp 63 false 1232" NXDOMAIN qr,aa,rd 133 0.000352843s
[INFO] 10.244.1.141:36401 - 14611 "A IN apii.cluster.local. udp 59 false 1232" NXDOMAIN qr,aa,rd 129 0.005394891s
```

The successful `A` query is gone. The `AAAA` query is still there with
`NOERROR`: the name exists, but has no IPv6 address, and that counts as a
denial. Put the original back:

```bash
corefile /tmp/Corefile.orig
```

### Step 8: Off the node

`shipper` is an OpenTelemetry Collector on every node. It mounts
`/var/run/cilium/hubble` read-only, follows the files, and sends each line to
`store`, which stands for a log database and only prints what it receives:

```yaml
receivers:
  filelog:
    include: [/var/run/cilium/hubble/*.log]
    operators:
      - type: json_parser
        timestamp: {parse_from: attributes.time, layout_type: gotime, layout: "2006-01-02T15:04:05.999999999Z07:00"}
exporters:
  otlp_grpc:
    endpoint: store:4317
    tls: {insecure: true}
```

```bash
kubectl create namespace logs
kubectl -n logs apply -f chapters/71-traffic-logs/manifests/shipper.yaml
kubectl -n logs rollout status deployment/store
kubectl -n logs rollout status daemonset/shipper
kubectl -n shop exec batch -- curl -s -o /dev/null --max-time 2 http://api/
kubectl -n logs logs deploy/store | grep -A6 "^Timestamp" | tail -7
```

```text
...
Timestamp: 2026-12-16 12:12:26.816825086 +0000 UTC
SeverityText: 
SeverityNumber: Unspecified(0)
Body: Str({"flow":{"time":"2026-12-16T12:12:26.816825086Z","verdict":"DROPPED","l4":{"TCP":{"destination_port":8080}},"source":{"namespace":"shop","pod_name":"batch"},"destination":{"namespace":"shop","pod_name":"api-6c9bfc6fd-gclqk"},"node_name":"kbook-worker","drop_reason_desc":"POLICY_DENIED"},"node_name":"kbook-worker","time":"2026-12-16T12:12:26.816825086Z"})
Attributes:
     -> node_name: Str(kbook-worker)
     -> time: Str(2026-12-16T12:12:26.816825086Z)
```

Within seconds, the denied connection is recorded in a place that neither
the Pod nor the node controls. The record's time is the flow's own time, not
the time it arrived.

### Step 9: Clean up

```bash
kubectl delete namespace shop mesh logs
istioctl uninstall --purge -y
kubectl delete namespace istio-system
kubectl get gatewayclass -o name | grep -i istio | xargs -r kubectl delete
helm upgrade cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" \
  -n kube-system --reuse-values --set hubble.export.dynamic.enabled=false --set hubble.redact.enabled=false
kubectl -n kube-system rollout restart daemonset/cilium
for n in $(kind get nodes --name "$CLUSTER_NAME"); do docker exec "$n" rm -rf /var/run/cilium/hubble; done
```

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=71
```

The lab runs on the `cilium-kpr` profile. Setup installs Istio (minimal
profile, access logs in JSON once they are switched on), switches on
Hubble's flow export in Cilium's Helm release, and restarts the Cilium
agents. If Istio is already there with other access log settings, setup
stops and asks you to remove it first. `make teardown CH=71` puts Cilium and
CoreDNS back as they were, and removes the rest.

- `ch71-bank`: `db` (ports 8080 and 9090) with the NetworkPolicies `db-clients` and `legacy-access`, and `api` (Service port 80) with a CiliumNetworkPolicy that has an HTTP rule. The clients `web`, `batch`, `report`, `backup`, and `monitor` are busy all the time. `tools` is a shell.
- `ch71-shop` (sidecars): `cart` works; `pay`, `mail`, and `search` answer every request with a 503. `loadgen` calls all four; `client` is a shell: `kubectl -n ch71-shop exec deploy/client -c shell -- curl -s http://cart/`. `prober` and `ledger` have no sidecars; ledger's policy denies prober.
- Hubble writes every flow of every node to `/var/run/cilium/hubble/all.log` on that node. On kind, a node is a container: `docker exec kbook-worker ls -l /var/run/cilium/hubble`.
- Cilium is the Helm release `cilium` in `kube-system`. `helm upgrade` needs the chart's version: `helm upgrade cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" -n kube-system --reuse-values ...`, after `source versions.env`. It also puts back any part of the release that was changed by hand.
- What the clients do is in plain sight in their configuration. Answer from the logs instead: that is the exercise.
- Answers go in `/tmp/kbook/ch71`.

Solutions: `chapters/71-traffic-logs/lab/solutions.md`.

### Task 1: Export what was denied

`all.log` grows by thousands of lines a minute, and nobody reads it.

- Every node writes the flows that were dropped on their way to a Pod in `ch71-bank` to `/var/run/cilium/hubble/denied.log`, and no other flows.
- Each line has the time, the verdict, the namespace and Pod name of the source and of the destination, and the TCP destination port. It has no Pod labels.
- Nothing is written to `all.log` any more.

### Task 2: Who was it?

- `/tmp/kbook/ch71/denied` contains the name of the client (the Deployment) in `ch71-bank` whose connections to `db` are denied.
- `/tmp/kbook/ch71/legacy` contains the name of the client that still makes connections which the NetworkPolicy `legacy-access` allows.

### Task 3: No secrets in the flows

`web` sends a token in the query string of its requests to `api`, and Hubble
records it.

- Hubble's HTTP flows no longer contain the query string of a URL.

### Task 4: Access logs for failures

- The sidecars in `ch71-shop` log every request that is answered with a status of 500 or higher, on the client's and on the server's side, and no other requests.
- `/tmp/kbook/ch71/flags` contains one line for each of `pay`, `mail`, and `search`: the name, a space, and the response flag that `loadgen`'s sidecar logs for it.

### Task 5: Names that should not be asked for

- Every CoreDNS replica logs the lookups that fail (for example with `NXDOMAIN`), and does not log `A` lookups that succeed.
- `/tmp/kbook/ch71/tunnel` contains the name of the client in `ch71-bank` that sends data out of the cluster in DNS names.

## Exam tips

> **Exam tip:** `hubble observe --type policy-verdict --print-policy-names`
> shows the decision and the policy that made it. `policy-verdict:none` with
> `DENIED` means that no rule matched.

> **Exam tip:** A 503 in a mesh can be Envoy's or the application's. Read
> `response_flags`: if it is `-` on the client's side, continue with the
> server's log.

> **Exam tip:** After you change CoreDNS's ConfigMap, the `reload` plugin
> needs up to two minutes, and each replica reloads on its own. `kubectl -n
> kube-system rollout restart deployment coredns` is faster.

## Common mistakes

- **Using `hubble observe` as an audit log.** It shows what is left in the ring buffer: the last few thousand flows of each node.
- **Editing `cilium-flowlog-config` by hand and leaving it there.** It works, until the next `helm upgrade` puts the old content back.
- **Not reading the agent's log after a change.** A mistake in the YAML leaves the old exporters running, without any other sign.
- **Two filters where one was meant.** In `includeFilters`, the fields of one entry must all match, and the entries are alternatives. `verdict` and `destination_pod` in two entries export every dropped flow and every flow to that Pod.
- **Forgetting audit mode.** Traffic that should be dropped goes through for as long as it is on.
- **Looking for Pod traffic in the API server's audit log.** It records requests to the API, nothing else.
- **Matching a DNS log's address to a Pod much later.** The address may belong to another Pod by then. Keep Pod addresses with their times, or use a source that writes names.
- **Logging everything, just in case.** It costs CPU and disk, nobody reads it, and it collects secrets.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` On Monday, someone asks which Pods connected to the database on Saturday night. The cluster runs Cilium with Hubble in its default configuration. What does `hubble observe` show?

- **A.** Saturday's connections, from the Hubble Relay's database
- **B.** Only the latest flows that are still in each agent's memory, so nothing from Saturday
- **C.** Saturday's connections, but without the names of the Pods
- **D.** Only Saturday's dropped connections, because drops are always stored

**2.** `CKNE` You add an exporter to the ConfigMap `cilium-flowlog-config` with `kubectl edit`. Five minutes later, the new file does not exist on any node, and the old exporters still write theirs. What do you check first?

- **A.** The log of a Cilium agent, for an error about parsing the exporter configuration
- **B.** Whether the Hubble Relay has been restarted
- **C.** Whether the nodes have been rebooted
- **D.** The NetworkPolicies in `kube-system`

**3.** `CKNE` A colleague changed Hubble's exporters in `cilium-flowlog-config` by hand, and it worked. After a `helm upgrade --reuse-values` that only switched on redaction, the exporters are back to their old configuration. Why?

- **A.** `--reuse-values` resets every value that is not named on the command line
- **B.** Redaction and dynamic exporters exclude each other
- **C.** The agents lose exporters that were added at runtime when they restart
- **D.** The ConfigMap belongs to the Helm release, and the upgrade restored what the release's values say

**4.** `CKNE` An exporter has `includeFilters: [{verdict: [DROPPED]}, {destination_pod: ["pay/"]}]`. What does it write?

- **A.** Flows that were dropped on their way to Pods in `pay`
- **B.** Nothing, because the two filters contradict each other
- **C.** All dropped flows, and all flows to Pods in `pay`
- **D.** All flows except the dropped ones to `pay`

**5.** `CKNE` You want to delete the old NetworkPolicy `legacy-access`, but only if nobody uses it any more. Which source tells you?

- **A.** The API server's audit log, filtered by the policy's name
- **B.** Hubble's policy verdicts, where `ingress_allowed_by` names the policy that allowed each connection
- **C.** `kubectl describe networkpolicy legacy-access`, which lists the last connections
- **D.** CoreDNS's query log, filtered by the Service's name

**6.** `CKNE` A new policy should go live without breaking anything unknown. What does Cilium's policy audit mode do?

- **A.** It evaluates the policy and records what it would drop with the verdict `AUDIT`, but lets the traffic through
- **B.** It drops the traffic and sends a Kubernetes Event for every drop
- **C.** It applies the policy to new Pods only
- **D.** It allows traffic from the same namespace and drops the rest

**7.** `CKNE` The access log of `web`'s sidecar has a request to `pay` with `response_code` 503 and `response_flags` `-`. What is the next step?

- **A.** Check whether the Service `pay` has endpoints
- **B.** Look for a VirtualService that sends `pay` to a subset that does not exist
- **C.** Raise the circuit breaker limits for `pay`
- **D.** Read the access log of `pay`'s own sidecar for the same `request_id`

**8.** `CKNE` CoreDNS logs with `class denial error`. Every time a Pod calls an ordinary Service by name, a line with `AAAA ... NOERROR` appears. What does it mean?

- **A.** The log plugin is broken: `NOERROR` is a success
- **B.** The Pod is tunneling data through DNS
- **C.** The Service has no IPv6 address: the name exists, but has no record of that type, and `denial` includes such answers
- **D.** CoreDNS could not reach its upstream server

**9.** `CKNE` CoreDNS's query log shows hundreds of names such as `9f3ac07be1d24410.t.files.example` from `10.244.2.57`, each one different. What do you suspect, and what do you do next?

- **A.** A broken search path in `resolv.conf`; restart the Pod
- **B.** Data leaving the cluster in DNS names; find the Pod with that address now, before it changes
- **C.** A cache that is too small; raise the `cache` plugin's TTL
- **D.** A missing PTR record; add one to the zone

**10.** `CKNE` A CiliumNetworkPolicy with an HTTP rule covers the login service. Someone finds access tokens in the exported flow logs. How do you stop this and keep the HTTP flows?

- **A.** Set `hubble.redact.enabled` with `http.urlQuery` and the `authorization` header, and restart the agents
- **B.** Put a `fieldMask` on the Hubble Relay
- **C.** Delete the exported files every hour
- **D.** Encrypt the traffic between the nodes with WireGuard

**11.** `CKNE` Which question can the Kubernetes API server's audit log answer?

- **A.** Which Pod opened a connection to `10.244.1.17` at 14:05?
- **B.** Why did `orders` answer with a 504?
- **C.** Who deleted the NetworkPolicy `db-clients`?
- **D.** Which names did the Pod `batch` look up?

**12. (Task)** `CKNE` Istio runs with sidecars in the namespace `store`. Log every request that ends with a status of 400 or higher, and no others, for all workloads in the namespace. Then show the last failed request that the Deployment `web` sent.

**13. (Task)** `CKNE` Using Hubble through the Relay, list the last 20 policy decisions for connections to Pods with the label `app=db` in all namespaces, with the names of the policies. Run the command in a Cilium agent.

**14. (Task)** `CKNE` Make the cluster's CoreDNS log failed lookups only (names that do not exist, and lookups that fail), and apply the change to every replica at once.

<details>
<summary>Answers</summary>

**1. B.** Each agent keeps the latest 4,095 flows in a ring buffer in memory. On a busy node that covers minutes, and a restart of the agent empties it. The Relay asks the agents and stores nothing. To answer such a question, the flows have to be exported to files and collected before it is asked.

**2. A.** The agents read the ConfigMap again on their own. If it is not valid, they keep the configuration they have and report `Failed to parse dynamic exporter config` in their log only (Step 2). If the log is clean, check the filter next: an exporter whose filter matches nothing does not create its file.

**3. D.** Helm renders the ConfigMap from the release's values, where the manual change never was, and corrects the object. Put lasting changes into the values (`hubble.export.dynamic.config.content`). The agents themselves would have kept the change: they read the ConfigMap at every start.

**4. C.** The entries of the list are alternatives; the fields inside one entry must all match. For dropped flows to `pay` only, both fields belong in the same entry: `[{verdict: [DROPPED], destination_pod: ["pay/"]}]`.

**5. B.** A policy verdict is recorded for each new connection, with the names of the policies that allowed it. Watch long enough: connections that already exist make no new verdict. The API server's audit log shows who changed the policy, and `describe` shows its rules; neither sees traffic.

**6. A.** In audit mode, the decision is made and recorded, and not enforced (Step 4). It can be set for the whole cluster or for a single endpoint. Remember to switch it off: until then, the Pod is not protected.

**7. D.** `-` means that this Envoy passed on an answer it received; it did not produce the 503 itself. Without endpoints the flag would be `UH`, with a missing subset `NC`, and with a circuit breaker `UO`. The other side knows more: either its Envoy could not reach the process (`UF`), or the application answered 503 (Step 6).

**8. C.** Clients ask for `A` and `AAAA`. For an IPv4-only Service, the answer to `AAAA` is `NOERROR` without any record, called NODATA, and the class `denial` covers it together with `NXDOMAIN`. An unreachable upstream would give `SERVFAIL`.

**9. B.** Long random labels under one domain, never repeated, are typical of DNS tunneling: the domain's owner reads the data from the queries that reach its name server. The log has only the address, so look it up with `kubectl get pods -A -o wide` while the Pod still has it. Search paths produce names that end in the cluster's domains.

**10. A.** Redaction removes the values when the flow is recorded, so neither the CLI nor the exporters ever have them (Step 5). Deleting files leaves the tokens in the copies and in the buffer. Node-to-node encryption protects the packets, not what the proxy on the node records. Tokens that were logged have to be replaced.

**11. C.** The API server logs requests to the Kubernetes API: who, which verb, which object. Traffic between Pods never passes it. The other questions belong to Hubble, Envoy's access log, and CoreDNS's query log.

**12.**

```bash
kubectl apply -f - <<'EOF'
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: access-logs
  namespace: store
spec:
  accessLogging:
    - providers:
        - name: envoy
      filter:
        expression: "response.code >= 400"
EOF
kubectl -n store logs deploy/web -c istio-proxy --tail=1
```

`envoy` is a built-in provider that writes to the proxy container's output, so nothing has to be added to the mesh configuration.

**13.**

```bash
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
kubectl -n kube-system exec ds/cilium -c cilium-agent -- \
  hubble observe --server "$relay:80" --type policy-verdict --to-label app=db --last 20 --print-policy-names
```

Without `--server`, the agent answers from its own buffer: the flows of its node only. The agent resolves names with the node's resolver, so give the Relay's address and not its Service name.

**14.**

```bash
kubectl -n kube-system edit configmap coredns
```

Add this inside the server block `.:53 { ... }`, for example below `errors`:

```text
    log . {
        class denial error
    }
```

```bash
kubectl -n kube-system rollout restart deployment coredns
kubectl -n kube-system rollout status deployment coredns
kubectl -n kube-system logs -l k8s-app=kube-dns --prefix --tail=20
```

The order of plugins in the file does not matter. Without the restart, the `reload` plugin picks the change up within about two minutes, each replica at its own time.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Cilium: [Configuring Hubble exporter](https://docs.cilium.io/en/stable/observability/hubble/configuration/export/), [Layer 7 protocol visibility and redaction](https://docs.cilium.io/en/stable/observability/visibility/), [Creating policies from verdicts (audit mode)](https://docs.cilium.io/en/stable/security/policy-creation/)
- Istio: [Envoy access logs](https://istio.io/latest/docs/tasks/observability/logs/access-log/), [Configure access logs with the Telemetry API](https://istio.io/latest/docs/tasks/observability/logs/telemetry-api/)
- Envoy: [Access log format and response flags](https://www.envoyproxy.io/docs/envoy/latest/configuration/observability/access_log/usage)
- CoreDNS: [log plugin](https://coredns.io/plugins/log/)
- OpenTelemetry: [Filelog receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/main/receiver/filelogreceiver)
- Kubernetes: [Auditing](https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/) (the API server's audit log)
