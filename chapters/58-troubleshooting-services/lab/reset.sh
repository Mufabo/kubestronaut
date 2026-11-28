#!/usr/bin/env bash
# Reset = setup: it removes both namespaces and the answer folder first.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
