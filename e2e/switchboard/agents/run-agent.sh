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
if [[ "${E2E_REBUILD:-0}" == 1 ]]; then prepare_image always; else prepare_image missing; fi

STATE="${XDG_STATE_HOME:-$HOME/.local/state}/switchboard"
LOGS="$STATE/$AGENT-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGS"
LOGS="$(absolute "$LOGS")"
SCRIPTS="$(absolute "$HERE")"

# The agent gets copies of its sign-in and settings files, not the config
# folder: with its permission prompts skipped, an agent that could write the
# real folder could leave settings there that run outside the sandbox the next
# time the agent starts. Only the sign-in file is copied back, because agents
# renew it and the old one may stop working.
case "$AGENT" in
  claude) SIGN_IN=.credentials.json; SETTINGS=(settings.json .claude.json) ;;
  codex) SIGN_IN=auth.json; SETTINGS=(config.toml) ;;
  *) echo "unknown agent: $AGENT" >&2; exit 2 ;;
esac
SESSION="$(mktemp -d "$STATE/session-XXXXXX")"
SESSION="$(absolute "$SESSION")"
finish() {
  local status=$?
  trap - EXIT
  if [[ -s "$SESSION/$SIGN_IN" ]] && ! cmp -s "$SESSION/$SIGN_IN" "$CONFIG_DIR/$SIGN_IN"; then
    cp -p "$SESSION/$SIGN_IN" "$CONFIG_DIR/$SIGN_IN.new" &&
      mv "$CONFIG_DIR/$SIGN_IN.new" "$CONFIG_DIR/$SIGN_IN"
  fi
  rm -rf "$SESSION"
  exit "$status"
}
trap finish EXIT
for file in "$SIGN_IN" "${SETTINGS[@]}"; do
  [[ ! -f "$CONFIG_DIR/$file" ]] || cp -p "$CONFIG_DIR/$file" "$SESSION/$file"
done

require_shared "$SCRIPTS" "$SESSION" "$WORK_DIR" "$ACCESS_DIR" "$LOGS"
tty=(-i)
[[ -t 0 && -t 1 ]] && tty=(-it)
# The scripts in this checkout replace the image's copies, so edits to them
# need no rebuild. The access file's folder is mounted, not the file, so an
# editor that saves by renaming still updates what the container sees.
"$ENGINE" run --rm ${tty[@]+"${tty[@]}"} --privileged \
  -v "$VOLUME:/var/lib/containers" \
  -v "$SCRIPTS:/opt/switchboard/e2e/switchboard:ro" \
  -v "$SESSION:/agent/config" \
  -v "$WORK_DIR:/agent/work" \
  -v "$ACCESS_DIR:/agent/access:ro" \
  -v "$LOGS:/logs" \
  -e AGENT="$AGENT" -e ACCESS_FILE="/agent/access/$(basename "$ACCESS")" -e E2E_HOST_LOGS="$LOGS" \
  --entrypoint /opt/switchboard/e2e/switchboard/agents/agent-runner.sh \
  "$IMAGE" "$@"
