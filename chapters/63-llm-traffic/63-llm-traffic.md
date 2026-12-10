# Chapter 63: Optimizing LLM traffic

> **Exams:** CKNE · D3 Advanced Traffic Management (Optimizing LLM Traffic)
> **Difficulty:** Advanced
> **Time:** ~60 min reading, ~50 min lab
> **Lab tier:** 1 (kind, profile `calico`, with Istio installed by the lab)
> **Prerequisites:** Chapter 44 (HTTP), Chapter 55 (endpoints), Chapter 57 (Gateway API, Envoy), Chapter 61 (Istio)

## Learning objectives

After this chapter you can:

- Explain why round-robin load balancing works poorly for large language model (LLM) servers, in terms of tokens, queues, and caches
- Describe the Gateway API Inference Extension: the InferencePool, the endpoint picker, and how a gateway asks the picker where to send each request
- Route an OpenAI-style API through a Gateway to an InferencePool, and check every link of that chain
- Set route timeouts that fit long and streamed responses
- Choose what happens when the endpoint picker is down, and roll out a new model version by weight
- Name the other levers for inference traffic: model-aware routing, token-based rate limits, priorities, and autoscaling on queue depth

## Concepts

### What makes inference traffic different

A **large language model (LLM)** generates text one **token** (a word or
part of a word) at a time. Clients reach it through a **model server**
(vLLM, SGLang, and others) that speaks the OpenAI-style HTTP API: a
`POST /v1/completions` or `/v1/chat/completions` with a JSON body naming the
model and carrying the **prompt**, answered with the generated text, either
in one response or **streamed** token by token as server-sent events.

To a load balancer, these requests look like any other HTTP POST. They are not:

- **Their cost varies enormously.** A request with a short prompt and
  `max_tokens: 5` takes milliseconds; one with a long document and 2,000
  output tokens keeps a GPU busy for a minute. Two latencies matter: the
  **time to first token** (TTFT), which the user waits through before
  anything appears, and the **inter-token latency** after that.
- **A model server has a few slots, then a queue.** It runs a limited batch
  of requests at once (vLLM's `--max-num-seqs`); the rest wait. A replica
  busy with three long generations can have requests queueing while its
  neighbour is idle.
- **Model servers keep state.** The **KV cache** holds the attention data
  of the requests in progress; when it is full, the server must stop
  accepting work or evict. **Prefix caching** keeps the cache of a prompt's
  beginning (a shared system prompt, an earlier chat turn) so the next
  request that starts the same way skips that work, but only on the same
  replica. **LoRA adapters**, small fine-tuned add-ons to a base model, are
  loaded into some replicas and not others.
- **The hardware is expensive.** An idle GPU next to an overloaded one is
  money burned and latency added.

Round robin, and kube-proxy's random choice, assume every request costs the
same and every replica is the same. For LLMs, the right replica is the one
with free slots, free cache, the right adapter, and ideally the prompt's
prefix already cached, and only the model servers' own metrics say which
one that is.

### The Gateway API Inference Extension

The **Gateway API Inference Extension** (a Kubernetes SIG Network project)
adds that knowledge to Gateway API implementations without changing the
Gateway API itself. It has two parts.

An **InferencePool** (`inference.networking.k8s.io/v1`) is a group of model
server Pods, much like a Service without a ClusterIP:

```yaml
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata:
  name: chat
spec:
  selector:
    matchLabels:
      app: chat              # the model server Pods
  targetPorts:
  - number: 8000             # the port they serve on
  endpointPickerRef:
    name: chat-epp           # the Service of the endpoint picker
    port:
      number: 9002
    failureMode: FailOpen    # or FailClose: what to do when the picker does not answer
```

An HTTPRoute sends traffic to it by naming it as a backend, with its group
and kind, where it would otherwise name a Service:

```yaml
backendRefs:
- group: inference.networking.k8s.io
  kind: InferencePool
  name: chat
```

The **endpoint picker** (EPP) is the brains. It watches the pool's Pods,
scrapes each model server's metrics (requests running and waiting, KV cache
use, loaded adapters), and, for every request, scores the Pods and names
one. The gateway asks it through Envoy's **external processing** (`ext_proc`)
filter: Envoy streams the request's headers and body to the picker over
gRPC, the picker answers with the chosen Pod's address in a header, and
Envoy sends the request there instead of choosing an endpoint itself.

Since version 1.6 the extension project keeps the API (InferencePool) and a
minimal reference picker; the full-featured picker, with its pluggable
scorers, lives in the **llm-d** project's router (`llm-d-router`), which this
chapter uses. Its default profile combines three scorers: queue depth, KV
cache use, and prefix-cache affinity.

Several gateways implement the extension: Istio, kgateway, agentgateway,
Envoy AI Gateway, NGINX Gateway Fabric, and GKE's gateway. Istio needs it
switched on in `istiod` (`ENABLE_GATEWAY_API_INFERENCE_EXTENSION`).

### Packet walk: a completion request through an InferencePool

A client in the cluster sends a completion request to the Gateway; three
model server Pods are in the pool, and `chat-a` is busy.

```mermaid
sequenceDiagram
    participant C as client Pod
    participant G as Gateway (Envoy)
    participant E as endpoint picker
    participant A as chat-a (busy)
    participant B as chat-b
    E->>A: scrape /metrics (running 1, waiting 3)
    E->>B: scrape /metrics (running 0, waiting 0)
    C->>G: POST /v1/completions {"model": ..., "prompt": ...}
    Note over G: HTTPRoute matches /v1;<br>the backend is the InferencePool chat
    G->>E: ext_proc: request headers and body
    Note over E: score the pool's Pods:<br>queue, KV cache, prefix
    E->>G: x-gateway-destination-endpoint: (chat-b IP):8000
    G->>B: POST /v1/completions
    B->>G: generated text (streamed, if asked)
    G->>C: response
```

