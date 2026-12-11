# Chapter 66 lab: solutions

The lab runs on the `cilium-kpr` profile. Cilium's settings are Helm values;
every command below keeps the rest of the installation with `--reuse-values`.

## Task 1: Encrypt Pod traffic between the nodes

```bash
helm upgrade cilium cilium --repo https://helm.cilium.io --version 1.20.5 --namespace kube-system \
  --reuse-values --set encryption.enabled=true --set encryption.type=wireguard
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg encrypt status
```

The Helm upgrade writes `enable-wireguard: "true"` into `cilium-config`; the
agents only read it when they start, hence the restart. Then look at the
wire while a request runs (two terminals, or the capture in the background):

```bash
SERVER=$(kubectl -n ch66-enc get pod server -o jsonpath='{.status.podIP}')
kubectl -n ch66-enc exec sniffer -- timeout 10 tcpdump -nn -A -i eth0 'udp port 8472 or udp port 51871' &
kubectl -n ch66-enc exec client -- curl -s "http://${SERVER}:8080/echo?msg=hello"
wait
```

Right after the restart the request can still cross as VXLAN (UDP 8472),
with `hello` readable. A minute or two later it crosses as UDP 51871 between
the two nodes, and nothing in it can be read: that is what the check looks
for.

## Task 2: Encrypt the nodes' own traffic

```bash
helm upgrade cilium cilium --repo https://helm.cilium.io --version 1.20.5 --namespace kube-system \
  --reuse-values --set encryption.nodeEncryption=true
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep Encryption
```

The status now says `NodeEncryption: Enabled`. Without it, a request from
`sniffer` to `node-server` (both on the nodes' own networks) crosses as plain
TCP to port 9066; with it, and after a minute or two, as UDP 51871:

```bash
W2=$(kubectl get node kbook-worker2 -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
kubectl -n ch66-enc exec sniffer -- curl -s "http://${W2}:9066/echo?msg=hello"
```

## Task 3: Keep the evidence

Capture packet lines only (no `-A`) while a request runs, and save them:

```bash
mkdir -p /tmp/kbook/ch66
kubectl -n ch66-enc exec sniffer -- timeout 10 tcpdump -nn -i eth0 'udp port 51871' > /tmp/kbook/ch66/wire.txt &
kubectl -n ch66-enc exec client -- curl -s "http://${SERVER}:8080/echo?msg=hello"
wait
cat /tmp/kbook/ch66/wire.txt
```

```text
14:03:54.768449 IP 172.18.0.3.51871 > 172.18.0.4.51871: UDP, length 148
...
```

Each agent publishes its public key on its CiliumNode:

```bash
kubectl get ciliumnode kbook-worker2 -o jsonpath='{.metadata.annotations.network\.cilium\.io/wg-pub-key}' > /tmp/kbook/ch66/peer-key
```

`cilium-dbg encrypt status` in kbook-worker2's agent shows the same key.

## Task 4: Mutual TLS for accounts

Sidecars come with a namespace label and new Pods:

```bash
kubectl label namespace ch66-bank istio-injection=enabled
kubectl -n ch66-bank rollout restart deployment
kubectl -n ch66-bank rollout status deployment
```

Now client's requests already use mutual TLS (auto mTLS), but in the default
PERMISSIVE mode outsider still gets answers in plain text. Make the whole
namespace strict:

```bash
kubectl -n ch66-bank apply -f - <<'EOF'
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: default
spec:
  mtls:
    mode: STRICT
EOF
kubectl -n ch66-bank exec deploy/client -c client -- curl -s "http://accounts.ch66-bank/header?key=X-Forwarded-Client-Cert"
kubectl -n ch66-dev exec deploy/outsider -- curl -s http://accounts.ch66-bank/hostname; echo "exit $?"
```

The first request shows `By=spiffe://cluster.local/ns/ch66-bank/sa/default;...;URI=spiffe://cluster.local/ns/ch66-bank/sa/default`
(both run as the `default` ServiceAccount); the second ends with exit 56,
connection reset.

## Task 5: Mutual TLS for ledger

```bash
istioctl x describe pod -n ch66-bank $(kubectl -n ch66-bank get pod -l app=ledger -o name | cut -d/ -f2)
```

```text
Effective PeerAuthentication:
   Workload mTLS mode: STRICT
   Port Level mTLS mode:
      8080: DISABLE
Applied PeerAuthentication:
   default.ch66-bank, ledger.ch66-bank
```

The PeerAuthentication `ledger` says STRICT, but switches mutual TLS off for
port 8080, the only port ledger has, and a port-level setting beats
everything else. Delete it (or remove its `portLevelMtls`):

```bash
kubectl -n ch66-bank delete peerauthentication ledger
kubectl -n ch66-bank exec deploy/client -c client -- curl -s "http://ledger.ch66-bank/header?key=X-Forwarded-Client-Cert"
kubectl -n ch66-dev exec deploy/outsider -- curl -s http://ledger.ch66-bank/hostname; echo "exit $?"
```
