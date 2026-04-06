#!/usr/bin/env bash

set -euo pipefail

SERVER_NAME="bash-mcp"
DRY_RUN=0
FORCE=0
ALL_FOUND=0
TOOLS_CSV=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}/bash-mcp"
BIN_DIR="${XDG_BIN_HOME:-$HOME/.local/bin}"
LAUNCHER_PATH="$BIN_DIR/bash-mcp-server"
SERVER_PATH="$INSTALL_ROOT/mcp_bash_server.js"
WRAPPER_PATH="$INSTALL_ROOT/bash_mcp.sh"
PACKAGE_JSON_PATH="$INSTALL_ROOT/package.json"
PACKAGE_LOCK_PATH="$INSTALL_ROOT/package-lock.json"

require_node() {
  if ! command -v node >/dev/null 2>&1; then
    echo "node is required to install bash-mcp." >&2
    exit 1
  fi
}

node_path() {
  require_node
  command -v node
}

usage() {
  cat <<'EOF'
Usage: ./install.sh [options]

Install bash-mcp for one or more local MCP clients.

Options:
  --tool <list>         Comma-separated list of targets:
                        codex,claude,claude-desktop,cursor,augment,copilot-cli,copilot-vscode
  --all-found           Install into every detected client.
  --server-name <name>  MCP server name to register. Default: bash-mcp
  --dry-run             Print planned actions without changing anything.
  --force               Continue even if a target client is not detected.
  -h, --help            Show this help text.
EOF
}

log() {
  printf '%s\n' "$*"
}

warn() {
  printf 'warning: %s\n' "$*" >&2
}

run_cmd() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] '
    printf '%q ' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

platform() {
  case "$(uname -s)" in
    Darwin) printf 'macos' ;;
    Linux) printf 'linux' ;;
    *)
      printf 'unsupported'
      ;;
  esac
}

ensure_supported_platform() {
  local os_name
  os_name="$(platform)"
  if [[ "$os_name" == "unsupported" ]]; then
    echo "bash-mcp install currently supports macOS and Linux only." >&2
    exit 1
  fi
}

detect_targets() {
  local found=()

  command -v codex >/dev/null 2>&1 && found+=("codex")
  command -v claude >/dev/null 2>&1 && found+=("claude")
  [[ -f "$(claude_desktop_config_path)" || -d "$(dirname "$(claude_desktop_config_path)")" ]] && found+=("claude-desktop")
  [[ -d "$HOME/.cursor" || -n "$(command -v cursor-agent 2>/dev/null || true)" ]] && found+=("cursor")
  [[ -d "$HOME/.augment" || -n "$(command -v auggie 2>/dev/null || true)" ]] && found+=("augment")
  [[ -d "$HOME/.copilot" || -n "$(command -v gh 2>/dev/null || true)" ]] && found+=("copilot-cli")
  [[ -d "$(dirname "$(copilot_vscode_path)")" ]] && found+=("copilot-vscode")

  printf '%s\n' "${found[@]}"
}

claude_desktop_config_path() {
  if [[ "$(platform)" == "macos" ]]; then
    printf '%s\n' "$HOME/Library/Application Support/Claude/claude_desktop_config.json"
  else
    printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/Claude/claude_desktop_config.json"
  fi
}

copilot_vscode_path() {
  if [[ "$(platform)" == "macos" ]]; then
    printf '%s\n' "$HOME/Library/Application Support/Code/User/mcp.json"
  else
    printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/Code/User/mcp.json"
  fi
}

stage_files() {
  require_node
  log "Staging bash-mcp into $INSTALL_ROOT"
  run_cmd mkdir -p "$INSTALL_ROOT" "$BIN_DIR"
  run_cmd cp "$SCRIPT_DIR/mcp_bash_server.js" "$SERVER_PATH"
  run_cmd cp "$SCRIPT_DIR/bash_mcp.sh" "$WRAPPER_PATH"
  run_cmd cp "$SCRIPT_DIR/package.json" "$PACKAGE_JSON_PATH"
  run_cmd cp "$SCRIPT_DIR/package-lock.json" "$PACKAGE_LOCK_PATH"
  run_cmd chmod 755 "$SERVER_PATH" "$WRAPPER_PATH"
  run_cmd npm install --omit=dev --prefix "$INSTALL_ROOT"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] write launcher %s\n' "$LAUNCHER_PATH"
    return 0
  fi

  cat >"$LAUNCHER_PATH" <<EOF
