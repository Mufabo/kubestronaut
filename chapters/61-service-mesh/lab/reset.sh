#!/usr/bin/env bash
# Reset = setup: it rebuilds both namespaces; Istio stays installed.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
