#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Runs inside the switchboard image for run-agent.sh. Starts gate.py and a
# gateway, creates a sandbox from e2e/ml-sandbox with the work folder and the
# run's copy of the agent's config mounted, and runs the agent in it with its
# permission prompts skipped. While the agent runs, it pushes a new sandbox policy whenever the
# access file names other hosts.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${AGENT:?}" "${ACCESS_FILE:?}"
TMP="$(mktemp -d)"
LOGS=/logs
SANDBOX_NAME="$AGENT"
WORKDIR=/sandbox/work
mkdir -p "$LOGS"

case "$AGENT" in
  claude)
    CONFIG_TARGET=/sandbox/.claude
    SIGN_IN=.credentials.json
    SETTINGS=(settings.json .claude.json)
    # WebSearch runs on Anthropic's servers, out of the middleware's sight,
    # and WebFetch would first ask api.anthropic.com about each domain.
    COMMAND=(claude --dangerously-skip-permissions --disallowedTools WebSearch
      --settings '{"skipWebFetchPreflight": true}')
    ENVIRONMENT=(--env "CLAUDE_CONFIG_DIR=$CONFIG_TARGET" --env CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1)
    BINARIES=(/usr/local/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe)
    ;;
  codex)
    CONFIG_TARGET=/sandbox/.codex
    SIGN_IN=auth.json
    SETTINGS=(config.toml)
    # Codex's own sandbox cannot run inside OpenShell's, which replaces it.
    # Uncompressed requests let a check rule read what Codex sends its model.
    # Codex sets up its databases in a new config folder, and SQLite needs a
    # folder it can write temporary files to.
    COMMAND=(codex --dangerously-bypass-approvals-and-sandbox
      -c features.enable_request_compression=false)
    ENVIRONMENT=(--env "CODEX_HOME=$CONFIG_TARGET" --env "SQLITE_TMPDIR=$CONFIG_TARGET")
    BINARIES=("/usr/local/lib/node_modules/@openai/codex/**")
    ;;
  *) echo "unknown agent: $AGENT" >&2; exit 2 ;;
esac

# The agent's config folder for this run: copies of its sign-in and settings
# files, in this container. Any user may write it, since the sandbox user's
# uid varies.
mkdir -p /agent/config
for file in "$SIGN_IN" "${SETTINGS[@]}"; do
  [[ ! -f "/agent/config-source/$file" ]] || cp "/agent/config-source/$file" /agent/config/
done
chmod -R a+rwX /agent/config

# shellcheck source=../setup.sh
source "$HERE/setup.sh" >>"$LOGS/setup.log"
source "$HERE/stack.sh"

# sandbox_image: build e2e/ml-sandbox in this Podman unless the storage volume
# already has it, and print its name. On a Linux host the mounted folders keep
# their owner's uid, so give the sandbox user that uid. Docker Desktop and
# Podman machines show them as root but let any user write.
sandbox_image() {
  local image=localhost/ml-sandbox:latest owner log status=0
  if ! podman image exists "$image"; then
    echo "INFO building the ml-sandbox image (a few minutes the first time)" >&2
    log="$(mktemp)"
    # Show each Dockerfile step so a long download does not look stuck.
    podman build -t "$image" "$HERE/../ml-sandbox" 2>&1 | tee "$log" |
      { grep --line-buffered '^STEP' || true; } | sed -u 's/^/     /' >&2 || status=$?
    [[ "$status" == 0 ]] ||
      { echo "FAIL building the ml-sandbox image:" >&2; tail -20 "$log" >&2; exit 1; }
    rm -f "$log"
  fi
  owner="$(stat -c %u /agent/work)"
  if [[ "$owner" != 0 ]]; then
    local derived="$image-uid$owner"
    if ! podman image exists "$derived"; then
      printf 'FROM %s\nUSER root\nRUN usermod -o -u %s sandbox\nUSER sandbox\n' "$image" "$owner" |
        podman build --quiet -t "$derived" -f - >/dev/null
    fi
    image="$derived"
  fi
  echo "$image"
}
SANDBOX_IMAGE="$(sandbox_image)"
DRIVER_CONFIG="$DRIVER_CONFIG
allow_driver_config = true
enable_bind_mounts = true

[openshell.drivers.podman.resource_admission]
enabled = false"

write_policy() {
  local binaries=() path
  for path in "${BINARIES[@]}"; do binaries+=(--binary "$path"); done
  "$MIDDLEWARE_PYTHON" "$HERE/agents/gate.py" --access "$ACCESS_FILE" --policy "${binaries[@]}" >"$1"
}

cleanup() {
  local status=$?
  trap - EXIT
  [[ -z "${WATCHER_PID:-}" ]] || kill "$WATCHER_PID" 2>/dev/null || true
  stop_stack "$SANDBOX_NAME"
  # Hand a renewed sign-in back to run-agent.sh.
  if [[ -s "/agent/config/$SIGN_IN" ]] && ! cmp -s "/agent/config/$SIGN_IN" "/agent/config-source/$SIGN_IN"; then
    cp "/agent/config/$SIGN_IN" /agent/sign-in/ || true
  fi
  rm -rf "$TMP"
  echo "INFO request log: $E2E_HOST_LOGS/requests.jsonl" >&2
  exit "$status"
}
trap cleanup EXIT

write_policy "$TMP/policy.json" 2>>"$LOGS/setup.log" ||
  { echo "FAIL $ACCESS_FILE: $(tail -1 "$LOGS/setup.log")" >&2; exit 1; }
start_stack "$HERE/agents/gate.py" --access "$ACCESS_FILE" >>"$LOGS/setup.log"
mounts="$(printf '{"podman": {"mounts": [
  {"type": "bind", "source": "/agent/work", "target": "%s", "read_only": false},
  {"type": "bind", "source": "/agent/config", "target": "%s", "read_only": false}]}}' \
  "$WORKDIR" "$CONFIG_TARGET")"
step "creating the $AGENT sandbox" "${CLI[@]}" sandbox create --name "$SANDBOX_NAME" \
  --policy "$TMP/policy.json" --driver-config-json "$mounts" --no-tty --detach -- sleep infinity

# gate.py rereads the rules itself; the policy only decides which hosts reach it.
watch_policy() {
  while sleep 2; do
    write_policy "$TMP/policy.next" 2>>"$LOGS/setup.log" || continue
    cmp -s "$TMP/policy.next" "$TMP/policy.json" && continue
    if "${CLI[@]}" policy set --policy "$TMP/policy.next" --wait "$SANDBOX_NAME" >>"$LOGS/setup.log" 2>&1; then
      mv "$TMP/policy.next" "$TMP/policy.json"
    fi
  done
}
watch_policy &
WATCHER_PID=$!

tty=(--no-tty)
[[ -t 0 && -t 1 ]] && tty=(--tty)
"${CLI[@]}" sandbox exec --name "$SANDBOX_NAME" "${tty[@]}" --workdir "$WORKDIR" "${ENVIRONMENT[@]}" \
  -- "${COMMAND[@]}" "$@"