#!/usr/bin/env bash
set -euo pipefail
exec "$WRAPPER_PATH" "\$@"
EOF
  chmod 755 "$LAUNCHER_PATH"
}

json_merge_stdio_server() {
  local file_path="$1"
  local top_key="$2"
  local server_name="$3"
  local command_path="$4"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] merge %s -> %s[%s]\n' "$server_name" "$file_path" "$top_key"
    return 0
  fi

  mkdir -p "$(dirname "$file_path")"
  python3 - "$file_path" "$top_key" "$server_name" "$command_path" <<'PY'
import json
import sys
from pathlib import Path

file_path = Path(sys.argv[1]).expanduser()
top_key = sys.argv[2]
server_name = sys.argv[3]
command_path = sys.argv[4]

if file_path.exists():
    data = json.loads(file_path.read_text() or "{}")
else:
    data = {}

if not isinstance(data, dict):
    raise SystemExit(f"{file_path} must contain a JSON object")

servers = data.setdefault(top_key, {})
if not isinstance(servers, dict):
    raise SystemExit(f"{file_path}:{top_key} must be a JSON object")

servers[server_name] = {"command": command_path, "args": []}
file_path.write_text(json.dumps(data, indent=2) + "\n")
PY
}

json_merge_copilot_cli_server() {
  local file_path="$1"
  local server_name="$2"
  local command_path="$3"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] merge %s -> %s[servers]\n' "$server_name" "$file_path"
    return 0
  fi

  mkdir -p "$(dirname "$file_path")"
  python3 - "$file_path" "$server_name" "$command_path" <<'PY'
import json
import sys
from pathlib import Path

file_path = Path(sys.argv[1]).expanduser()
server_name = sys.argv[2]
command_path = sys.argv[3]

if file_path.exists():
    data = json.loads(file_path.read_text() or "{}")
else:
    data = {}

if not isinstance(data, dict):
    raise SystemExit(f"{file_path} must contain a JSON object")

servers = data.setdefault("servers", {})
if not isinstance(servers, dict):
    raise SystemExit(f"{file_path}:servers must be a JSON object")

servers[server_name] = {
    "type": "local",
    "command": command_path,
    "args": [],
    "tools": ["*"],
}
file_path.write_text(json.dumps(data, indent=2) + "\n")
PY
}

json_merge_vscode_server() {
  local file_path="$1"
  local server_name="$2"
  local command_path="$3"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] merge %s -> %s[servers]\n' "$server_name" "$file_path"
    return 0
  fi

  mkdir -p "$(dirname "$file_path")"
  python3 - "$file_path" "$server_name" "$command_path" <<'PY'
import json
import sys
from pathlib import Path

file_path = Path(sys.argv[1]).expanduser()
server_name = sys.argv[2]
command_path = sys.argv[3]

if file_path.exists():
    data = json.loads(file_path.read_text() or "{}")
else:
    data = {}

if not isinstance(data, dict):
    raise SystemExit(f"{file_path} must contain a JSON object")

servers = data.setdefault("servers", {})
if not isinstance(servers, dict):
    raise SystemExit(f"{file_path}:servers must be a JSON object")

servers[server_name] = {
    "type": "stdio",
    "command": command_path,
    "args": [],
}
file_path.write_text(json.dumps(data, indent=2) + "\n")
PY
}

install_codex() {
  if ! command -v codex >/dev/null 2>&1; then
    [[ "$FORCE" -eq 1 ]] && { warn "codex CLI not found; skipping"; return 0; }
    echo "codex CLI is required for the codex target." >&2
    exit 1
  fi
  run_cmd codex mcp remove "$SERVER_NAME" >/dev/null 2>&1 || true
  run_cmd codex mcp add "$SERVER_NAME" -- "$LAUNCHER_PATH"
}

install_claude() {
  if ! command -v claude >/dev/null 2>&1; then
    [[ "$FORCE" -eq 1 ]] && { warn "claude CLI not found; skipping"; return 0; }
    echo "claude CLI is required for the claude target." >&2
    exit 1
  fi
  run_cmd claude mcp remove --scope user "$SERVER_NAME" >/dev/null 2>&1 || true
  run_cmd claude mcp add --scope user "$SERVER_NAME" -- "$LAUNCHER_PATH"
}

