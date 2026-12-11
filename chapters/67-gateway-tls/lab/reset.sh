#!/usr/bin/env bash
# Reset = setup: it removes the namespaces, the lab CA, the pool, and the outside container first.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
