#!/usr/bin/env bash
# Reset = setup: it removes the namespace and the outside container first.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
