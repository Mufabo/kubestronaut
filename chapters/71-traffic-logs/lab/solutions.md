# Chapter 71 lab: solutions

Two helpers: `flows` asks the Hubble Relay, and Helm needs `CILIUM_VERSION`.

```bash
source versions.env
relay=$(kubectl -n kube-system get service hubble-relay -o jsonpath='{.spec.clusterIP}')
flows() { kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --server "$relay:80" "$@"; }
```

Tasks 1 and 3 both change Cilium's Helm release. If you change the ConfigMap
by hand for Task 1 and run `helm upgrade` for Task 3, Helm puts the old
exporter back. So change both through Helm.

## Task 1: Export what was denied

Write the exporter as Helm values:

```bash
cat > /tmp/export.yaml <<'EOF'
hubble:
  export:
    dynamic:
      enabled: true
      config:
        content:
          - name: denied
            filePath: /var/run/cilium/hubble/denied.log
            fieldMask:
              - time
              - verdict
              - drop_reason_desc
              - source.namespace
              - source.pod_name
              - destination.namespace
              - destination.pod_name
              - l4.TCP.destination_port
            includeFilters:
              - verdict: [DROPPED]
                destination_pod: ["ch71-bank/"]
EOF
helm upgrade cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" \
  -n kube-system --reuse-values -f /tmp/export.yaml
```

A list in a values file replaces the old list, so the exporter `all` is gone.
The agents notice the new ConfigMap within about two minutes, without a
restart. Then look at the node that runs `db`:

```bash
node=$(kubectl -n ch71-bank get pod -l app=db -o jsonpath='{.items[0].spec.nodeName}')
docker exec "$node" ls -l /var/run/cilium/hubble
docker exec "$node" tail -n 2 /var/run/cilium/hubble/denied.log
```

Both conditions are in one filter entry, so a flow must match both. In two
entries, the agents would write every dropped flow (prober's too) and every
flow to `ch71-bank`. `ch71-bank/` is a prefix: every Pod in the namespace.

If nothing changes, an agent's log has the reason:

```bash
kubectl -n kube-system logs -l k8s-app=cilium -c cilium-agent --tail=-1 --since=5m | grep -i exporter
```

## Task 2: Who was it?

```bash
flows --type policy-verdict --to-pod ch71-bank/db --last 30 --print-policy-names
```

The client with `policy-verdict:none INGRESS DENIED` is the denied one. Among
the allowed connections, look for the one that names `legacy-access`:

```bash
flows --type policy-verdict --to-pod ch71-bank/db --last 100 -o jsonpb \
  | jq -r '.flow | select(.ingress_allowed_by != null) | "\(.source.pod_name) \([.ingress_allowed_by[].name] | join(","))"' \
  | sort | uniq -c
echo <client> > /tmp/kbook/ch71/denied
echo <client> > /tmp/kbook/ch71/legacy
```

The Pod's name starts with the Deployment's name, and the answer is the
Deployment. All the clients with the label `role: client` *may* use
`legacy-access`; only the log says which one *does*.

## Task 3: No secrets in the flows

```bash
helm upgrade cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" \
  -n kube-system --reuse-values --set hubble.redact.enabled=true --set hubble.redact.http.urlQuery=true
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
flows --to-label app=api --protocol http --last 3
```

The setting is read when the agent starts, so the restart is needed. The
flows still have the path, without `?user=...&token=...`.

## Task 4: Access logs for failures

```bash
kubectl apply -f - <<'EOF'
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: access-logs
  namespace: ch71-shop
spec:
  accessLogging:
    - providers:
        - name: envoy
      filter:
        expression: "response.code >= 500"
EOF
kubectl -n ch71-shop logs deploy/loadgen -c istio-proxy --since=20s | grep '^{' \
  | jq -r '"\(.authority) \(.response_flags) \(.response_code_details)"' | sort -u
```

Without a `selector`, it applies to every sidecar in the namespace, so both
sides log. The three flags are:

- `UH`: no healthy upstream. The Service's selector matches no Pod.
- `NC`: cluster not found. The VirtualService names a subset that no DestinationRule defines.
- `FI`: fault injected. The VirtualService aborts every request with a 503.

Write each service with its flag:

```bash
cat > /tmp/kbook/ch71/flags <<'EOF'
pay <flag>
mail <flag>
search <flag>
EOF
```

## Task 5: Names that should not be asked for

Add a `log` block below `errors` in the Corefile:

```text
    log . {
        class denial error
    }
```

```bash
kubectl -n kube-system edit configmap coredns
kubectl -n kube-system rollout restart deployment coredns
kubectl -n kube-system rollout status deployment coredns
kubectl -n kube-system logs -l k8s-app=kube-dns --tail=50 | grep exfil
```

Long random names under `t.exfil.example`, all from one address. Find its
Pod:

```bash
kubectl -n ch71-bank get pods -o wide | grep <address>
echo <client> > /tmp/kbook/ch71/tunnel
```

`log` without a class would log every lookup, and the task asks for failures
only. Lines with `AAAA` and `NOERROR` count as failures too: the name exists,
but has no IPv6 address.
