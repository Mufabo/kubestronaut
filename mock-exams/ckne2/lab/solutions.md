# Solutions: CKNE simulator, set 2

Read these after scoring. `solve.sh` in this folder does the same for the
test loop. Addresses, Pod names, and the answers of Questions 1 and 15 to 17
change with every setup; the examples use one set.

```bash
ka() { kubectl --context ckne2-a "$@"; }    # kbook
kb() { kubectl --context ckne2-b "$@"; }    # kbook2
```

The exam's own commands are `kubectl config use-context ...`; the two
functions only keep the examples short, and they make it hard to type into
the wrong cluster.

## Question 1 | Whose address is it?

Read the address, then look for it in both clusters:

```bash
ka -n c2-core get configmap ticket -o jsonpath='{.data.address}{"\n"}'
```

```text
10.245.1.217
```

```bash
ka get pods -A -o wide | grep -w 10.245.1.217
kb get pods -A -o wide | grep -w 10.245.1.217
```

```text
c2-core              echo-9d64f9b66-tnr8s                           1/1     Running   0             23m   10.245.1.217   kbook2-worker          <none>           <none>
```

The first command prints nothing: the address is in `kbook2`. The two
clusters have different Pod CIDRs (`10.244.0.0/16` and `10.245.0.0/16`), so
the second octet already says which cluster to ask. The room for nodes follows from two numbers: the cluster CIDR, and the size of the
range each node gets from it.

```bash
docker exec kbook2-control-plane grep -E 'cluster-cidr|node-cidr-mask|allocate-node' /etc/kubernetes/manifests/kube-controller-manager.yaml
kb get nodes -o custom-columns=NAME:.metadata.name,PODCIDR:.spec.podCIDR
```

```text
    - --allocate-node-cidrs=true
    - --cluster-cidr=10.245.0.0/16
NAME                   PODCIDR
kbook2-control-plane   10.245.0.0/24
kbook2-worker          10.245.1.0/24
```

The controller manager hands every node a `/24` out of the `/16` (there is no
`--node-cidr-mask-size`, so the default of 24 applies), and Cilium runs in
`kubernetes` IPAM mode, so it uses those ranges. A `/16` holds 2^(24-16) = 256
ranges of size `/24`: the 257th node would get none.

```bash
echo kbook2-worker > /tmp/kbook/ckne2/1/node
echo c2-core/echo-9d64f9b66-tnr8s > /tmp/kbook/ckne2/1/pod
echo 256 > /tmp/kbook/ckne2/1/room
```

## Question 2 | Three meters, two addresses

```bash
ka -n c2-plant get pods -o wide
ka -n c2-plant describe pod meter-76c8b4bc58-q5mtb | grep -o 'failed to allocate[^"]*' | tail -n 1
```

```text
NAME                     READY   STATUS              RESTARTS   AGE   IP             NODE           NOMINATED NODE   READINESS GATES
meter-76c8b4bc58-6lx2j   1/1     Running             0          23m   10.244.1.80    kbook-worker   <none>           <none>
meter-76c8b4bc58-q5mtb   0/1     ContainerCreating   0          23m   <none>         kbook-worker   <none>           <none>
meter-76c8b4bc58-qxvtl   1/1     Running             0          23m   10.244.1.225   kbook-worker   <none>           <none>
failed to allocate for range 0: no IP addresses available in range set: 192.168.80.10-192.168.80.11
```

The Pod's `FailedCreatePodSandBox` event is some twenty lines of Multus's
request; the `grep` cuts out the reason at its end. `host-local` has no
address left. Its range is in the NetworkAttachmentDefinition's configuration:

```bash
ka -n c2-plant get net-attach-def meters -o jsonpath='{.spec.config}{"\n"}'
```

```text
{"cniVersion": "1.0.0", "name": "meters", "type": "macvlan", "master": "eth0", "mode": "bridge", "ipam": {"type": "host-local", "subnet": "192.168.80.0/24", "rangeStart": "192.168.80.10", "rangeEnd": "192.168.80.11"}}
```

Two addresses for three Pods. Change `rangeEnd` to `192.168.80.19` with
`kubectl -n c2-plant edit net-attach-def meters`, and nothing else. Multus
reads the object every time it sets up a Pod, and the kubelet keeps retrying
the waiting Pod, so it starts within half a minute without a restart:

```bash
ka -n c2-plant get pods
for p in $(ka -n c2-plant get pods -o name); do ka -n c2-plant exec "$p" -- ip -4 -brief addr show net1; done
```

```text
NAME                     READY   STATUS    RESTARTS   AGE
meter-76c8b4bc58-6lx2j   1/1     Running   0          23m
meter-76c8b4bc58-q5mtb   1/1     Running   0          23m
meter-76c8b4bc58-qxvtl   1/1     Running   0          23m
net1@if2         UP             192.168.80.11/24
net1@if2         UP             192.168.80.12/24
net1@if2         UP             192.168.80.10/24
```

All three Pods run on `kbook-worker` because `host-local` keeps its books in
a directory of each node: the same range on two nodes would hand out the same
addresses twice. Deleting the two running Pods is not needed and does not
help; scaling the Deployment down is not allowed.

## Question 3 | An upload that is refused

