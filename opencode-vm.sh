#!/usr/bin/env bash
# Main entry point: interactive control UI for the OpenCode KVM sandbox.
set -euo pipefail
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/ui.sh" "$@"
