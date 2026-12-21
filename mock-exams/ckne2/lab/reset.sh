#!/usr/bin/env bash
# Start the exam over: setup removes every namespace of the exam from both
# clusters, puts CoreDNS's Corefile back, and builds the questions again.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
