#!/usr/bin/env bash
# Chapter 68: setup starts from scratch every time.
set -euo pipefail
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/setup.sh"
