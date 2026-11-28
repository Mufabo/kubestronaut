#!/usr/bin/env bash
# Reset = setup: it removes the policies, the gateway node's label and address,
# the outside servers, and the namespace first.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
