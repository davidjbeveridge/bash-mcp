#!/usr/bin/env bash

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
server_path="$script_dir/mcp_bash_server.js"

if command -v node >/dev/null 2>&1; then
  exec node "$server_path" "$@"
fi

echo "node is required to run bash-mcp" >&2
exit 1
