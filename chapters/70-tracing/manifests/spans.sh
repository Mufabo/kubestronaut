#!/usr/bin/env bash
# Read traces from Jaeger's HTTP API (port-forwarded to localhost:16686).
#   spans.sh <trace id>                     the trace as a tree, one line per span:
#                                           start and duration in ms, service, kind, HTTP status
#   spans.sh -l <service> [<key>=<value>]   the service's traces of the last hour, or of $SINCE
#                                           ("5 minutes"), newest first:
#                                           trace ID, number of spans, duration in ms, root service
#                                           only those with a span that has the attribute, if given
set -euo pipefail
api="${JAEGER:-localhost:16686}/api/v3/traces"

# every span, with its service's name and its times in ms
# shellcheck disable=SC2016 # $s and $a are jq's
flat='[.result.resourceSpans[]? | (.resource.attributes[] | select(.key == "service.name").value.stringValue) as $s
  | .scopeSpans[].spans[]
  | (reduce (.attributes // [])[] as $a ({}; .[$a.key] = $a.value.stringValue)) as $a
  | {service: $s, traceId, id: .spanId, parent: (.parentSpanId // ""), name,
     kind: (["", "internal", "server", "client", "producer", "consumer"][.kind // 0]),
     start: (.startTimeUnixNano | tonumber / 1e6), end: (.endTimeUnixNano | tonumber / 1e6),
     status: ($a["http.status_code"] // $a["http.response.status_code"] // "-")}]'

if [[ "${1:-}" == -l ]]; then
  args=(--data-urlencode "query.service_name=${2:?service}" --data-urlencode "query.num_traces=200"
    --data-urlencode "query.start_time_min=$(date -u -d "-${SINCE:-1 hour}" +%Y-%m-%dT%H:%M:%SZ)"
    --data-urlencode "query.start_time_max=$(date -u -d '+1 minute' +%Y-%m-%dT%H:%M:%SZ)")
  [[ -z "${3:-}" ]] || args+=(--data-urlencode "query.attributes={\"${3%%=*}\":\"${3#*=}\"}")
  curl -s -G "$api" "${args[@]}" | jq -r "if .result then $flat else [] end"'
    | group_by(.traceId) | sort_by(-(map(.start) | min)) | .[]
    | (map(.id)) as $ids
    | "\(.[0].traceId)  \(length)  \((map(.end) | max) - (map(.start) | min) | round)  \(
        map(select(.parent as $p | $ids | index($p) | not)) | sort_by(.start) | .[0].service)"'
else
  curl -s "${api}/${1:?trace id}" | jq -r "if .result then $flat else [] end"'
    | . as $all | (map(.id)) as $ids | (map(.start) | min) as $t0
    | def pad($n): tostring | (" " * ([$n - length, 0] | max)) + .;
      def tree($depth): sort_by(.start)[]
        | "\(.start - $t0 | round | pad(6)) \(.end - .start | round | pad(6))  \("  " * $depth)\(.service) \(.kind)  \(.status)",
          (.id as $id | $all | map(select(.parent == $id)) | tree($depth + 1));
      map(select(.parent as $p | $ids | index($p) | not)) | tree(0)'
fi
