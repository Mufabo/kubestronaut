# Chapter 59 lab: solutions

Try each task before reading its solution.

## Task 1: Peer with the router

```bash
kubectl apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumBGPClusterConfig
metadata:
  name: ch59
spec:
  bgpInstances:
    - name: ch59
      localASN: 65010
      peers:
        - name: router
          peerASN: 65000
          peerAddress: 172.18.59.254
          peerConfigRef:
            name: ch59
---
apiVersion: cilium.io/v2
kind: CiliumBGPPeerConfig
metadata:
  name: ch59
spec:
  families:
    - afi: ipv4
      safi: unicast
      advertisements:
        matchLabels:
          advertise: ch59
YAML
kubectl get ciliumbgpnodeconfigs -o jsonpath='{range .items[*]}{.metadata.name} {.status.bgpInstances[*].peers[*].peeringState}{"\n"}{end}'
docker exec ch59-router vtysh -c 'show bgp summary'
```

Without a `nodeSelector`, the config applies to every node.

## Tasks 2 and 3: Pod CIDRs and a LoadBalancer address over BGP

One advertisement covers both; then the pool and the Service:

```bash
kubectl apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumBGPAdvertisement
metadata:
  name: ch59
  labels:
    advertise: ch59
spec:
  advertisements:
    - advertisementType: PodCIDR
    - advertisementType: Service
      service:
        addresses: [LoadBalancerIP]
      selector:
        matchLabels:
          bgp: announce
---
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: ch59-bgp-pool
spec:
  blocks:
    - cidr: 10.59.0.0/24
  serviceSelector:
    matchLabels: {bgp: announce}
---
apiVersion: v1
kind: Service
metadata:
  name: web-bgp
  namespace: ch59-bgp
  labels: {bgp: announce}
spec:
  type: LoadBalancer
  selector: {app: web}
  ports:
    - port: 80
      targetPort: 8080
YAML
docker exec ch59-router vtysh -c 'show ip bgp'
pod=$(kubectl -n ch59-bgp get pods -l app=web -o jsonpath='{.items[0].status.podIP}')
docker exec ch59-client curl -s http://$pod:8080/hostname; echo
ip=$(kubectl -n ch59-bgp get service web-bgp -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
docker exec ch59-client curl -s http://$ip/hostname; echo
```

## Task 4: A LoadBalancer address with ARP

```bash
kubectl apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: ch59-l2-pool
spec:
  blocks:
    - cidr: 172.18.59.0/28
  serviceSelector:
    matchLabels: {l2: announce}
---
apiVersion: cilium.io/v2alpha1
kind: CiliumL2AnnouncementPolicy
metadata:
  name: ch59-l2
spec:
  serviceSelector:
    matchLabels: {l2: announce}
  interfaces: ["^eth0$"]
  loadBalancerIPs: true
---
apiVersion: v1
kind: Service
metadata:
  name: web-l2
  namespace: ch59-bgp
  labels: {l2: announce}
spec:
  type: LoadBalancer
  selector: {app: web}
  ports:
    - port: 80
      targetPort: 8080
YAML
ip=$(kubectl -n ch59-bgp get service web-l2 -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
docker exec ch59-client curl -s http://$ip/hostname; echo
```

`ch59-client` needs no route for it: the address is on its own network, so it
asks by ARP.

## Task 5: Who answers

```bash
kubectl -n kube-system get lease cilium-l2announce-ch59-bgp.web-l2 -o jsonpath='{.spec.holderIdentity}' > /tmp/kbook/ch59/l2-node
cat /tmp/kbook/ch59/l2-node
```

To confirm on the wire, compare `docker exec ch59-client arping -c 1 -I eth0 $ip`
with the nodes' MAC addresses (`docker inspect -f '{{.NetworkSettings.Networks.kind.MacAddress}}' <node>`).
