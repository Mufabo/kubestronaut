#!/usr/bin/env bash
# Reset = setup: it removes the namespaces and the outside servers first.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
