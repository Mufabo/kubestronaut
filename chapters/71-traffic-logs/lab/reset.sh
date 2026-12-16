#!/usr/bin/env bash
# Reset = setup: it removes what the lab and the reader created first.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
