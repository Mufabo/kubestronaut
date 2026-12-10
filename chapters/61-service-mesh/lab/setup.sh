#!/usr/bin/env bash
# Chapter 61 lab: Istio (ambient profile) and two namespaces outside the mesh.
#   ch61-shop  web-v1 and web-v2 (label version, Service web), flaky-good and
#              flaky-bad (Service flaky; bad breaks every response), client
#   ch61-amb   web (Service web) and client
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
# shellcheck source=/dev/null
source "${here}/common.sh"

cluster_require "$LAB_PROFILE"
install_mesh
lab_teardown_ns ch61-shop
lab_teardown_ns ch61-amb
lab_create_ns ch61-shop
lab_create_ns ch61-amb

deploy() {  # deploy <name> <labels> [kind]: a Deployment of one agnhost server, netshoot client, or broken server
  local image args
  case "${3:-server}" in
    server) image=$AGNHOST_IMAGE; args='args: ["netexec", "--http-port=8080"]' ;;
    client) image=$NETSHOOT_IMAGE; args='command: ["sleep", "infinity"]' ;;
    broken) image=$NETSHOOT_IMAGE
            args="command: [\"socat\", \"TCP-LISTEN:8080,fork,reuseaddr\", \"SYSTEM:printf 'HTTP/1.1 503 Service Unavailable\\\\r\\\\nContent-Length: 4\\\\r\\\\nConnection: close\\\\r\\\\n\\\\r\\\\nbad\\\\n'\"]" ;;
  esac
  cat <<YAML
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  replicas: 1
  selector:
    matchLabels: {$2}
  template:
    metadata:
      labels: {$2}
    spec:
      terminationGracePeriodSeconds: 0
      containers:
        - name: main
          image: ${image}
          ${args}
YAML
}
service() {  # service <name> <selector>
  cat <<YAML
---
apiVersion: v1
kind: Service
metadata:
  name: $1
spec:
  selector: {$2}
  ports:
    - {name: http, port: 80, targetPort: 8080}
YAML
}

kubectl -n ch61-shop apply -f - >/dev/null <<YAML
$(deploy web-v1 "app: web, version: v1")
$(deploy web-v2 "app: web, version: v2")
$(service web "app: web")
$(deploy flaky-good "app: flaky, health: good")
$(deploy flaky-bad "app: flaky, health: bad" broken)
$(service flaky "app: flaky")
$(deploy client "app: client" client)
YAML
kubectl -n ch61-amb apply -f - >/dev/null <<YAML
$(deploy web "app: web")
$(service web "app: web")
$(deploy client "app: client" client)
YAML
for d in web-v1 web-v2 flaky-good flaky-bad client; do
  kubectl -n ch61-shop rollout status "deployment/${d}" --timeout=300s >/dev/null
done
for d in web client; do kubectl -n ch61-amb rollout status "deployment/${d}" --timeout=300s >/dev/null; done
info "Lab ready. Test with: kubectl -n ch61-shop exec deploy/client -c main -- curl -s http://web/hostname"
info "A slow request: curl 'http://web/shell?cmd=sleep%203' takes three seconds"
