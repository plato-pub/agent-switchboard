#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Runs a coding agent in an OpenShell sandbox with every permission prompt
# skipped. Every HTTP request it makes goes to gate.py, which decides it from
# an access file. claude.sh and codex.sh call this script. Needs only Docker or
# Podman. Run with --help for options.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
IMAGE="${E2E_IMAGE:-localhost/switchboard-e2e:latest}"
VOLUME=switchboard-e2e-storage

AGENT="${AGENT:?set by claude.sh or codex.sh}"

usage() {
  cat <<EOF
usage: $AGENT.sh [--access FILE] CONFIG_DIR WORK_DIR [-- AGENT_ARGS...]

  CONFIG_DIR     The agent's config folder, such as ~/.claude or ~/.codex. The
                 agent reads and writes it, including its sign-in.
  WORK_DIR       The folder the agent works in, such as \$PWD.
  --access FILE  Rules for the agent's HTTP requests (default:
                 $HERE/agents/access.txt). Edits take effect within seconds.
  AGENT_ARGS     Passed to the agent, such as -p "a task" for Claude Code or
                 exec "a task" for Codex.

Environment:
  E2E_ENGINE     docker or podman (default: whichever is running).
  E2E_REBUILD    1 rebuilds the image from this checkout before running.

The request log goes to \${XDG_STATE_HOME:-~/.local/state}/switchboard/. The
first run builds the image, which takes 30 minutes or more.
EOF
}

ACCESS="$HERE/agents/access.txt"
positional=()
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --access) ACCESS="${2:?--access needs a file}"; shift ;;
    -h | --help) usage; exit 0 ;;
    --) shift; break ;;
    *) positional+=("$1") ;;
  esac
  shift
done
[[ "${#positional[@]}" -eq 2 ]] || { usage >&2; exit 2; }

# Resolve symlinks: the engine may see a link without what it points to.
absolute() { (cd "$1" && pwd -P); }
for dir in "${positional[@]}"; do
  [[ -d "$dir" ]] || { echo "not a folder: $dir" >&2; exit 2; }
done
[[ -f "$ACCESS" ]] || { echo "no access file: $ACCESS" >&2; exit 2; }
CONFIG_DIR="$(absolute "${positional[0]}")"
WORK_DIR="$(absolute "${positional[1]}")"
ACCESS_DIR="$(absolute "$(dirname "$ACCESS")")"

# shellcheck source=../engine.sh
source "$HERE/engine.sh"
if [[ "${E2E_REBUILD:-0}" == 1 ]]; then prepare_image always; else prepare_image missing; fi

LOGS="${XDG_STATE_HOME:-$HOME/.local/state}/switchboard/$AGENT-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGS"
LOGS="$(absolute "$LOGS")"
SCRIPTS="$(absolute "$HERE")"
require_shared "$SCRIPTS" "$CONFIG_DIR" "$WORK_DIR" "$ACCESS_DIR" "$LOGS"
tty=(-i)
[[ -t 0 && -t 1 ]] && tty=(-it)
# The scripts in this checkout replace the image's copies, so edits to them
# need no rebuild. The access file's folder is mounted, not the file, so an
# editor that saves by renaming still updates what the container sees.
"$ENGINE" run --rm ${tty[@]+"${tty[@]}"} --privileged \
  -v "$VOLUME:/var/lib/containers" \
  -v "$SCRIPTS:/opt/switchboard/e2e/switchboard:ro" \
  -v "$CONFIG_DIR:/agent/config" \
  -v "$WORK_DIR:/agent/work" \
  -v "$ACCESS_DIR:/agent/access:ro" \
  -v "$LOGS:/logs" \
  -e AGENT="$AGENT" -e ACCESS_FILE="/agent/access/$(basename "$ACCESS")" -e E2E_HOST_LOGS="$LOGS" \
  --entrypoint /opt/switchboard/e2e/switchboard/agents/agent-runner.sh \
  "$IMAGE" "$@"
