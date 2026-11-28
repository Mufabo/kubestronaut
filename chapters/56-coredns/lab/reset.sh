#!/usr/bin/env bash
# Reset = setup: it restores the cluster's Corefile and rebuilds the namespace.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
