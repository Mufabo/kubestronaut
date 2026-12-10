#!/usr/bin/env bash
# Reset = setup: it rebuilds the namespace; Istio and the CRDs stay installed.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
