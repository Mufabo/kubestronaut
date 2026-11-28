#!/usr/bin/env bash
# Reset = setup: it removes the BGP and LB-IPAM objects, the containers, and the namespace first.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
