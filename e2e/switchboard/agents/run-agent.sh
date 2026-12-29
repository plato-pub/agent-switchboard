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
                 agent gets a copy of its sign-in and settings files from it,
                 and only a renewed sign-in is copied back.
  WORK_DIR       The folder the agent works in, such as \$PWD.
  --access FILE  Rules for the agent's HTTP requests (default:
                 $HERE/agents/access.txt). Edits take effect within seconds.
  AGENT_ARGS     Passed to the agent, such as -p "a task" for Claude Code or
                 exec "a task" for Codex.

Environment:
  E2E_ENGINE     docker or podman (default: whichever is running, Docker
                 first).
  E2E_IMAGE      A prebuilt image to pull and run, in place of building one.
  E2E_REBUILD    1 rebuilds the image from this checkout before running.

The request log goes to \${XDG_STATE_HOME:-~/.local/state}/switchboard/. The
first run builds the image unless E2E_IMAGE is set; see the README for how
long that took us.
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
[[ "${E2E_REBUILD:-0}" != 1 || -z "${E2E_IMAGE:-}" ]] ||
  { echo "FAIL E2E_IMAGE is set, so nothing is built; unset it to use E2E_REBUILD" >&2; exit 2; }
if [[ "${E2E_REBUILD:-0}" == 1 ]]; then prepare_image always; else prepare_image missing; fi

STATE="${XDG_STATE_HOME:-$HOME/.local/state}/switchboard"
LOGS="$STATE/$AGENT-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGS"
LOGS="$(absolute "$LOGS")"
SCRIPTS="$(absolute "$HERE")"

# The config folder is mounted read-only, and agent-runner.sh gives the agent
# copies of its sign-in and settings files from it. With its permission
# prompts skipped, an agent that could write the real folder could leave
# settings there that run outside the sandbox the next time the agent starts.
# Agents renew their sign-in, and the old one may then stop working, so
# agent-runner.sh hands a changed sign-in file back through this folder.
RETURNED="$(mktemp -d "$STATE/sign-in-XXXXXX")"
RETURNED="$(absolute "$RETURNED")"
finish() {
  local status=$? file name
  trap - EXIT
  for file in "$RETURNED"/* "$RETURNED"/.[!.]*; do
    [[ -f "$file" && -s "$file" ]] || continue
    name="$(basename "$file")"
    cmp -s "$file" "$CONFIG_DIR/$name" ||
      { cp "$file" "$CONFIG_DIR/$name.new" && chmod 600 "$CONFIG_DIR/$name.new" &&
        mv "$CONFIG_DIR/$name.new" "$CONFIG_DIR/$name"; }
  done
  rm -rf "$RETURNED"
  exit "$status"
}
trap finish EXIT

require_shared "$SCRIPTS" "$CONFIG_DIR" "$RETURNED" "$WORK_DIR" "$ACCESS_DIR" "$LOGS"
tty=(-i)
[[ -t 0 && -t 1 ]] && tty=(-it)
# The scripts in this checkout replace the image's copies, so edits to them
# need no rebuild. The access file's folder is mounted, not the file, so an
# editor that saves by renaming still updates what the container sees.
"$ENGINE" run --rm ${tty[@]+"${tty[@]}"} --privileged \
  -v "$VOLUME:/var/lib/containers" \
  -v "$SCRIPTS:/opt/switchboard/e2e/switchboard:ro" \
  -v "$CONFIG_DIR:/agent/config-source:ro" \
  -v "$RETURNED:/agent/sign-in" \
  -v "$WORK_DIR:/agent/work" \
  -v "$ACCESS_DIR:/agent/access:ro" \
  -v "$LOGS:/logs" \
  -e AGENT="$AGENT" -e ACCESS_FILE="/agent/access/$(basename "$ACCESS")" -e E2E_HOST_LOGS="$LOGS" \
  --entrypoint /opt/switchboard/e2e/switchboard/agents/agent-runner.sh \
  "$IMAGE" "$@"
