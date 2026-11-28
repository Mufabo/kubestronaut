#!/usr/bin/env bash
# Reset = setup: it restores the Corefile and rebuilds every namespace first.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
