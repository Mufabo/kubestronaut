#!/usr/bin/env bash
# Chapter 56 lab: the cluster's CoreDNS with its original Corefile, and in
# ch56-dns:
#   client     a netshoot Pod to test from
#   cart, pay  two Services (no Pods needed: DNS answers with their ClusterIPs)
#   corp-dns   a second CoreDNS, the company's DNS server for corp.example
#              (api.corp.example 192.0.2.10, www.corp.example 192.0.2.11)
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

cluster_require "$LAB_PROFILE"
save_corefile
restore_corefile
lab_teardown_ns "$LAB_NS"
lab_create_ns "$LAB_NS"

# The same image as the cluster's CoreDNS, already on every node.
img="$(kubectl -n kube-system get deployment coredns -o jsonpath='{.spec.template.spec.containers[0].image}')"
kubectl -n "$LAB_NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: client
  labels: {app: client}
spec:
  terminationGracePeriodSeconds: 0
  containers:
    - name: client
      image: ${NETSHOOT_IMAGE}
      command: ["sleep", "infinity"]
---
apiVersion: v1
kind: Service
metadata:
  name: cart
spec:
  ports: [{port: 80}]
---
apiVersion: v1
kind: Service
metadata:
  name: pay
spec:
  ports: [{port: 80}]
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: corp-dns
data:
  Corefile: |
    corp.example:53 {
        hosts {
            192.0.2.10 api.corp.example
            192.0.2.11 www.corp.example
        }
        errors
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: corp-dns
spec:
  replicas: 1
  selector:
    matchLabels: {app: corp-dns}
  template:
    metadata:
      labels: {app: corp-dns}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: coredns
          image: ${img}
          args: ["-conf", "/etc/coredns/Corefile"]
          volumeMounts: [{name: conf, mountPath: /etc/coredns}]
      volumes:
        - name: conf
          configMap: {name: corp-dns}
---
apiVersion: v1
kind: Service
metadata:
  name: corp-dns
spec:
  selector: {app: corp-dns}
  ports:
    - {name: dns, port: 53, protocol: UDP}
    - {name: dns-tcp, port: 53, protocol: TCP}
YAML
kubectl -n "$LAB_NS" rollout status deployment/corp-dns --timeout=180s >/dev/null
kubectl -n "$LAB_NS" wait --for=condition=Ready pod/client --timeout=180s >/dev/null
info "Lab ready. Test with: kubectl -n ${LAB_NS} exec client -- dig <name>"
info "The cluster's Corefile: kubectl -n kube-system get configmap coredns -o yaml"
