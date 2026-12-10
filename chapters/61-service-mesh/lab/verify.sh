#!/usr/bin/env bash
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${here}/../../../tools/lib.sh"
# shellcheck source=/dev/null
source "${here}/lab.env"
require_lab_cluster

shop=ch61-shop
amb=ch61-amb
# req <ns> <url> [curl options...]   from the namespace's client
req() { local ns=$1 url=$2; shift 2; kubectl -n "$ns" exec deploy/client -c main -- curl -s -m 5 "$@" "$url" 2>/dev/null; }
code() { req "$1" "$2" -o /dev/null -w '%{http_code}'; }
# slow_cut <ns>   a 3-second request to web ends with 504 in under 2.5 seconds
slow_cut() {
  local out
  out="$(req "$1" 'http://web/shell?cmd=sleep%203' -o /dev/null -w '%{http_code} %{time_total}')"
  [[ "${out% *}" == 504 ]] && python3 -c 'import sys; sys.exit(float(sys.argv[1]) >= 2.5)' "${out#* }" 2>/dev/null
}
istio_obj() { kubectl -n "$shop" get "$1" "$2" -o json 2>/dev/null; }

t1() {
  local pods p names n=0
  [[ "$(kubectl get namespace "$shop" -o jsonpath='{.metadata.labels.istio-injection}' 2>/dev/null)" == enabled ]] || return 1
  pods="$(kubectl -n "$shop" get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)"
  for p in $pods; do
    names="$(kubectl -n "$shop" get pod "$p" -o jsonpath='{.spec.containers[*].name} {.spec.initContainers[*].name}' 2>/dev/null)"
    [[ " $names " == *" istio-proxy "* ]] || return 1
    [[ "$(kubectl -n "$shop" get pod "$p" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == True ]] || return 1
    n=$((n + 1))
  done
  ((n == 5))
}
t2() {
  istio_obj virtualservice web | python3 -c '
import json, sys
vs = json.load(sys.stdin)["spec"]
routes = [r for h in vs.get("http", []) for r in h.get("route", [])]
got = sorted((r["destination"].get("subset"), r.get("weight", 0)) for r in routes)
sys.exit(0 if "web" in vs.get("hosts", []) and got == [("v1", 80), ("v2", 20)] else 1)' || return 1
  istio_obj destinationrule web | python3 -c '
import json, sys
dr = json.load(sys.stdin)["spec"]
subs = {s["name"]: s.get("labels", {}) for s in dr.get("subsets", [])}
sys.exit(0 if dr.get("host") == "web" and subs == {"v1": {"version": "v1"}, "v2": {"version": "v2"}} else 1)' || return 1
  [[ "$(req "$shop" http://web/hostname)" == web-v* ]]
}
t3() {
  [[ "$(istio_obj virtualservice web | python3 -c 'import json,sys; print(" ".join(h.get("timeout","") for h in json.load(sys.stdin)["spec"].get("http",[])))' 2>/dev/null)" == 1s ]] &&
    slow_cut "$shop"
}
t4() {
  local _
  istio_obj virtualservice flaky | python3 -c '
import json, sys
http = json.load(sys.stdin)["spec"].get("http", [])
r = http[0].get("retries", {}) if http else {}
sys.exit(0 if r.get("attempts") == 3 and "5xx" in r.get("retryOn", "").split(",") else 1)' || return 1
  for _ in 1 2 3 4 5 6 7 8 9 10; do [[ "$(code "$shop" http://flaky/hostname)" == 200 ]] || return 1; done
}
t5() {
  local bad _ flags
  istio_obj destinationrule flaky | python3 -c '
import json, sys
od = json.load(sys.stdin)["spec"].get("trafficPolicy", {}).get("outlierDetection", {})
sys.exit(0 if od.get("consecutive5xxErrors") == 2 and od.get("baseEjectionTime") == "60s" else 1)' || return 1
  bad="$(kubectl -n "$shop" get pods -l health=bad -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)"
  [[ -n "$bad" ]] || return 1
  for _ in 1 2 3 4 5 6 7 8; do code "$shop" http://flaky/hostname >/dev/null; done
  flags="$(kubectl -n "$shop" exec deploy/client -c istio-proxy -- pilot-agent request GET clusters 2>/dev/null |
    grep "^outbound|80||flaky.${shop}.svc.cluster.local::${bad}:8080::health_flags::")"
  [[ "$flags" == *failed_outlier_check* ]]
}
t6() {
  local p
  [[ "$(kubectl get namespace "$amb" -o jsonpath='{.metadata.labels.istio\.io/dataplane-mode} {.metadata.labels.istio\.io/use-waypoint}' 2>/dev/null)" == "ambient waypoint" ]] || return 1
  for p in $(kubectl -n "$amb" get pods -l 'app in (web,client)' -o name 2>/dev/null); do
    [[ "$(kubectl -n "$amb" get "$p" -o jsonpath='{.metadata.annotations.ambient\.istio\.io/redirection}' 2>/dev/null)" == enabled ]] || return 1
  done
  [[ "$(kubectl -n "$amb" get gateway waypoint -o jsonpath='{.spec.gatewayClassName} {.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)" == "istio-waypoint True" ]] || return 1
  [[ "$(kubectl -n "$amb" get httproute web -o jsonpath='{.spec.parentRefs[0].kind}/{.spec.parentRefs[0].name} {.spec.rules[0].timeouts.request}' 2>/dev/null)" == "Service/web 1s" ]] || return 1
  [[ "$(req "$amb" http://web/hostname)" == web-* ]] && slow_cut "$amb"
}

check 1 "ch61-shop has sidecar injection on, and all five Pods run with an istio-proxy sidecar and are ready" \
  "kubectl label namespace ch61-shop istio-injection=enabled, then restart the Deployments so new Pods get the sidecar" t1
check 2 "DestinationRule web defines subsets v1 and v2 (by label version), and VirtualService web splits traffic 80/20 between them" \
  "route: [{destination: {host: web, subset: v1}, weight: 80}, {destination: {host: web, subset: v2}, weight: 20}]" t2
check 3 "VirtualService web ends every request after 1s: a 3-second request gets 504 quickly" \
  "timeout: 1s on the http route of VirtualService web" t3
check 4 "VirtualService flaky retries failed requests (5xx) up to 3 times, and ten requests in a row all get 200" \
  "retries: {attempts: 3, retryOn: 5xx}" t4
check 5 "DestinationRule flaky ejects an endpoint for 60s after 2 consecutive 5xx errors; client's Envoy has ejected the broken one" \
  "trafficPolicy.outlierDetection: {consecutive5xxErrors: 2, baseEjectionTime: 60s}; istioctl proxy-config endpoint deploy/client -n ch61-shop shows OUTLIER CHECK" t5
check 6 "ch61-amb runs in ambient mode with a waypoint, and HTTPRoute web (parent: the Service web) ends requests after 1s" \
  "kubectl label namespace ch61-amb istio.io/dataplane-mode=ambient; istioctl waypoint apply -n ch61-amb --enroll-namespace; an HTTPRoute with timeouts.request: 1s" t6
finish_checks