```bash
kb -n c2-store exec deploy/uploader -c shell -- curl -sS -m 3 http://store/hostname
kb -n c2-core exec deploy/probe -c shell -- curl -sS -m 3 http://store.c2-store/hostname
kb -n c2-store get networkpolicies,ciliumnetworkpolicies
```

```text
curl: (7) Failed to connect to store port 80 after 9 ms: Could not connect to server
command terminated with exit code 7
store-d7f464765-kxx8q
No resources found in c2-store namespace.
```

It fails after 9 ms: a policy would let the request run into its timeout, and
there is no policy. Something answers `uploader` with a reset, and
`probe` on the same network does not get it, so look at what is different in
`uploader` itself:

```bash
kb -n c2-store get deployment uploader -o jsonpath='{.spec.template.spec.initContainers[0].name}{"\n"}{.spec.template.spec.initContainers[0].command[2]}'
```

```text
harden
iptables -A OUTPUT -p tcp --dport 8080 -j REJECT --reject-with tcp-reset
iptables -A OUTPUT -p tcp --dport 9090 -j REJECT --reject-with tcp-reset
```

An init container with `NET_ADMIN` writes two rules into the Pod's own network
namespace, and they stay when it ends. (`iptables -S` in the container `shell`
fails with "Permission denied": it has no such capability. The Pod's
specification is the place to look.) The rule for 9090 is the one the team
wants. The rule for 8080 looks harmless, since the request goes to port 80 of
the Service, but in this cluster Cilium's socket hook has already replaced the
Service's address and port with a Pod's address and its port 8080 when the
packet reaches the `OUTPUT` chain. Question 4 shows that on the wire. Remove
that one rule and keep the init container:

```bash
kb -n c2-store patch deployment uploader --type json -p '[{"op": "replace", "path": "/spec/template/spec/initContainers/0/command",
  "value": ["sh", "-c", "iptables -A OUTPUT -p tcp --dport 9090 -j REJECT --reject-with tcp-reset"]}]'
kb -n c2-store rollout status deployment/uploader
kb -n c2-store exec deploy/uploader -c shell -- curl -sS -m 3 http://store/hostname
kb -n c2-store exec deploy/uploader -c shell -- curl -sS -m 3 http://store:9090/hostname
```

```text
deployment.apps/uploader patched
deployment "uploader" successfully rolled out
store-d7f464765-kxx8q
curl: (7) Failed to connect to store port 9090 after 3 ms: Could not connect to server
command terminated with exit code 7
```

Removing the whole init container would also make the first request work, and
open port 9090.

## Question 4 | One request, two different packets

Capture in `probe` while it asks, once in each cluster:

```bash
ka -n c2-core get service echo
ka -n c2-core get pods -l app=echo -o wide
ka -n c2-core exec deploy/probe -c shell -- sh -c \
  'tcpdump -ni eth0 -c 4 --immediate-mode "tcp and not port 53" 2>/dev/null & sleep 2; curl -s -o /dev/null -m 3 http://echo/hostname; wait'
```

```text
NAME   TYPE        CLUSTER-IP     EXTERNAL-IP   PORT(S)   AGE
echo   ClusterIP   10.96.197.57   <none>        80/TCP    23m
NAME                   READY   STATUS    RESTARTS   AGE   IP             NODE           NOMINATED NODE   READINESS GATES
echo-9d64f9b66-zsn6q   1/1     Running   0          23m   10.244.1.237   kbook-worker   <none>           <none>
17:45:50.539030 IP 10.244.1.201.42148 > 10.96.197.57.80: Flags [S], seq 3046635222, win 64860, options [mss 1410,sackOK,TS val 204745125 ecr 0,nop,wscale 10], length 0
17:45:50.539223 IP 10.96.197.57.80 > 10.244.1.201.42148: Flags [S.], seq 168890818, ack 3046635223, win 64308, options [mss 1410,sackOK,TS val 4019663291 ecr 204745125,nop,wscale 10], length 0
17:45:50.539240 IP 10.244.1.201.42148 > 10.96.197.57.80: Flags [.], ack 1, win 64, options [nop,nop,TS val 204745125 ecr 4019663291], length 0
17:45:50.540315 IP 10.244.1.201.42148 > 10.96.197.57.80: Flags [P.], seq 1:77, ack 1, win 64, options [nop,nop,TS val 204745126 ecr 4019663291], length 76: HTTP: GET /hostname HTTP/1.1
```

In `kbook` the packets leave the Pod addressed to the Service: the ClusterIP
and port 80. Cilium translates them later, where the Pod's veth pair enters
the node. The same three commands with `kb`:

