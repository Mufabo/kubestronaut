# Chapter 63 lab: solutions

Try each task before reading its solution. All commands use the namespace
`ch63-llm`; set a shorthand for the test request first:

```bash
ask() { kubectl -n ch63-llm exec deploy/client -- curl -s -o /dev/null -D - -w '%{http_code} %{time_total}s\n' "$@" http://llm-gw-istio.ch63-llm.svc.cluster.local/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Hello", "max_tokens": 5}' | grep -E 'x-inference-pod|s$'; }
```

## Task 1: A pool for chat

```bash
kubectl -n ch63-llm apply -f - <<'YAML'
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata:
  name: chat
spec:
  selector:
    matchLabels:
      app: chat
  targetPorts:
    - number: 8000
  endpointPickerRef:
    name: chat-epp
    port:
      number: 9002
YAML
```

The name matters: `chat-epp` was started with `--pool-name=chat`, so it picks
for a pool of exactly that name (`kubectl -n ch63-llm get deployment chat-epp
-o yaml` shows its arguments). Until that pool exists, the picker is not Ready;
with it, `kubectl -n ch63-llm get deployment chat-epp` turns to `1/1` within
seconds.

## Task 2: Route to the pool

```bash
kubectl -n ch63-llm edit httproute chat
```

Replace the backendRef `{name: chat-svc, port: 8000}` with:

```yaml
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: chat
```

An InferencePool backendRef has no port: the pool's `targetPorts` say where
the model servers listen. Then check the route and ask:

```bash
kubectl -n ch63-llm get httproute chat -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status}{"\n"}{end}'
ask
```

## Task 3: Long answers

The route still has the `timeouts: {request: 3s}` it was created with, so a
5-second generation ends with `504 upstream request timeout`. Change it to
`120s`:

```bash
kubectl -n ch63-llm edit httproute chat
```

```yaml
      timeouts:
        request: 120s
```

Test with a long completion:

```bash
kubectl -n ch63-llm exec deploy/client -- curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' http://llm-gw-istio.ch63-llm.svc.cluster.local/v1/completions -H 'Content-Type: application/json' -d '{"model": "kbook/chat-8b", "prompt": "Tell me more", "max_tokens": 100, "ignore_eos": true}'
```

## Task 4: Version 2 without its picker

```bash
ask -H 'x-model-version: v2'
kubectl -n ch63-llm get inferencepool chat-v2 -o jsonpath='{.spec.endpointPickerRef}'; echo
kubectl -n ch63-llm get deployment chat-v2-epp
```

The pool's picker has no replicas and its `failureMode` is `FailClose`, so the
Gateway rejects every request. With `FailOpen`, the Gateway picks a Pod
itself when the picker does not answer:

```bash
kubectl -n ch63-llm patch inferencepool chat-v2 --type=merge -p '{"spec": {"endpointPickerRef": {"failureMode": "FailOpen"}}}'
ask -H 'x-model-version: v2'
```

## Task 5: A canary for version 2

```bash
kubectl -n ch63-llm edit httproute chat
```

```yaml
      backendRefs:
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: chat
          weight: 3
        - group: inference.networking.k8s.io
          kind: InferencePool
          name: chat-v2
          weight: 1
```

Count who answers:

```bash
kubectl -n ch63-llm exec deploy/client -- sh -c 'for i in $(seq 40); do curl -s -o /dev/null -D - http://llm-gw-istio.ch63-llm.svc.cluster.local/v1/completions -H "Content-Type: application/json" -d "{\"model\": \"kbook/chat-8b\", \"prompt\": \"q$i\", \"max_tokens\": 2}" | grep x-inference-pod; done' | sort | uniq -c
```

Requests to `chat-v2` work because of Task 4: its pool now fails open.
