# Chapter 60 lab: solutions

Try each task before reading its solution.

## Task 1: The address today

```bash
kubectl -n ch60-egress get pods -o wide
kubectl -n ch60-egress exec <billing Pod on kbook-worker> -- curl -s http://172.18.60.100:8080/clientip; echo
```

The answer is `kbook-worker`'s own address, followed by a port: the node
masquerades its Pods' traffic. Write the address without the port:

```bash
kubectl get node kbook-worker -o jsonpath='{.status.addresses[0].address}' > /tmp/kbook/ch60/before
```

## Tasks 2 and 3: Billing through the gateway, except the monitor

```bash
kubectl label node kbook-worker2 egress-gateway=true
docker exec kbook-worker2 ip -br address show eth0       # 172.18.60.50 is there
kubectl apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumEgressGatewayPolicy
metadata:
  name: billing-egress
spec:
  selectors:
    - podSelector:
        matchLabels:
          app: billing
          io.kubernetes.pod.namespace: ch60-egress
  destinationCIDRs: ["172.18.60.0/24"]
  excludedCIDRs: ["172.18.60.101/32"]
  egressGateway:
    nodeSelector:
      matchLabels:
        egress-gateway: "true"
    egressIP: 172.18.60.50
YAML
for p in $(kubectl -n ch60-egress get pods -l app=billing -o name); do
  echo "$p partner: $(kubectl -n ch60-egress exec $p -- curl -s http://172.18.60.100:8080/clientip)  monitor: $(kubectl -n ch60-egress exec $p -- curl -s http://172.18.60.101:8080/clientip)"
done
```

Both Pods reach the partner as `172.18.60.50`, and the monitor still sees
their nodes. Without `io.kubernetes.pod.namespace`, the selector would match
Pods labelled `app=billing` in every namespace.

## Task 4: Reports, by interface

```bash
kubectl apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumEgressGatewayPolicy
metadata:
  name: reports-egress
spec:
  selectors:
    - podSelector:
        matchLabels:
          app: reports
          io.kubernetes.pod.namespace: ch60-egress
  destinationCIDRs: ["172.18.60.100/32"]
  egressGateway:
    nodeSelector:
      matchLabels:
        egress-gateway: "true"
    interface: eth0
YAML
kubectl -n ch60-egress exec deploy/reports -- curl -s http://172.18.60.100:8080/clientip; echo
```

The partner sees `kbook-worker2`'s node address: the first IPv4 address on
its `eth0`. The policy's map entries on any node show the gateway:

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf egress list
```