*Text description:* the endpoint picker keeps scraping the model servers'
metrics in the background. A request reaches the Gateway, whose HTTPRoute
names the InferencePool as the backend. Before forwarding, Envoy hands the
request to the endpoint picker over `ext_proc`; the picker scores the pool's
Pods, prefers the idle `chat-b` over the busy `chat-a`, and returns its
address and port in the header `x-gateway-destination-endpoint`. Envoy forwards the request to that Pod and returns
the response, token by token if the client asked for a stream.

> **Why this matters for Kubernetes:** an InferencePool turns "which Pod?"
> from a blind choice into a decision made with the model servers' own
> numbers, which is the difference between a full GPU fleet and one with
> long queues on some replicas and idle ones next to them.

### Other levers for inference traffic

The picker is one tool among several:

- **Timeouts that fit.** Proxies and load balancers often cap requests at 15
  to 60 seconds (Envoy's own default route timeout is 15 seconds; Istio
  switches it off). A long generation needs a longer route timeout
  (`timeouts.request` on the HTTPRoute rule), or the client gets a `504`
  while the GPU keeps working on an answer nobody will read. A streamed
  response is still one request until its last token.
- **What if the picker is down?** `failureMode: FailOpen` lets the gateway
  pick a Pod itself when the picker does not answer (traffic keeps flowing,
  without smart choices); `FailClose` rejects the requests instead.
- **Model-aware routing.** The model name is in the JSON body, not in the
  path. **Body-based routing** copies it into a header
  (`X-Gateway-Model-Name`) so ordinary HTTPRoute header matches can send
  each model, or each adapter, to its own pool.
- **Rolling out a new model.** Two InferencePools behind one route rule,
  with `weight`s on the backendRefs, split traffic between a model version
  and its successor, as Chapter 57 split traffic between Services.
- **Priorities and fairness.** The llm-d router's InferenceObjective gives
  workloads a priority, so the picker sheds or queues low-priority requests
  first when the pool is saturated.
- **Token-based rate limits.** Requests per second says little when one
  request can cost a thousand times another; AI gateways (Envoy AI Gateway,
  agentgateway) can count tokens instead.
- **Autoscaling on the right signal.** CPU says little about a GPU server;
  scale on queue length or KV cache use, the same metrics the picker reads.

## Guided walkthrough

The walkthrough runs on the default `calico` profile, with no GPU: three
simulated model servers (`llm-d-inference-sim`) answer the OpenAI-style API
like vLLM, with made-up text but real timing, queues, and vLLM's metrics. If
Chapter 61's Istio is still installed, remove it first
(`make teardown CH=61`).

```bash
make cluster
```

The manifests are in `chapters/63-llm-traffic/manifests/`.

### Step 1: The CRDs and Istio with the extension switched on

The Gateway API CRDs, then the Inference Extension's (InferencePool), then
Istio's `minimal` profile (only `istiod`) with the extension switched on:

```bash
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.1/standard-install.yaml
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/v1.6.2/manifests.yaml
istioctl install -y --set profile=minimal --set values.pilot.env.SUPPORT_GATEWAY_API_INFERENCE_EXTENSION=true --set values.pilot.env.ENABLE_GATEWAY_API_INFERENCE_EXTENSION=true
kubectl api-resources --api-group=inference.networking.k8s.io
```

```text
customresourcedefinition.apiextensions.k8s.io/inferencepoolimports.inference.networking.x-k8s.io serverside-applied
customresourcedefinition.apiextensions.k8s.io/inferencepools.inference.networking.k8s.io serverside-applied
✔ Istio core installed ⛵️
✔ Istiod installed 🧠
✔ Installation complete
NAME             SHORTNAMES   APIVERSION                       NAMESPACED   KIND
inferencepools   infpool      inference.networking.k8s.io/v1   true         InferencePool
```

