#!/usr/bin/env bash
# Setup starts from scratch every time, so a reset is a fresh setup.
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "${here}/setup.sh"