```text
NAME   TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)   AGE
echo   ClusterIP   10.97.146.169   <none>        80/TCP    23m
NAME                   READY   STATUS    RESTARTS   AGE   IP             NODE            NOMINATED NODE   READINESS GATES
echo-9d64f9b66-tnr8s   1/1     Running   0          23m   10.245.1.217   kbook2-worker   <none>           <none>
17:45:54.953086 IP 10.245.1.207.48036 > 10.245.1.217.8080: Flags [S], seq 2981881842, win 64860, options [mss 1410,sackOK,TS val 461493777 ecr 0,nop,wscale 10], length 0
17:45:54.953437 IP 10.245.1.217.8080 > 10.245.1.207.48036: Flags [S.], seq 2805058293, ack 2981881843, win 64308, options [mss 1410,sackOK,TS val 1163224354 ecr 461493777,nop,wscale 10], length 0
17:45:54.953462 IP 10.245.1.207.48036 > 10.245.1.217.8080: Flags [.], ack 1, win 64, options [nop,nop,TS val 461493777 ecr 1163224354], length 0
17:45:54.953609 IP 10.245.1.207.48036 > 10.245.1.217.8080: Flags [P.], seq 1:77, ack 1, win 64, options [nop,nop,TS val 461493777 ecr 1163224354], length 76: HTTP: GET /hostname HTTP/1.1
```

In `kbook2` the packets are addressed to the `echo` Pod and its port 8080
from the first SYN on: the socket hook chose the backend when `curl` called
`connect()`, and no packet ever carried the ClusterIP. The setting behind the
difference:

```bash
ka -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --verbose | grep -A2 'Socket LB:'
kb -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --verbose | grep -A2 'Socket LB:'
```

```text
  Socket LB:            Enabled
  Socket LB Tracing:    Enabled
  Socket LB Coverage:   Hostns-only
  Socket LB:            Enabled
  Socket LB Tracing:    Enabled
  Socket LB Coverage:   Full
```

```bash
echo 10.96.197.57:80 > /tmp/kbook/ckne2/4/wire-a
echo 10.245.1.217:8080 > /tmp/kbook/ckne2/4/wire-b
echo Hostns-only > /tmp/kbook/ckne2/4/coverage-a
echo Full > /tmp/kbook/ckne2/4/coverage-b
```

`kbook` runs with the Helm value `socketLB.hostNamespaceOnly=true`: socket
load balancing only for programs in the nodes' own network namespace. A mesh
needs that. A sidecar picks its rules by the destination address of the
connection it intercepts; with the socket hook in the Pods, it would see a
Pod's address where the application asked for a Service, find no rule for it,
and pass the bytes through as plain text.

## Question 5 | Members that wait for each other

```bash
kb -n c2-quorum get pods
kb -n c2-quorum logs quorum-0 --tail=2
kb -n c2-quorum describe pod quorum-0 | tail -n 1
kb -n c2-quorum exec quorum-0 -- getent hosts quorum-1.quorum; echo "exit status $?"
```

```text
NAME       READY   STATUS    RESTARTS   AGE
quorum-0   0/1     Running   0          23m
quorum-1   0/1     Running   0          23m
quorum-2   0/1     Running   0          23m
waiting for quorum-0.quorum, quorum-1.quorum, and quorum-2.quorum
waiting for quorum-0.quorum, quorum-1.quorum, and quorum-2.quorum
  Warning  Unhealthy  3m14s (x249 over 23m)  kubelet            spec.containers{member}: Readiness probe failed: dial tcp 10.245.1.114:7000: connect: connection refused
command terminated with exit code 2
exit status 2
```

A circle: a member opens its port, and so becomes ready, when the names of
all three resolve, and the headless Service gives a Pod a name only when it is
ready. The EndpointSlice has the three addresses, marked not ready, and
CoreDNS leaves such addresses out. A Service can ask for them to be published
all the same:

```bash
kb -n c2-quorum patch service quorum -p '{"spec": {"publishNotReadyAddresses": true}}'
kb -n c2-quorum get pods
kb -n c2-quorum logs quorum-0 --tail=1
```

```text
service/quorum patched
NAME       READY   STATUS    RESTARTS   AGE
quorum-0   1/1     Running   0          23m
quorum-1   1/1     Running   0          23m
quorum-2   1/1     Running   0          23m
found all three members; serving on port 7000
```

The members are ready a few seconds later, when their next lookup succeeds.
This is what the field is for: peers that must find each other before they
can serve. Clients should not use such a Service to find ready members; give
them a second Service without the field.

## Question 6 | A shop behind the Gateway

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: shop
  namespace: c2-web
spec:
  parentRefs:
    - {name: front, namespace: c2-edge}
  hostnames: [shop.c2.test]
  rules:
    - matches:
        - path: {type: PathPrefix, value: /api}
      filters:
        - type: URLRewrite
          urlRewrite:
            path: {type: ReplacePrefixMatch, replacePrefixMatch: /}
      backendRefs:
        - {name: api, port: 80}
    - matches:
        - path: {type: Exact, value: /old}
      filters:
        - type: RequestRedirect
          requestRedirect:
            path: {type: ReplaceFullPath, replaceFullPath: /new}
            statusCode: 301
    - backendRefs:
        - {name: site, port: 80}