(The first command's long list of Gateway API CRDs is left out.) The
InferencePool is `v1`, stable; the second CRD, `InferencePoolImport`, is
alpha and serves pools across clusters.

### Step 2: Three model servers

`model-servers.yaml` creates the namespace `llm`, a client, and the
Deployment `chat`: three replicas of the simulator, serving the model
`kbook/chat-8b` and a LoRA adapter `reviews` on port 8000. Each runs one
request at a time (`--max-num-seqs=1`), so queues build quickly, and takes
100 ms to the first token and 50 ms per token after that:

```yaml
          args:
            - --model=kbook/chat-8b             # the model name clients ask for
            - --port=8000
            - --max-num-seqs=1                  # one request at a time; the rest queue
            - --time-to-first-token=100ms
            - --inter-token-latency=50ms
            - --max-loras=2
            - '--lora-modules={"name": "reviews"}'  # a LoRA adapter on top of the base model
```

```bash
kubectl apply -f chapters/63-llm-traffic/manifests/model-servers.yaml
kubectl -n llm wait --for=condition=Available deployment --all --timeout=300s
```

```bash
kubectl -n llm get pods -o wide
```

```text
NAME                      READY   STATUS    RESTARTS   AGE   IP                NODE            NOMINATED NODE   READINESS GATES
chat-9446874cb-84xhs      1/1     Running   0          16s   192.168.29.141    kbook-worker2   <none>           <none>
chat-9446874cb-kbr2q      1/1     Running   0          16s   192.168.145.212   kbook-worker    <none>           <none>
chat-9446874cb-kxs5w      1/1     Running   0          16s   192.168.145.214   kbook-worker    <none>           <none>
client-856c5bd9d7-5fggf   1/1     Running   0          16s   192.168.145.213   kbook-worker    <none>           <none>
```

Ask one model server directly, the way any OpenAI-style client would: list
its models, then ask for a completion of at most 20 tokens:

```bash
P=$(kubectl -n llm get pod -l app=chat -o jsonpath='{.items[0].status.podIP}')
kubectl -n llm exec deploy/client -- curl -s http://$P:8000/v1/models | jq -r '.data[].id'
kubectl -n llm exec deploy/client -- curl -s http://$P:8000/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Why is the sky blue?", "max_tokens": 20}' | jq .
```

```text
kbook/chat-8b
reviews
```

```json
{
  "id": "cmpl-88ec79c0-0a54-5148-93be-eb5e4d228293",
  "model": "kbook/chat-8b",
  "object": "text_completion",
  "created": 1796921107,
  "usage": {
    "prompt_tokens": 6,
    "completion_tokens": 2,
    "total_tokens": 8,
    "prompt_tokens_details": {
      "cached_tokens": 0
    }
  },
  "choices": [
    {
      "index": 0,
      "finish_reason": "stop",
      "text": "Alas, "
    }
  ]
}
```

The `usage` block counts tokens: what the request cost. The simulator's
answers are nonsense, and short unless the request sets `"ignore_eos":
true`, which makes it generate all `max_tokens`. Its metrics are vLLM's,
and they are what the endpoint picker will read:

```bash
kubectl -n llm exec deploy/client -- curl -s http://$P:8000/metrics | grep -E '^vllm:(num_requests_running|num_requests_waiting|kv_cache_usage_perc)'
```

```text
vllm:kv_cache_usage_perc{model_name="kbook/chat-8b"} 0
vllm:num_requests_running{model_name="kbook/chat-8b"} 0
vllm:num_requests_waiting{model_name="kbook/chat-8b"} 0
```

### Step 3: The endpoint picker and the pool

`chat-epp.yaml` runs the llm-d endpoint picker for a pool named `chat`. It
has a ServiceAccount with a Role to read Pods and InferencePools, a
ConfigMap with its scoring profile, the Deployment, a Service for its gRPC
port 9002, and an Istio DestinationRule, because the picker serves
`ext_proc` over TLS with a certificate of its own. The profile:

```yaml
    plugins:
    - type: queue-scorer
    - type: kv-cache-utilization-scorer
    - type: prefix-cache-scorer
    - type: metrics-data-source
      parameters:
        scheme: "http"
        path: "/metrics"
    - type: core-metrics-extractor
    schedulingProfiles:
    - name: default
      plugins:
      - pluginRef: queue-scorer
        weight: 2
      - pluginRef: kv-cache-utilization-scorer
        weight: 2
      - pluginRef: prefix-cache-scorer
        weight: 3
```

The picker is told which pool it serves with `--pool-name=chat` and
`--pool-namespace=llm`. `chat-pool.yaml` is the pool itself: Pods labelled
`app: chat`, port 8000, picker `chat-epp` on 9002, and `failureMode:
FailOpen`.

```bash
kubectl apply -f chapters/63-llm-traffic/manifests/chat-epp.yaml
kubectl apply -f chapters/63-llm-traffic/manifests/chat-pool.yaml
kubectl -n llm wait --for=condition=Available deployment/chat-epp --timeout=300s
```

```bash
kubectl -n llm get inferencepool chat
kubectl -n llm get deployment chat-epp
```

```text
NAME   AGE
chat   7s
NAME       READY   UP-TO-DATE   AVAILABLE   AGE
chat-epp   1/1     1            1           8s
```

### Step 4: A Gateway and a route to the pool

`gateway.yaml` creates a Gateway `inference-gw` of class `istio`, and an
HTTPRoute `chat` that sends `/v1` to the InferencePool. kind has no load
balancer, so the annotation `networking.istio.io/service-type: ClusterIP`
gives the Gateway a ClusterIP Service; without it, the Gateway would wait
for an external address and report `Programmed=False`. Clients in the
cluster use it by name.

```yaml
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /v1
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: chat
```

```bash
kubectl apply -f chapters/63-llm-traffic/manifests/gateway.yaml
kubectl -n llm wait --for=condition=Available deployment/inference-gw-istio --timeout=120s
kubectl -n llm get gateway inference-gw
kubectl -n llm get httproute chat -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status}{"\n"}{end}'
kubectl -n llm get inferencepool chat -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status}{"\n"}{end}'
kubectl -n llm get services
```

```text
deployment.apps/inference-gw-istio condition met
NAME           CLASS   ADDRESS                                    PROGRAMMED   AGE
inference-gw   istio   inference-gw-istio.llm.svc.cluster.local   True         12s
Accepted=True
ResolvedRefs=True
Accepted=True
ResolvedRefs=True
NAME                 TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)            AGE
chat-epp             ClusterIP   10.96.44.58     <none>        9002/TCP           22s
chat-ip-31e06f7d     ClusterIP   None            <none>        54321/TCP          12s
inference-gw-istio   ClusterIP   10.96.139.233   <none>        15021/TCP,80/TCP   12s
```

Both the route and the pool report their status per Gateway: the pool's
`Accepted` and `ResolvedRefs` say that `inference-gw` uses it and found its
picker. Istio made two Services: `inference-gw-istio` for the Gateway's
Envoy, and a headless `chat-ip-…` that it uses internally to track the
pool's Pods. (Wait for the Gateway's Deployment: `Programmed=True` alone
does not mean its Envoy is already listening.) Now ask through the Gateway:

