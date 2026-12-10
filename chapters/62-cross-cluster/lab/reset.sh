#!/usr/bin/env bash
# Reset = setup: it disconnects the clusters and rebuilds the namespaces in both.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