```

The `parentRefs` entry needs the Gateway's namespace, because the Route lives
in another one. The order of the rules does not matter: the most specific
match wins (an exact path before a prefix, a longer prefix before a shorter
one), and a rule without `matches` matches `/`. A rule with a redirect has no
`backendRefs`: the Gateway answers by itself. `statusCode` defaults to 302.

```bash
front() { ka -n c2-core exec deploy/probe -c shell -- curl -s -m 3 -H "Host: $1" "${@:3}" "http://front-istio.c2-edge$2"; echo; }
front shop.c2.test /hostname
front shop.c2.test /api/hostname
front shop.c2.test '/api/echo?msg=c2'
front shop.c2.test /old -o /dev/null -w '%{http_code} %header{location}'
front shop.c2.test /old/sale -o /dev/null -w '%{http_code}'
front other.c2.test /hostname -o /dev/null -w '%{http_code}'
```

```text
site-6754d66964-gvm9w
api-5fc64cc94c-k9wsc
c2
301 http://shop.c2.test/new
200
404
```

`api` has no handler for `/api/hostname`; that it answers with its name shows
the prefix is gone. `/old/sale` is not `/old`, so it goes to `site` (which
answers every path it does not know with a 200), and the Gateway has no Route
for another host name.

## Question 7 | Old names for new Services

The `rewrite` plugin changes the name of a question before the other plugins
see it. One line in the server block of `kbook2`'s Corefile
(`kb -n kube-system edit configmap coredns`):

```text
.:53 {
    rewrite name suffix .legacy.corp .c2-legacy.svc.cluster.local answer auto
    errors
    ...
```

`name suffix` replaces the end of the name, so the line covers every name
under `legacy.corp`, also Services that do not exist yet. `answer auto`
rewrites the answer back: the client asked for `db.legacy.corp` and gets a
record for `db.legacy.corp`. Without it the answer would name
`db.c2-legacy.svc.cluster.local`, and a resolver that compares the answer with
its question drops it. The `reload` plugin picks the change up by itself, but
not at once: the kubelet first has to bring the new ConfigMap into the Pods
(78 seconds until the first answer here, and the second replica later still);
`kb -n kube-system rollout restart deployment coredns` is faster.

```bash
kb -n c2-legacy get services
for ip in $(kb -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[*].status.podIP}'); do
  kb -n c2-core exec deploy/probe -c shell -- dig +noall +answer "@$ip" db.legacy.corp cache.legacy.corp
  kb -n c2-core exec deploy/probe -c shell -- dig "@$ip" nosuch.legacy.corp | grep -o 'status: [A-Z]*'
done
kb -n c2-core exec deploy/probe -c shell -- curl -s -m 3 http://db.legacy.corp/hostname
```

```text
NAME    TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)   AGE
cache   ClusterIP   10.97.212.190   <none>        80/TCP    38m
db      ClusterIP   10.97.18.142    <none>        80/TCP    38m
db.legacy.corp.     30  IN  A   10.97.18.142
cache.legacy.corp.  30  IN  A   10.97.212.190
status: NXDOMAIN
db.legacy.corp.     30  IN  A   10.97.18.142
cache.legacy.corp.  30  IN  A   10.97.212.190
status: NXDOMAIN
db-86c6748d4f-6krv4
```

Ask every replica by its address: the Service `kube-dns` picks one at random,
and one replica with the old configuration is enough to fail a request now and
then. A `hosts` block or a `template` per name would also answer, but each
needs a new line for every new Service.

## Question 8 | Half of the stock is missing

Both Services have the annotation, the clusters are connected, and the
namespace is global. What is left is the Services themselves:

```bash
ka -n c2-shop get service stock -o jsonpath='{.spec.ports}{"\n"}'
kb -n c2-shop get service stock -o jsonpath='{.spec.ports}{"\n"}'
```

```text
[{"name":"http","port":80,"protocol":"TCP","targetPort":8080}]
[{"name":"web","port":80,"protocol":"TCP","targetPort":8080}]
```

A global service joins the clusters' backends port by port, and it finds the
matching port by its name. `http` here and `web` there are two different
ports, each with the backends of one cluster only. Cilium's own table shows
it:

```bash
ka -n c2-shop get service stock -o jsonpath='{.spec.clusterIP}{"\n"}'
ka -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list | grep -A1 10.96.238.144:80
```

```text
10.96.238.144
50   10.96.238.144:80/TCP      ClusterIP      1 => 10.244.1.167:8080/TCP (active)
51   10.96.130.48:9002/TCP     ClusterIP      1 => 10.244.1.226:9002/TCP (active)
```

One backend, `kbook`'s own Pod; the next line is already another Service.
Give `kbook2`'s port the same name, and let `kbook2` prefer its own Pods:

```bash
kb -n c2-shop patch service stock --type json -p '[{"op": "replace", "path": "/spec/ports/0/name", "value": "http"}]'
kb -n c2-shop annotate service stock service.cilium.io/affinity=local
```

```bash
ka -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list | grep -A1 10.96.238.144:80
for c in a b; do
  kubectl --context ckne2-$c -n c2-core exec deploy/probe -c shell -- \
    sh -c 'for i in $(seq 20); do curl -s -m 3 http://stock.c2-shop/hostname; echo; done' | sed 's/-[a-z0-9]*-[a-z0-9]*$//' | sort | uniq -c
done
```

```text
50   10.96.238.144:80/TCP      ClusterIP      1 => 10.244.1.167:8080/TCP (active)
                                              2 => 10.245.1.163:8080/TCP (active)
     10 stock-kbook
     10 stock-kbook2
     20 stock-kbook2