```bash
kubectl -n llm exec deploy/client -- curl -s -i http://inference-gw-istio.llm.svc.cluster.local/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Why is the sky blue?", "max_tokens": 20}'
```

```text
HTTP/1.1 200 OK
x-envoy-upstream-service-time: 177
x-went-into-resp-headers: true
x-inference-port: 8000
server: istio-envoy
date: Thu, 10 Dec 2026 16:45:31 GMT
content-type: application/json
x-inference-pod: chat-9446874cb-84xhs
transfer-encoding: chunked

{"id":"cmpl-0aec0e73-ba43-5bdb-96c6-95bb0d8f3f1e","model":"kbook/chat-8b","object":"text_completion","created":1796921132,"usage":{"prompt_tokens":6,"completion_tokens":2,"total_tokens":8,"prompt_tokens_details":{"cached_tokens":0}},"choices":[{"index":0,"finish_reason":"stop","text":"Today is "}]}
```

The simulator names the Pod that answered in `x-inference-pod`; the rest of
this chapter reads that header. `x-went-into-resp-headers` comes from the
picker, which also handles the response: requests that bypass the picker
(Step 7) arrive without it. The picker tells Envoy where to go with the request header
`x-gateway-destination-endpoint` (the Pod's address and port), which
Envoy's `ext_proc` trace log shows.

### Step 5: Watch the picker choose

Send the same prompt six times, then six different prompts:

```bash
kubectl -n llm exec deploy/client -- sh -c 'for i in 1 2 3 4 5 6; do curl -s -o /dev/null -D - http://inference-gw-istio.llm.svc.cluster.local/v1/completions -H "Content-Type: application/json" -d "{\"model\": \"kbook/chat-8b\", \"prompt\": \"Why is the sky blue?\", \"max_tokens\": 5}" | grep x-inference-pod; done'
kubectl -n llm exec deploy/client -- sh -c 'for i in 1 2 3 4 5 6; do curl -s -o /dev/null -D - http://inference-gw-istio.llm.svc.cluster.local/v1/completions -H "Content-Type: application/json" -d "{\"model\": \"kbook/chat-8b\", \"prompt\": \"Prompt number $i\", \"max_tokens\": 5}" | grep x-inference-pod; done'
```

```text
x-inference-pod: chat-9446874cb-84xhs
x-inference-pod: chat-9446874cb-84xhs
x-inference-pod: chat-9446874cb-84xhs
x-inference-pod: chat-9446874cb-84xhs
x-inference-pod: chat-9446874cb-84xhs
x-inference-pod: chat-9446874cb-84xhs
x-inference-pod: chat-9446874cb-84xhs
x-inference-pod: chat-9446874cb-kbr2q
x-inference-pod: chat-9446874cb-kxs5w
x-inference-pod: chat-9446874cb-84xhs
x-inference-pod: chat-9446874cb-kbr2q
x-inference-pod: chat-9446874cb-kxs5w
```

The same prompt always went to `84xhs`, which answered it first: the
prefix-cache scorer prefers the Pod that has the prompt's beginning cached.
Different prompts, with nothing cached anywhere, spread over all three.

Now make one Pod busy: send four long generations (200 tokens each, about
10 seconds apiece) straight to `kxs5w`, in the background, and look at its
metrics:

```bash
BUSY=$(kubectl -n llm get pod -l app=chat -o jsonpath='{.items[2].metadata.name}')
BIP=$(kubectl -n llm get pod $BUSY -o jsonpath='{.status.podIP}')
kubectl -n llm exec deploy/client -- sh -c "for i in 1 2 3 4; do curl -s -m 120 -o /dev/null http://$BIP:8000/v1/completions -H 'Content-Type: application/json' -d '{\"model\": \"kbook/chat-8b\", \"prompt\": \"Write a long story\", \"max_tokens\": 200, \"ignore_eos\": true}' & done; wait" &
kubectl -n llm exec deploy/client -- curl -s http://$BIP:8000/metrics | grep -E '^vllm:num_requests_(running|waiting)'
```

```text
vllm:num_requests_running{model_name="kbook/chat-8b"} 1
vllm:num_requests_waiting{model_name="kbook/chat-8b"} 3
```

While it works through its queue, send six
requests through the Gateway, and the same six through a plain Service
over the same Pods, printing who answered, the status, and the time:

```bash
kubectl -n llm expose deployment chat --name=chat-rr --port=8000
kubectl -n llm exec deploy/client -- sh -c 'for i in 1 2 3 4 5 6; do curl -s -o /dev/null -D - -w "%{http_code} %{time_total}s\n" http://inference-gw-istio.llm.svc.cluster.local/v1/completions -H "Content-Type: application/json" -d "{\"model\": \"kbook/chat-8b\", \"prompt\": \"Question $i\", \"max_tokens\": 5}" | grep -iE "^x-inference-pod|s$" | tr -d "\r" | paste -sd" "; done'
kubectl -n llm exec deploy/client -- sh -c 'for i in 1 2 3 4 5 6; do curl -s -o /dev/null -D - -w "%{http_code} %{time_total}s\n" http://chat-rr:8000/v1/completions -H "Content-Type: application/json" -d "{\"model\": \"kbook/chat-8b\", \"prompt\": \"Question $i\", \"max_tokens\": 5}" | grep -iE "^x-inference-pod|s$" | tr -d "\r" | paste -sd" "; done'
```

```text
x-inference-pod: chat-9446874cb-kbr2q 200 0.413108s
x-inference-pod: chat-9446874cb-84xhs 200 0.161579s
x-inference-pod: chat-9446874cb-kbr2q 200 0.131167s
x-inference-pod: chat-9446874cb-84xhs 200 0.313812s
x-inference-pod: chat-9446874cb-kbr2q 200 0.168898s
x-inference-pod: chat-9446874cb-84xhs 200 0.161132s
X-Inference-Pod: chat-9446874cb-84xhs 200 0.410107s
X-Inference-Pod: chat-9446874cb-kxs5w 200 42.116069s
X-Inference-Pod: chat-9446874cb-kxs5w 200 0.104089s
X-Inference-Pod: chat-9446874cb-84xhs 200 0.104856s
X-Inference-Pod: chat-9446874cb-kxs5w 200 0.105227s
X-Inference-Pod: chat-9446874cb-kbr2q 200 0.261856s
```

The picker kept every request off the busy Pod. kube-proxy picked at
random, and its second request waited 42 seconds behind the four long
generations; by its third, the queue was empty. (Envoy writes header names
in lower case; the simulator's own response does not.)

Prefix affinity and load pull in opposite directions, and the weights
decide. With this profile (prefix 3, queue 2), a request whose prompt a busy
Pod has cached can still go to that Pod: in one run of this step, the
prompt `Why is the sky blue?` followed its cache to the busy Pod and waited
114 seconds. Tuning the weights is part of running a picker.

```bash
kubectl -n llm delete service chat-rr
```

### Step 6: Timeouts and streams

A 100-token answer takes more than five seconds (100 tokens at 50 ms each):

```bash
kubectl -n llm exec deploy/client -- curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' http://inference-gw-istio.llm.svc.cluster.local/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Tell me more", "max_tokens": 100, "ignore_eos": true}'
```

```text
200 6.650038s
```

Give the route rule a 3-second request timeout, a web-style value, and ask
again:

```bash
kubectl -n llm patch httproute chat --type=json -p '[{"op": "add", "path": "/spec/rules/0/timeouts", "value": {"request": "3s"}}]'
kubectl -n llm exec deploy/client -- curl -s -w '\n%{http_code} %{time_total}s\n' http://inference-gw-istio.llm.svc.cluster.local/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Tell me even more", "max_tokens": 100, "ignore_eos": true}'
```

```text
upstream request timeout
504 3.024747s
```

Envoy gave up after three seconds; the model server did not, and generated
the rest of the answer for nobody. Set the timeout to what the longest
answer needs (here 300 seconds) and ask for a stream: the answer arrives
as server-sent events, one `data:` line per token, and the request stays
open until `data: [DONE]`:

```bash
kubectl -n llm patch httproute chat --type=json -p '[{"op": "replace", "path": "/spec/rules/0/timeouts/request", "value": "300s"}]'
kubectl -n llm exec deploy/client -- curl -s -N http://inference-gw-istio.llm.svc.cluster.local/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Hello", "max_tokens": 3, "stream": true, "ignore_eos": true}'
```

```text
data: {"id":"cmpl-9c01a3c8-e381-5325-949d-e191cbee2a66","model":"kbook/chat-8b","object":"text_completion","created":1796921222,"usage":null,"choices":[{"index":0,"finish_reason":null,"text":"Give "}]}

data: {"id":"cmpl-9c01a3c8-e381-5325-949d-e191cbee2a66","model":"kbook/chat-8b","object":"text_completion","created":1796921222,"usage":null,"choices":[{"index":0,"finish_reason":null,"text":"a "}]}

data: {"id":"cmpl-9c01a3c8-e381-5325-949d-e191cbee2a66","model":"kbook/chat-8b","object":"text_completion","created":1796921222,"usage":null,"choices":[{"index":0,"finish_reason":null,"text":"man "}]}

data: {"id":"cmpl-9c01a3c8-e381-5325-949d-e191cbee2a66","model":"kbook/chat-8b","object":"text_completion","created":1796921222,"usage":null,"choices":[{"index":0,"finish_reason":"length","text":""}]}

data: [DONE]

```

A stream starts sooner but is still one request: the route's timeout counts
until its last token.

### Step 7: When the picker is down

Scale the picker to zero. The pool says `FailOpen`, so the Gateway picks a
Pod itself:

```bash
kubectl -n llm scale deployment chat-epp --replicas=0
kubectl -n llm exec deploy/client -- curl -s -o /dev/null -w '%{http_code}\n' http://inference-gw-istio.llm.svc.cluster.local/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Hello", "max_tokens": 5}'
```

```text
200
```

With `FailClose`, the default, the Gateway refuses instead:

```bash
kubectl -n llm patch inferencepool chat --type=merge -p '{"spec": {"endpointPickerRef": {"failureMode": "FailClose"}}}'
kubectl -n llm exec deploy/client -- curl -s -o /dev/null -w '%{http_code}\n' http://inference-gw-istio.llm.svc.cluster.local/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Hello", "max_tokens": 5}'
```

```text
500
```

The Gateway's log shows why:

```bash
kubectl -n llm logs deploy/inference-gw-istio | grep ext_proc | tail -1
```

```text
2026-12-10T16:37:19.187864Z	warning	envoy ext_proc external/envoy/source/extensions/filters/http/ext_proc/ext_proc.cc:1977	[Tags: "ConnectionId":"131","StreamId":"15241168589015917579"] Received gRPC error on stream: 14, message no healthy upstream{no_healthy_upstream}	thread=30
```

Envoy asked the picker's cluster and found no endpoint.

Bring the picker back:

```bash
kubectl -n llm scale deployment chat-epp --replicas=1
kubectl -n llm rollout status deployment/chat-epp --timeout=120s
kubectl -n llm exec deploy/client -- curl -s -o /dev/null -w '%{http_code}\n' http://inference-gw-istio.llm.svc.cluster.local/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Hello", "max_tokens": 5}'
```

```text
Waiting for deployment "chat-epp" rollout to finish: 0 out of 1 new replicas have been updated...
Waiting for deployment "chat-epp" rollout to finish: 0 of 1 updated replicas are available...
deployment "chat-epp" successfully rolled out
200
```

The picker's Deployment in `chat-epp.yaml` has one line of its own, not in
the llm-d chart: a `startupProbe` on port 9002. The picker generates its
TLS certificate before it opens that port, which took about nine seconds
on a small node, while its readiness check (on port 9003) already passed;
without the probe, requests in that gap failed as if the picker were down.
Which failure mode is right depends on the service: `FailOpen` keeps
answering with blind balancing, `FailClose` protects the model servers from
it. Either way, run more than one picker replica in production.

Clean up the walkthrough:

```bash
kubectl delete namespace llm
istioctl uninstall --purge -y
kubectl delete namespace istio-system
kubectl delete -f https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/v1.6.2/manifests.yaml
```

Leave the Gateway API CRDs installed if another chapter's lab uses them.

### Useful commands from this chapter

| Command | What it does |
| --- | --- |
| `kubectl get inferencepools` (`infpool`) | the pools of a namespace |
| `kubectl get inferencepool <pool> -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status}{"\n"}{end}'` | does each Gateway accept the pool and find its picker? |
| `curl -s http://<pod>:8000/v1/models` | the models (and adapters) a model server serves |
| `curl -s http://<pod>:8000/metrics \| grep ^vllm:num_requests` | a model server's running and waiting requests |
| `curl -s -o /dev/null -D - -w '%{http_code} %{time_total}s\n' ...` | headers, status, and time of a request |
| `curl -s -N ... -d '{..., "stream": true}'` | watch a streamed answer arrive |
| `kubectl logs deploy/<gateway>-istio` | `ext_proc` errors when the gateway cannot reach the picker |
| `istioctl proxy-config log deploy/<gateway>-istio --level ext_proc:trace` | log what the picker tells Envoy (set it back to `warning`) |
| `istioctl install --set values.pilot.env.ENABLE_GATEWAY_API_INFERENCE_EXTENSION=true ...` | switch the extension on in Istio |

## Hands-on lab

Start (or restart) the lab:

```bash
make lab CH=63
```

The lab runs on the `calico` profile. Setup installs what it needs and is
missing: the Gateway API and Inference Extension CRDs, and Istio with the
Inference Extension switched on (teardown removes what it installed). If
Chapter 61's Istio is still installed, run `make teardown CH=61` first.

In the namespace `ch63-llm`:

- The Deployment `chat` runs three simulated model servers (label
  `app: chat`, port 8000, model `kbook/chat-8b`), also reachable through the
  Service `chat-svc`. `chat-epp` is an endpoint picker configured for an
  InferencePool named `chat`, which does not exist yet; until it does, the
  picker is not Ready, and its log says `Pool is not initialized`.
- The Deployment `chat-v2` runs one server of the next version (label
  `app: chat-v2`), behind the InferencePool `chat-v2` and its picker
  `chat-v2-epp`. That picker is down for maintenance (0 replicas), and must
  stay down.
- The Gateway `llm-gw` (Service `llm-gw-istio`) has two HTTPRoutes: `chat`
  sends `/v1` to the Service `chat-svc`, and `chat-v2` sends `/v1` requests
  with the header `x-model-version: v2` to the InferencePool `chat-v2`.
- `client` is a netshoot Pod to test from. Every response carries the
  header `x-inference-pod` with the name of the Pod that answered.

Test with, for example:

```bash
kubectl -n ch63-llm exec deploy/client -- curl -s -i http://llm-gw-istio.ch63-llm.svc.cluster.local/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Hello", "max_tokens": 5}'
```

Type `make check CH=63` after each task. Solutions:
`chapters/63-llm-traffic/lab/solutions.md`.

### Task 1: A pool for chat

- An InferencePool `chat` in `ch63-llm` selects the Pods labelled `app: chat`, on port 8000
- Its endpoint picker is the Service `chat-epp`, port 9002

### Task 2: Route to the pool

- The `/v1` rule of the HTTPRoute `chat` sends requests to the InferencePool `chat`, and no longer to the Service `chat-svc`
- The route is accepted by `llm-gw`, with its references resolved, and requests through `llm-gw` reach the `chat` Pods

### Task 3: Long answers

A completion of 100 tokens takes about five seconds, and fails through the
Gateway today.

- The `/v1` rule of the HTTPRoute `chat` allows requests of up to 120 seconds
- A 100-token completion through `llm-gw` succeeds

### Task 4: Version 2 without its picker

Requests with `x-model-version: v2` get a `500`.

- Requests through `llm-gw` with the header `x-model-version: v2` are answered by `chat-v2`
- The endpoint picker `chat-v2-epp` stays at 0 replicas

### Task 5: A canary for version 2

This task builds on Task 4: the canary requests go to the pool `chat-v2`.

- The `/v1` rule of the HTTPRoute `chat` has two backends: the InferencePool `chat` with weight 3, and the InferencePool `chat-v2` with weight 1
- Requests through `llm-gw` without the header are answered by both pools

## Exam tips

> **Exam tip:** An InferencePool backendRef needs `group:
> inference.networking.k8s.io` and `kind: InferencePool`, and no port.
> Without them the route looks for a Service of that name, and its status
> shows `ResolvedRefs=False`.

> **Exam tip:** Follow the chain from the route: the HTTPRoute's status,
> then the InferencePool's status (`Accepted` and `ResolvedRefs` per
> Gateway), then the picker Deployment, then the model servers' `/metrics`.
> A `500` on every request with a healthy route usually means the picker is
> unreachable and the pool fails closed.

> **Exam tip:** An endpoint picker serves one pool, named in its
> `--pool-name` and `--pool-namespace` arguments, and stays not Ready (its
> log says `Pool is not initialized`) until that pool exists. A picker that
> never becomes Ready often means a pool with a different name.

> **Exam tip:** Test inference routes with small `max_tokens` values, and
> measure with `curl -w '%{http_code} %{time_total}'`. A test request that
> generates hundreds of tokens takes long enough to hide every other
> problem.

## Common mistakes

- **Pointing the route at the model servers' Service.** It works, and every
  request is spread blindly: the picker is never asked. Check that the
  backendRef's kind is `InferencePool`.
- **Leaving a web-style timeout on an inference route.** A few seconds is
  plenty for a web page and far too short for a long generation; the client
  gets a `504`, and the model server keeps working on the abandoned answer.
- **Forgetting to switch the extension on in the gateway.** Istio ignores
  InferencePool backends unless `istiod` runs with
  `ENABLE_GATEWAY_API_INFERENCE_EXTENSION=true`.
- **Missing the TLS setting to the picker.** The picker serves `ext_proc`
  over TLS with its own certificate; Istio needs a DestinationRule with
  `tls.mode: SIMPLE` (and `insecureSkipVerify` for a self-signed one).
- **Scaling the picker to zero with `FailClose`.** The pool stops serving
  altogether. Run more than one picker replica, or choose `FailOpen` if
  blind balancing is better than no service.
- **Expecting an even spread from a smart picker.** Prefix affinity
  deliberately sends a repeated prompt to the Pod that has it cached; that is
  the cache working, not a bug. When that Pod is busy, the scorer weights
  decide whether the cache or the queue wins.

<!-- QUESTIONS:START -->

## End-of-chapter questions

**1.** `CKNE` Why does round-robin load balancing work poorly in front of LLM model servers?

- **A.** Model servers cannot keep TCP connections open
- **B.** Requests differ greatly in cost and servers keep state (queues, KV cache, cached prefixes, loaded adapters), so equal shares of requests are not equal shares of work
- **C.** LLM requests use UDP
- **D.** Round robin cannot send POST requests

**2.** `CKNE` What is an InferencePool?

- **A.** A pool of GPUs that the scheduler assigns to Pods
- **B.** A Deployment type for model servers
- **C.** A Gateway API Inference Extension resource that groups model server Pods by label and port, and names the endpoint picker that chooses among them
- **D.** An Istio resource that caches model responses

**3.** `CKNE` How does a gateway such as Istio learn which Pod of an InferencePool should get a request?

- **A.** It reads the Pod list from the InferencePool's status
- **B.** It picks at random and retries on failure
- **C.** The model servers vote on the request
- **D.** Envoy's external processing (`ext_proc`) filter sends the request's headers and body to the endpoint picker over gRPC, and the picker answers with the chosen Pod's address

**4.** `CKNE` Which signals does the llm-d endpoint picker's default profile use to score model server Pods?

- **A.** Queue depth, KV cache use, and how much of the prompt's prefix each Pod has cached
- **B.** CPU and memory use from the metrics server
- **C.** The Pods' age and restart count
- **D.** Round-trip time measured with ICMP

**5.** `CKNE` In this chapter's walkthrough, every request with the same prompt went to the same Pod while all Pods were idle. Why?

- **A.** Session affinity on the Gateway's Service
- **B.** The prefix-cache scorer prefers the Pod that has already processed that prompt's beginning, because it can reuse the cached work
- **C.** The other two Pods were not ready
- **D.** Istio hashes the client's IP address

**6.** `CKNE` A model server takes 40 seconds to generate a long answer, but clients get `504 upstream request timeout` after 15 seconds. What is the fix in Gateway API?

- **A.** Raise `max_tokens` in the request
- **B.** Add a retry policy
- **C.** Raise `timeouts.request` on the HTTPRoute rule to cover the longest expected generation
- **D.** Switch the Service to `sessionAffinity: ClientIP`

**7.** `CKNE` An InferencePool's endpoint picker is down, and every request through the Gateway gets a 500. What does `failureMode: FailOpen` change?

- **A.** Nothing; it only affects TLS
- **B.** The gateway restarts the picker
- **C.** The gateway returns 503 instead of 500
- **D.** The gateway chooses a Pod of the pool itself when the picker does not answer, so requests keep flowing without the picker's smart choices

**8.** `CKNE` How do you send 10% of a route's traffic to a new model version served by its own InferencePool?

- **A.** Two backendRefs on the route rule, both of kind InferencePool, with weights 9 and 1
- **B.** One InferencePool selecting both versions' Pods
- **C.** An annotation on the InferencePool
- **D.** Scale the new version to 10% of the old one's replicas behind one Service

**9.** `CKNE` The model name of an OpenAI-style request is in its JSON body. How can an HTTPRoute send each model to its own pool?

- **A.** HTTPRoute can match JSON body fields directly
- **B.** Body-based routing copies the model name into a header (`X-Gateway-Model-Name`), and the route matches that header
- **C.** Each model must use its own path prefix chosen by the client
- **D.** It cannot; one Gateway serves one model

**10.** `CKNE` Why do AI gateways offer rate limits counted in tokens instead of requests?

- **A.** Tokens are easier to count than requests
- **B.** Kubernetes cannot count requests
- **C.** One request can cost a thousand times more than another, so tokens measure the actual load and cost
- **D.** Requests cannot be rate limited over HTTP/2

**11.** `CKNE` Which signal is the best basis for autoscaling a pool of LLM model servers?

- **A.** Pod CPU use
- **B.** The number of TCP connections to the Service
- **C.** The Gateway's request rate
- **D.** Queue depth or KV cache use reported by the model servers

**12. (Task)** `CKNE` In namespace `ai`, the model server Pods are labelled `app: llama` and serve on port 8000, and an endpoint picker Service `llama-epp` listens on port 9002. Create an InferencePool `llama` for them that keeps serving if the picker fails.

**13. (Task)** `CKNE` Gateway `ai-gw` in namespace `ai` exists. Create an HTTPRoute `llama` that sends every request whose path starts with `/v1` to the InferencePool `llama`, allows requests of up to 5 minutes, and check that the route was accepted.

**14. (Task)** `CKNE` Requests through Gateway `ai-gw` to the InferencePool `llama` take long and seem unevenly spread. Show how many requests each model server Pod is running and has waiting.

<details>
<summary>Answers</summary>

**1. B.** One request may take milliseconds and the next a minute of GPU time. A replica busy with long generations builds a queue while another sits idle, and only the replica that cached a prompt's prefix can skip recomputing it. Round robin sees none of that.

**2. C.** An InferencePool (`inference.networking.k8s.io/v1`) is like a Service without a ClusterIP: a `selector`, `targetPorts`, and an `endpointPickerRef`. HTTPRoutes name it as a backend instead of a Service.

**3. D.** The endpoint picker scores the pool's Pods from their metrics and the request itself, and returns the destination in a header (`x-gateway-destination-endpoint`). Envoy then forwards the request there.

**4. A.** Its default profile combines `queue-scorer`, `kv-cache-utilization-scorer`, and `prefix-cache-scorer`, fed by the model servers' Prometheus metrics (for vLLM, `vllm:num_requests_waiting`, `vllm:kv_cache_usage_perc`, and others).

**5. B.** Prefix-cache affinity is one of the picker's scorers. When that Pod got busy, the queue scorer outweighed it and requests moved to idle Pods: the picker balances both.

**6. C.** The route's request timeout covers the whole response, streamed or not. Too short a timeout also wastes GPU time: the model server keeps generating an answer the gateway has already given up on.

**7. D.** `FailClose` (the default) rejects requests when the picker is unavailable; `FailOpen` falls back to the gateway's own load balancing. The chapter's walkthrough shows 200 with `FailOpen` and 500 with `FailClose` while the picker has no replicas.

**8. A.** Weighted backendRefs work for InferencePools as they do for Services (Chapter 57). Each pool keeps its own endpoint picker, so each version is balanced by its own metrics.

**9. B.** Gateway API matches paths, headers, query parameters, and methods, not bodies. A body-based router (an `ext_proc` component in front of the routing) extracts the model name into a header for ordinary header matches.

**10. C.** A per-request limit lets one client with huge prompts and long answers use far more of the model servers than another client with the same request rate. Counting prompt and completion tokens limits what really costs GPU time.

**11. D.** CPU says little about a GPU-bound server, and request rates hide how expensive each request is. Waiting requests and KV cache pressure show directly that the pool is short of capacity: the same metrics the endpoint picker reads.

**12.**

```bash
kubectl -n ai apply -f - <<'EOF'
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata:
  name: llama
spec:
  selector:
    matchLabels:
      app: llama
  targetPorts:
    - number: 8000
  endpointPickerRef:
    name: llama-epp
    port:
      number: 9002
    failureMode: FailOpen
EOF
```

The picker itself must be configured for this pool (its `--pool-name` and `--pool-namespace`); the pool only points at it.

**13.**

```bash
kubectl -n ai apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: llama
spec:
  parentRefs:
    - name: ai-gw
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /v1
      timeouts:
        request: 300s
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: llama
EOF
kubectl -n ai get httproute llama -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status}{"\n"}{end}'
```

Without `group` and `kind`, the backendRef means a Service named `llama`, and the route reports `ResolvedRefs=False`.

**14.**

```bash
for ip in $(kubectl -n ai get pods -l app=llama -o jsonpath='{.items[*].status.podIP}'); do
  echo "== $ip"
  kubectl -n ai run m --rm -i --restart=Never --image=nicolaka/netshoot:v0.14 -- \
    curl -s "http://$ip:8000/metrics" | grep -E '^vllm:num_requests_(running|waiting)'
done
kubectl -n ai logs deploy/llama-epp --tail=20
```

vLLM (and its simulator) report `vllm:num_requests_running` and `vllm:num_requests_waiting` on `/metrics`. A Pod with a long queue while others are idle means the picker is not in the path: check that the route's backendRef is the InferencePool, not a Service, and that the picker is running.

</details>

<!-- QUESTIONS:END -->

## Further reading

- Gateway API Inference Extension: [project site](https://gateway-api-inference-extension.sigs.k8s.io/) and [releases](https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases)
- Istio documentation: [Kubernetes Gateway API Inference Extension](https://istio.io/latest/docs/tasks/traffic-management/ingress/gateway-api-inference-extension/)
- llm-d: [the llm-d router](https://github.com/llm-d/llm-d-router) (endpoint picker, scorers, InferenceObjective) and [the inference simulator](https://github.com/llm-d/llm-d-inference-sim)
- vLLM documentation: [Metrics](https://docs.vllm.ai/en/latest/design/metrics.html)