install_claude_desktop() {
  local file_path
  local node_bin
  file_path="$(claude_desktop_config_path)"
  node_bin="$(node_path)"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run] merge %s -> %s[mcpServers] using %s %s\n' "$SERVER_NAME" "$file_path" "$node_bin" "$SERVER_PATH"
    return 0
  fi

  mkdir -p "$(dirname "$file_path")"
  python3 - "$file_path" "$SERVER_NAME" "$node_bin" "$SERVER_PATH" <<'PY'
import json
import sys
from pathlib import Path

file_path = Path(sys.argv[1]).expanduser()
server_name = sys.argv[2]
node_bin = sys.argv[3]
server_path = sys.argv[4]

if file_path.exists():
    data = json.loads(file_path.read_text() or "{}")
else:
    data = {}

if not isinstance(data, dict):
    raise SystemExit(f"{file_path} must contain a JSON object")

servers = data.setdefault("mcpServers", {})
if not isinstance(servers, dict):
    raise SystemExit(f"{file_path}:mcpServers must be a JSON object")

servers[server_name] = {
    "command": node_bin,
    "args": [server_path],
    "env": {},
}
file_path.write_text(json.dumps(data, indent=2) + "\n")
PY
}

install_cursor() {
  json_merge_stdio_server "$HOME/.cursor/mcp.json" "mcpServers" "$SERVER_NAME" "$LAUNCHER_PATH"
}

install_augment() {
  json_merge_stdio_server "$HOME/.augment/settings.json" "mcpServers" "$SERVER_NAME" "$LAUNCHER_PATH"
}

install_copilot_cli() {
  json_merge_copilot_cli_server "$HOME/.copilot/mcp-config.json" "$SERVER_NAME" "$LAUNCHER_PATH"
}

install_copilot_vscode() {
  json_merge_vscode_server "$(copilot_vscode_path)" "$SERVER_NAME" "$LAUNCHER_PATH"
}

interactive_select_targets() {
  local detected=()
  mapfile -t detected < <(detect_targets)
  if [[ "${#detected[@]}" -eq 0 ]]; then
    detected=(codex claude claude-desktop cursor augment copilot-cli copilot-vscode)
  fi

  log "Detected install targets:"
  local index=1
  for target in "${detected[@]}"; do
    log "  $index. $target"
    index=$((index + 1))
  done
  printf 'Enter comma-separated targets to configure [%s]: ' "$(IFS=,; echo "${detected[*]}")"
  read -r selection
  if [[ -z "$selection" ]]; then
    TOOLS_CSV="$(IFS=,; echo "${detected[*]}")"
  else
    TOOLS_CSV="$selection"
  fi
}

parse_args() {
  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --tool)
        TOOLS_CSV="${2:-}"
        shift 2
        ;;
      --all-found)
        ALL_FOUND=1
        shift
        ;;
      --server-name)
        SERVER_NAME="${2:-}"
        shift 2
        ;;
      --dry-run)
        DRY_RUN=1
        shift
        ;;
      --force)
        FORCE=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo "Unknown argument: $1" >&2
        usage >&2
        exit 1
        ;;
    esac
  done
}

resolve_targets() {
  if [[ "$ALL_FOUND" -eq 1 ]]; then
    mapfile -t targets < <(detect_targets)
    TOOLS_CSV="$(IFS=,; echo "${targets[*]}")"
  elif [[ -z "$TOOLS_CSV" ]]; then
    interactive_select_targets
  fi

  IFS=',' read -r -a SELECTED_TARGETS <<<"$TOOLS_CSV"
  if [[ "${#SELECTED_TARGETS[@]}" -eq 0 ]]; then
    echo "No install targets selected." >&2
    exit 1
  fi
}

main() {
  ensure_supported_platform
  parse_args "$@"
  resolve_targets
  stage_files

  local target
  for target in "${SELECTED_TARGETS[@]}"; do
    target="${target// /}"
    [[ -z "$target" ]] && continue
    log "Configuring $target"
    case "$target" in
      codex) install_codex ;;
      claude) install_claude ;;
      claude-desktop) install_claude_desktop ;;
      cursor) install_cursor ;;
      augment) install_augment ;;
      copilot-cli) install_copilot_cli ;;
      copilot-vscode) install_copilot_vscode ;;
      *)
        echo "Unknown install target: $target" >&2
        exit 1
        ;;
    esac
  done

  log "bash-mcp is staged at $INSTALL_ROOT"
  log "Launcher: $LAUNCHER_PATH"
}

main "$@"