```

The affinity is set on the Service of the cluster that should prefer its own
backends. `service.cilium.io/shared: "false"` on `kbook`'s Service would also
keep `kbook2`'s clients at home, but for good: with no `stock` Pod ready in
`kbook2`, nobody would answer.

## Question 9 | Reports for the other cluster

```bash
kb -n c2-data apply -f - <<'EOF'
apiVersion: multicluster.x-k8s.io/v1alpha1
kind: ServiceExport
metadata:
  name: reports
EOF
ka get serviceimports -A
```

```text
serviceexport.multicluster.x-k8s.io/reports created
No resources found
```

Exported, but `kbook` imports nothing: a ServiceImport is created only in
clusters that have the Service's namespace, and `kbook` has no `c2-data`. The
namespace is all it needs, no Service and no Pod:

```bash
ka create namespace c2-data
ka get serviceimports -A
ka -n c2-core exec deploy/probe -c shell -- dig +noall +answer reports.c2-data.svc.clusterset.local
ka -n c2-core exec deploy/probe -c shell -- curl -s -m 3 http://reports.c2-data.svc.clusterset.local/hostname
```

```text
namespace/c2-data created
NAMESPACE   NAME      TYPE           IP               AGE
c2-data     reports   ClusterSetIP   ["10.96.57.0"]   3s
reports.c2-data.svc.clusterset.local. 30 IN A 10.96.57.0
reports-kbook2-8558497f6d-t8mt6
```

CoreDNS's `multicluster` plugin answers the `clusterset.local` name with the
ServiceImport's address, and Cilium balances that address over the Pods in
`kbook2`. The quick way, `service.cilium.io/global: "true"` and a Service
`reports` in both clusters, is what the question rules out.

## Question 10 | Two pools of model servers

```bash
ka -n c2-llm get pods -L app
ka -n c2-llm get inferencepool chat -o jsonpath='{.spec}{"\n"}'
ka -n c2-llm get pods -l app=chat -o jsonpath='{.items[0].spec.containers[0].ports}{"\n"}'
```

```text
NAME                            READY   STATUS    RESTARTS   AGE   APP
chat-7dfc466f4f-zcxm9           1/1     Running   0          24m   chat
chat-epp-6bd9954df7-8xzk8       1/1     Running   0          24m   chat-epp
chat-v2-5967d6cfd4-slhlh        1/1     Running   0          24m   chat-v2
chat-v2-epp-65478c6f96-24phv    1/1     Running   0          24m   chat-v2-epp
llm-gw-istio-765c447d7d-jj7jc   1/1     Running   0          26m
{"appProtocol":"http","endpointPickerRef":{"failureMode":"FailClose","group":"","kind":"Service","name":"chat-epp","port":{"number":9002}},"selector":{"matchLabels":{"app":"chat-server"}},"targetPorts":[{"number":8080}]}
[{"containerPort":8000,"name":"http","protocol":"TCP"}]
```

The pool selects `app: chat-server` on port 8080; the Pods are labelled
`app: chat` and listen on 8000. With no endpoint in the pool, the endpoint
picker has nothing to choose from, and because the pool fails closed, the
Gateway answers with a 503 instead of guessing. Both fields can be changed
in place:

```bash
ka -n c2-llm patch inferencepool chat --type merge \
  -p '{"spec": {"selector": {"matchLabels": {"app": "chat"}}, "targetPorts": [{"number": 8000}]}}'
```

Then the split, with `weight` on the Route's two backends:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: chat
  namespace: c2-llm
spec:
  parentRefs:
    - {name: llm-gw}
  rules:
    - matches:
        - path: {type: PathPrefix, value: /v1}
      backendRefs:
        - {group: inference.networking.k8s.io, kind: InferencePool, name: chat, weight: 4}
        - {group: inference.networking.k8s.io, kind: InferencePool, name: chat-v2, weight: 1}
```

A backend that is an InferencePool needs `group` and `kind`; without them the
Route looks for a Service named `chat`. The weights choose the pool, and then
that pool's endpoint picker chooses the model server:

```bash
ka -n c2-core exec deploy/probe -c shell -- sh -c 'for i in $(seq 200); do
  curl -s -m 10 -o /dev/null -D - http://llm-gw-istio.c2-llm/v1/completions -H "Content-Type: application/json" \
    -d "{\"model\": \"kbook/chat-8b\", \"prompt\": \"Hello\", \"max_tokens\": 2}" | grep -i "^x-inference-pod"
done' | sed 's/-[a-z0-9]*-[a-z0-9]*.$//' | sort | uniq -c
```

```text
    164 x-inference-pod: chat
     36 x-inference-pod: chat-v2
```

## Question 11 | Who may read the records?

An `ALLOW` policy lists what is permitted, and its mere existence refuses
everything else for the workload it selects. A `DENY` policy is checked first,
so it can take something out of what the `ALLOW` policy grants:

```yaml
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: records
  namespace: c2-clinic
spec:
  selector:
    matchLabels: {app: records}
  action: ALLOW
  rules:
    - from:
        - source: {principals: ["cluster.local/ns/c2-clinic/sa/doctor"]}
      to:
        - operation: {methods: ["GET", "POST"], paths: ["/patients/*"]}
    - from:
        - source: {principals: ["cluster.local/ns/c2-clinic/sa/nurse"]}
      to:
        - operation: {methods: ["GET"], paths: ["/patients/*"]}
    - from:
        - source: {namespaces: ["c2-audit"]}
      to:
        - operation: {methods: ["GET"], paths: ["/audit"]}
---
apiVersion: security.istio.io/v1
kind: AuthorizationPolicy
metadata:
  name: records-sealed
  namespace: c2-clinic
spec:
  selector:
    matchLabels: {app: records}
  action: DENY
  rules:
    - to:
        - operation: {paths: ["/patients/sealed/*"]}
```

Three things to get right. A principal is the SPIFFE identity without its
scheme: trust domain, namespace, ServiceAccount. `from` and `to` inside one
rule are joined with "and", and the rules with "or": one rule with both
principals and both methods would let `nurse` write. And a path ends in `*`
only as a prefix or suffix match: `/audit` is exactly that path.

```bash
ask() { ka -n "$1" exec "deploy/$2" -c shell -- curl -s -o /dev/null -m 3 -X "$3" -w "$2 $3 $4: %{http_code}\n" "http://records.c2-clinic$4"; }
ask c2-clinic doctor POST /patients/7
ask c2-clinic doctor GET /patients/sealed/1
ask c2-clinic doctor GET /audit
ask c2-clinic nurse GET /patients/7
ask c2-clinic nurse POST /patients/7
ask c2-audit auditor GET /audit
ask c2-audit auditor GET /patients/7
ask c2-core probe GET /patients/7
```

```text
doctor POST /patients/7: 200
doctor GET /patients/sealed/1: 403
doctor GET /audit: 403
nurse GET /patients/7: 200
nurse POST /patients/7: 403
auditor GET /audit: 200
auditor GET /patients/7: 403
probe GET /patients/7: 403
```

