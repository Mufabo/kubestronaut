# Profile `multi`

Two kind clusters for Chapter 62 and the `ckne2` mock, each with one control
plane node and one worker, and Cilium (`CILIUM_VERSION`) with kube-proxy replacement and the
ClusterMesh API server. They are built ready to connect, but are **not**
connected: connecting them is the first task of Chapter 62's lab.

| | `kbook` (`CLUSTER_NAME`) | `kbook2` (`CLUSTER2_NAME`) |
| --- | --- | --- |
| kubectl context | `kind-kbook` | `kind-kbook2` |
| kind config | `cluster.yaml` | `cluster2.yaml` |
| Cilium cluster name and ID | `kbook`, 1 | `kbook2`, 2 |
| Pod CIDR | 10.244.0.0/16 | 10.245.0.0/16 |
| Service CIDR | 10.96.0.0/16 | 10.97.0.0/16 |

What `install.sh` sets in both:

| Feature | Setting |
| --- | --- |
| kube-proxy replacement | `kubeProxyReplacement=true`, VXLAN tunnel, Kubernetes host-scope IPAM |
| Shared trust | one CA, made by `install.sh` with `openssl`, given to both as `tls.ca.cert`/`tls.ca.key` |
| ClusterMesh API server | `clustermesh.useAPIServer=true`, a NodePort Service (32379), KVStoreMesh on; `clustermesh.config.enabled=true` so the chart renders the configuration the API server mounts |
| Multi-Cluster Services API | `clustermesh.mcsapi.enabled=true` (the ServiceExport and ServiceImport CRDs), and CoreDNS configured for `clusterset.local` by the chart's hook Job, which `install.sh` then switches off (`clustermesh.mcsapi.corednsAutoConfigure.enabled=false`): it would run again with every Helm upgrade, and `cilium clustermesh connect` is one and does not wait long enough for it on a busy machine |
| Hubble | on, without Hubble Relay |
| Memory savers | no Envoy (`l7Proxy=false`), one operator replica |

`make cluster PROFILE=multi` builds both; `cluster-status`, `cluster-delete`,
`cluster-pause`, and `cluster-resume` act on both. Both clusters' marker
ConfigMaps record the profile, and the second one also its own name
(`cluster=kbook2`), which `require_cluster2` checks.

About 5 GB of RAM for the four nodes (measured: 0.8 to 1.5 GB each).

Both kind configurations set containerd's `stats_collect_period` to 30
seconds. With the default, containerd reads every container's cgroup
statistics about once a second, and on a machine with two CPUs that alone
kept four nodes with 75 Pods busy all the time (measured: 4,700 read calls a
second by the shims, 600 with the setting). The kubelet takes its numbers
from cAdvisor, so nothing in the labs reads the slower ones.
