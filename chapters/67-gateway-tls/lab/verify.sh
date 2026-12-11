#!/usr/bin/env bash
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"
require_lab_cluster

check 1 "shop.example.test answers through Gateway shop with a certificate from ClusterIssuer ch67-ca, kept by a Certificate (Secret shop-tls) that is valid for 720h and renewed 240h before it expires" \
  "Annotate the Gateway (cert-manager.io/cluster-issuer, cert-manager.io/duration, cert-manager.io/renew-before), or write the Certificate; a duration added after the first certificate only applies to the next one" t1
check 2 "admin.example.test answers through Gateway shop with the Secret admin-tls from ch67-certs, which grants Gateways from ch67-shop that one Secret only" \
  "A ReferenceGrant in ch67-certs: from Gateways in ch67-shop, to the Secret admin-tls by name; the listener's ResolvedRefs condition says when it works" t2
check 3 "vault.example.test answers through Gateway shop, and the certificate the visitor gets is vault's own (Secret vault-tls)" \
  "A listener with protocol TLS and tls.mode Passthrough for vault.example.test, and a TLSRoute to the Service vault on port 443" t3
check 4 "api.example.test answers through Gateway api with a response from ledger, which speaks only HTTPS" \
  "A BackendTLSPolicy for the Service ledger (port https), with the lab CA in a ConfigMap (key ca.crt) and the name ledger.ch67-api.svc.cluster.local" t4
check 5 "old.example.test answers through Gateway legacy with a valid certificate from the lab CA, and its Certificate (Secret old-tls) is Ready" \
  "Follow the chain: Certificate old-tls, its newest CertificateRequest, and the ClusterIssuer it names" t5
finish_checks