Give the sidecar ten seconds or so to get the new policies before you test.
`probe` has no sidecar, so it has no identity: no `from` with principals or
namespaces matches it, and `records`' sidecar answers its plain-text request
with `RBAC: access denied`. (The namespace still accepts plain text; that is
Question 13's subject, in another namespace.)

## Question 12 | The reporter of the other cluster

```bash
for c in a b; do for who in reporter stranger; do
  echo "ckne2-$c $who: $(kubectl --context ckne2-$c -n c2-vault exec deploy/$who -c shell -- curl -s -m 3 -o /dev/null -w '%{http_code}' http://vault/hostname)"
done; done
```

```text
ckne2-a reporter: 200
ckne2-a stranger: 000
ckne2-b reporter: 000
ckne2-b stranger: 000
```

The global Service works: `kbook2`'s request arrives at `vault` and is dropped
there. Hubble, on the node of the `vault` Pod, shows why the policy does not
see a reporter:

```bash
ka -n c2-vault get pods -l app=vault -o wide
ka -n kube-system get pods -l k8s-app=cilium -o wide
ka -n kube-system exec cilium-tczdl -c cilium-agent -- hubble observe --to-pod c2-vault/vault-fcf8c5c4c-zspph --verdict DROPPED --from-label app=reporter --last 1 -o json | jq '.flow.source'
```

```text
NAME                    READY   STATUS    RESTARTS   AGE   IP             NODE           NOMINATED NODE   READINESS GATES
vault-fcf8c5c4c-zspph   1/1     Running   0          37m   10.244.1.191   kbook-worker   <none>           <none>
NAME           READY   STATUS    RESTARTS   AGE   IP           NODE                  NOMINATED NODE   READINESS GATES
cilium-hfjcd   1/1     Running   0          83m   172.18.0.3   kbook-control-plane   <none>           <none>
cilium-tczdl   1/1     Running   0          84m   172.18.0.2   kbook-worker          <none>           <none>
{
  "identity": 172512,
  "cluster_name": "kbook2",
  "namespace": "c2-vault",
  "labels": [
    "k8s:app=reporter",
    "k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name=c2-vault",
    "k8s:io.cilium.k8s.policy.cluster=kbook2",
    "k8s:io.cilium.k8s.policy.serviceaccount=default",
    "k8s:io.kubernetes.pod.namespace=c2-vault"
  ],
  "pod_name": "reporter-84d585b477-pf94h"
}
```

The Pod has the label `app=reporter`, and the label
`io.cilium.k8s.policy.cluster=kbook2`. In connected clusters, a selector that
names no cluster means the policy's own cluster
(`policy-default-local-cluster: "true"` in `cilium-config`), so the
NetworkPolicy admits `kbook`'s reporters only. A NetworkPolicy cannot name a
cluster; a CiliumNetworkPolicy can, and the allows of both add up:

```yaml
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: vault-kbook2
  namespace: c2-vault
spec:
  endpointSelector:
    matchLabels: {app: vault}
  ingress:
    - fromEndpoints:
        - matchLabels:
            app: reporter
            io.cilium.k8s.policy.cluster: kbook2
      toPorts:
        - ports:
            - {port: "8080", protocol: TCP}
```

Apply it in `kbook`, where `vault` runs: ingress is enforced at the
destination. The loop from the start of this answer again:

```text
ckne2-a reporter: 200
ckne2-a stranger: 000
ckne2-b reporter: 200
ckne2-b stranger: 000
```

The selector still means the namespace `c2-vault`, as every `fromEndpoints`
without a namespace label does, so `stranger` and the Pods of `c2-ops` stay
out. An `ipBlock` with `kbook2`'s Pod CIDR would let all of them in.

## Question 13 | Only mutual TLS, with one exception

```yaml
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
  namespace: c2-pay
spec:
  mtls: {mode: STRICT}
---
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: ledger
  namespace: c2-pay
spec:
  selector:
    matchLabels: {app: ledger}
  mtls: {mode: STRICT}
  portLevelMtls:
    9090: {mode: PERMISSIVE}
```

`portLevelMtls` exists only in a policy with a selector, and its key is the
port of the container, not of the Service. The workload policy replaces the
namespace's for `ledger`, so it has to repeat `STRICT` for the other ports.
`probe` now behaves as asked, but `teller` has lost port 80:

```bash
ka -n c2-core exec deploy/probe -c shell -- curl -sS -m 3 http://ledger.c2-pay/hostname
ka -n c2-core exec deploy/probe -c shell -- curl -sS -m 3 http://ledger.c2-pay:9090/hostname
ka -n c2-pay exec deploy/teller -c shell -- curl -sS -m 3 http://ledger/hostname
ka -n c2-pay exec deploy/teller -c shell -- curl -sS -m 3 http://ledger:9090/hostname
```

```text
curl: (56) Recv failure: Connection reset by peer
command terminated with exit code 56
ledger-6f645c9677-cs7dk
upstream connect error or disconnect/reset before headers. reset reason: connection termination
ledger-6f645c9677-cs7dk
```

The third answer is a 503 from `teller`'s own sidecar.

`teller` has a sidecar, and a sidecar uses mutual TLS by itself, unless
something tells it otherwise:

```bash
ka -n c2-pay get destinationrules
ka -n c2-pay get destinationrule ledger -o jsonpath='{.spec}{"\n"}'
```

```text
NAME     HOST                              AGE
ledger   ledger.c2-pay.svc.cluster.local   24m
{"host":"ledger.c2-pay.svc.cluster.local","trafficPolicy":{"tls":{"mode":"DISABLE"}}}
```

A DestinationRule is the client's side: `tls.mode: DISABLE` makes every
sidecar send plain text to `ledger`. That worked while the namespace accepted
plain text, and it still works for port 9090. Delete it (or set the mode to
`ISTIO_MUTUAL`):

```bash
ka -n c2-pay delete destinationrule ledger
```

The same four requests, a few seconds later:

```text
curl: (56) Recv failure: Connection reset by peer
command terminated with exit code 56
ledger-6f645c9677-cs7dk
ledger-6f645c9677-cs7dk
ledger-6f645c9677-cs7dk
```

`istioctl x describe pod` on the `ledger` Pod shows all of it in one place:
the two PeerAuthentications, the mode of each port, and the DestinationRule.

## Question 14 | A backend that speaks only TLS

```bash
ka -n c2-core exec deploy/probe -c shell -- curl -s -m 3 -H 'Host: archive.c2.test' http://front-istio.c2-edge/hostname
```

```text
Client sent an HTTP request to an HTTPS server.
```

The Route is right. How a Gateway talks to a backend is not the Route's
business: a BackendTLSPolicy says it, for a Service.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata:
  name: archive
  namespace: c2-archive
spec:
  targetRefs:
    - {group: "", kind: Service, name: archive}
  validation:
    hostname: archive.c2.internal
    caCertificateRefs:
      - {group: "", kind: ConfigMap, name: archive-ca}
```

`hostname` is the name the Gateway sends as SNI and expects in the
certificate; `archive`'s certificate is not made out to
`archive.c2-archive.svc`. The CA must be a ConfigMap with the key `ca.crt`,
in the policy's namespace.

```bash
ka -n c2-core exec deploy/probe -c shell -- curl -s -m 3 -H 'Host: archive.c2.test' http://front-istio.c2-edge/hostname
ka -n c2-archive get backendtlspolicy archive -o jsonpath='{range .status.ancestors[0].conditions[*]}{.type}={.status} {end}{"\n"}'
```

```text
archive-75dffcd4c9-xmr27
Accepted=True ResolvedRefs=True
```

An Istio DestinationRule with `tls.mode: SIMPLE` would do the same for this
Gateway only; the question asks for the portable resource.

## Question 15 | Who calls rates so often?

```yaml
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: tracing
  namespace: c2-quotes
spec:
  tracing:
    - providers:
        - name: c2-jaeger
      randomSamplingPercentage: 100
```

Without a selector it applies to the whole namespace. The sidecars pick it up
without a restart, and within a minute Jaeger knows the services. Its API
(or its UI, with `kubectl -n c2-obs port-forward svc/jaeger 16686`) shows one
trace, here as one line per service and span name:

```bash
ka -n c2-core exec deploy/probe -c shell -- sh -c 'curl -s -G http://jaeger.c2-obs:16686/api/v3/traces \
  --data-urlencode "query.service_name=web.c2-quotes" --data-urlencode "query.num_traces=1" \
  --data-urlencode "query.start_time_min=$(date -u -d @$(($(date +%s) - 60)) +%Y-%m-%dT%H:%M:%SZ)" \
  --data-urlencode "query.start_time_max=$(date -u +%Y-%m-%dT%H:%M:%SZ)"' |
  jq -r '.result.resourceSpans[] | (.resource.attributes[] | select(.key == "service.name") | .value.stringValue) as $s
         | .scopeSpans[].spans[] | "\($s) \(.name)"' | sort | uniq -c
```

```text
      1 loadgen.c2-quotes web.c2-quotes.svc.cluster.local:80/*
      1 news.c2-quotes news.c2-quotes.svc.cluster.local:80/*
      4 news.c2-quotes rates.c2-quotes.svc.cluster.local:80/*
      1 quotes.c2-quotes quotes.c2-quotes.svc.cluster.local:80/*
      1 quotes.c2-quotes rates.c2-quotes.svc.cluster.local:80/*
      5 rates.c2-quotes rates.c2-quotes.svc.cluster.local:80/*
      1 web.c2-quotes news.c2-quotes.svc.cluster.local:80/*
      1 web.c2-quotes quotes.c2-quotes.svc.cluster.local:80/*
      1 web.c2-quotes web.c2-quotes.svc.cluster.local:80/*
```

Every sidecar reports a span when a request arrives and one when its
application calls out. `rates` saw five requests arrive in this one trace.
The callers' own spans say whose they were: `news` called `rates` four times,
`quotes` once.

```bash
echo news > /tmp/kbook/ckne2/15/caller
echo 4 > /tmp/kbook/ckne2/15/calls
```

A metric could say that `rates` gets several requests per page; only the trace
says they belong to one request of one caller.

## Question 16 | Three desks at the counter

The sidecar of `fx` counts every request it receives in
`istio_requests_total`, with the caller's workload and the response code as
labels. It serves its metrics on port 15020 of the Pod:

```bash
ka -n c2-fx get pods -l app=fx -o wide
ka -n c2-core exec deploy/probe -c shell -- curl -s http://10.244.1.76:15020/stats/prometheus | grep '^istio_requests_total' |
  sed -E 's/.*source_workload="([^"]*)".*response_code="([^"]*)".* ([0-9.]+)$/\1 \2 \3/'
```

```text
NAME                 READY   STATUS    RESTARTS   AGE   IP            NODE           NOMINATED NODE   READINESS GATES
fx-78959db4f-wpcj2   2/2     Running   0          35m   10.244.1.76   kbook-worker   <none>           <none>
desk-a 502 274
desk-a 503 1
desk-b 200 611
desk-b 503 1
desk-c 200 179
```

```bash
echo desk-b > /tmp/kbook/ckne2/16/busiest
echo desk-a > /tmp/kbook/ckne2/16/failing
echo 502 > /tmp/kbook/ckne2/16/status
```

The two single 503s are from the first seconds, when the sidecar was up
before `fx` itself; every other request of `desk-a` got a 502. A counter says
how many since the sidecar started, not how fast: here all
four Pods started together, so the largest number is also the busiest desk.
With Pods of different ages, read the counter twice and compare the
differences, as Prometheus's `rate()` does.

## Question 17 | A knock at the wrong door

The flows are dropped where the policy is enforced: at `vault`, in `kbook`.
Without Hubble Relay, only the agent on `vault`'s node has them:

```bash
ka -n c2-vault get pods -l app=vault -o wide
ka -n kube-system get pods -l k8s-app=cilium -o wide
ka -n kube-system exec cilium-tczdl -c cilium-agent -- \
  hubble observe --to-pod c2-vault/vault-fcf8c5c4c-zspph --verdict DROPPED --last 200 -o json |
  jq -r '.flow | select(.source.namespace == "c2-ops") | "\(.source.cluster_name) \(.source.namespace)/\(.source.pod_name) -> \(.l4.TCP.destination_port)"' | sort | uniq -c
```

```text
NAME                    READY   STATUS    RESTARTS   AGE   IP             NODE           NOMINATED NODE   READINESS GATES
vault-fcf8c5c4c-zspph   1/1     Running   0          37m   10.244.1.191   kbook-worker   <none>           <none>
NAME           READY   STATUS    RESTARTS   AGE   IP           NODE                  NOMINATED NODE   READINESS GATES
cilium-hfjcd   1/1     Running   0          83m   172.18.0.3   kbook-control-plane   <none>           <none>
cilium-tczdl   1/1     Running   0          84m   172.18.0.2   kbook-worker          <none>           <none>
     28 kbook2 c2-ops/backup-67f8dc79ff-gdgd4 -> 8080
     32 kbook2 c2-ops/cron-75f99754c8-f7bmg -> 6379
     28 kbook2 c2-ops/sync-65d96945fd-dktws -> 8080
```

Two of the three go to port 8080: the Service's port 80 is already the
container's port when the packet arrives. The third is the answer:

```bash
echo c2-ops/cron > /tmp/kbook/ckne2/17/visitor
echo 6379 > /tmp/kbook/ckne2/17/port
```

Hubble knows the cluster, the namespace, and the Pod of a sender in another
cluster, because the agents exchange identities through ClusterMesh. The
agent on the other node of `kbook` shows nothing for this filter, and
`kbook2`'s agents show the same packets as forwarded: nothing stops them on
their way out.
