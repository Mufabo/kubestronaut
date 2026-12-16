#!/usr/bin/env bash
# Reset = setup: it removes everything the exam and the candidate created first.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
