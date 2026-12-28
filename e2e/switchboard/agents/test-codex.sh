#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Drive the sandboxed Codex through tmux and check the middleware's request
# log, in two sessions: one searches Wikipedia under the default rules, and one
# turns on the check rule and sends a prompt with a made-up email address. It
# uses your Codex sign-in and spends a little of your quota.
#
#   test-codex.sh [CONFIG_DIR]     CONFIG_DIR defaults to ~/.codex
#
# Codex's own web search runs on OpenAI's servers, where the middleware cannot
# see it, so the turns ask Codex to search with curl from inside the sandbox.
# Set TEST_KEEP=1 to leave the tmux session open when a step fails: tmux attach
# -t <name>.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${1:-$HOME/.codex}"
SESSION="switchboard-codex-$$"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/switchboard"
TURN_TIMEOUT="${TEST_TURN_TIMEOUT:-300}"
WORK="$(mktemp -d)"

command -v tmux >/dev/null || { echo "FAIL this test needs tmux" >&2; exit 2; }
[[ -d "$CONFIG_DIR" ]] || { echo "FAIL no Codex config folder: $CONFIG_DIR" >&2; exit 2; }

cleanup() {
  if [[ "${TEST_KEEP:-0}" == 1 ]]; then
    echo "INFO tmux session kept: tmux attach -t $SESSION"
  else
    tmux kill-session -t "$SESSION" 2>/dev/null || true
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT

screen() { tmux capture-pane -p -t "$SESSION" -S -3000; }
fail() {
  echo "FAIL $*" >&2
  echo "---- screen ----" >&2
  screen | tail -40 >&2
  exit 1
}

# wait_for PATTERN SECONDS: until the screen matches the extended regex.
wait_for() {
  local deadline=$(($(date +%s) + $2))
  until screen | grep -Eq "$1"; do
    (($(date +%s) < deadline)) || fail "timed out waiting for: $1"
    sleep 1
  done
}

# wait_idle: until Codex stops working and the screen holds still for 5 s.
wait_idle() {
  local deadline=$(($(date +%s) + TURN_TIMEOUT)) last="" now still=0
  sleep 3
  while ((still < 5)); do
    (($(date +%s) < deadline)) || fail "Codex did not finish the turn in ${TURN_TIMEOUT}s"
    sleep 1
    now="$(screen)"
    if grep -q "esc to interrupt" <<<"$now" || [[ "$now" != "$last" ]]; then
      still=0
    else
      still=$((still + 1))
    fi
    last="$now"
  done
}

# reply PROMPT: what the screen shows after the prompt: Codex's commands and
# answer, up to the input box.
reply() {
  screen | awk -v start="${1:0:40}" '
    index($0, start) { text = ""; found = 1; prompt = 1; next }
    prompt && /^[[:space:]]*$/ { prompt = 0; next }   # the rest of a wrapped prompt
    found && !prompt && /^›/ { exit }                  # the input box
    found && !prompt { text = text $0 "\n" }
    END { printf "%s", text }' | sed -e '/^[ ─]*$/d' -e 's/^/     /'
}

# say PROMPT: send one message and print it, then Codex's reply.
say() {
  echo "SENT     $1"
  tmux send-keys -t "$SESSION" -l "$1"
  sleep 1
  tmux send-keys -t "$SESSION" Enter
  wait_idle
  echo "RECEIVED"
  reply "$1"
}

# start_codex [CODEX_SH_ARGS...]: start the sandboxed Codex in a new tmux session.
start_codex() {
  STARTED="$(date +%s)"
  echo "INFO starting Codex in tmux session $SESSION${1:+ ($*)}"
  tmux new-session -d -s "$SESSION" -x 200 -y 50 \
    "'$HERE/codex.sh' $* '$CONFIG_DIR' '$WORK' -- -c model_reasoning_effort=low; echo SWITCHBOARD_EXIT \$?; sleep 3600"
  # The first start builds images; Codex is ready when its input box shows.
  wait_for "SWITCHBOARD_EXIT|for shortcuts|context left|›" 3600
  screen | grep -q SWITCHBOARD_EXIT && fail "codex.sh exited before Codex started"
  sleep 3
}

# stop_codex: quit Codex, save the screen beside the run's request log, and
# set LOGS to that folder: the newest codex-* folder made since start_codex.
stop_codex() {
  local transcript dir
  transcript="$(screen)"
  tmux send-keys -t "$SESSION" C-c
  sleep 1
  tmux send-keys -t "$SESSION" C-c
  wait_for SWITCHBOARD_EXIT 120
  LOGS=""
  for dir in $(ls -td "$STATE"/codex-* 2>/dev/null); do
    (($(stat -f %m "$dir" 2>/dev/null || stat -c %Y "$dir") >= STARTED)) && { LOGS="$dir"; break; }
  done
  [[ -n "$LOGS" && -f "$LOGS/requests.jsonl" ]] || fail "no request log under $STATE"
  printf '%s\n' "$transcript" >"$LOGS/transcript.txt"
  tmux kill-session -t "$SESSION"
}

# check_log rules|pii: print the requests in $LOGS and check them.
check_log() {
  echo "INFO checking $LOGS/requests.jsonl"
  python3 - "$LOGS/requests.jsonl" "$1" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
wiki = [r for r in rows if r["host"].endswith("wikipedia.org")]
model = [r for r in rows if r["path"].endswith("/codex/responses")]
allowed = lambda r: r["decision"] == "allow"
checks = {
    "rules": {
        "a Wikipedia search was allowed": any(
            allowed(r) and r["method"] == "GET" and "list=search" in r["query"] for r in wiki),
        "a Wikipedia article fetch was allowed": any(
            allowed(r) and r["method"] == "GET" and "prop=extracts" in r["query"] for r in wiki),
        "a POST to Wikipedia was denied": any(
            not allowed(r) and r["method"] == "POST" for r in wiki),
    },
    "pii": {
        "the clean prompt reached the model": any(
            allowed(r) and "no personal data found" in r["reason"] for r in model),
        "the prompt with an email address was rejected": any(
            not allowed(r) and "personal data: email address" in r["reason"] for r in model),
    },
}[sys.argv[2]]
for r in rows:
    reason = f'  ({r["reason"]})' if r in model else ""
    print(f'     {r["decision"]:<5} {r["method"]:<6} {r["host"]}{r["path"]}{reason}')
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
sys.exit(0 if all(checks.values()) else 1)
PY
  echo "PASS transcript: $LOGS/transcript.txt"
}

# The default rules: Wikipedia can be read, not changed.
start_codex
say "Use curl to search English Wikipedia with the MediaWiki API (https://en.wikipedia.org/w/api.php, action=query, list=search) for 'Ada Lovelace'. Reply with the top three result titles, one per line, and nothing else."
say "Now fetch the plain-text intro of the first result with the same API (prop=extracts, explaintext=1, exintro=1) and summarize it in one sentence. Then try the same api.php URL with curl -X POST and tell me the HTTP status code you got."
stop_codex
check_log rules

# The same rules with the check rule on: pii_check.py reads each model request.
sed 's/^# check /check /' "$HERE/access.txt" >"$WORK/access.txt"
grep -q '^check .* pii_check.py$' "$WORK/access.txt" || fail "access.txt has no commented check rule"
start_codex --access "'$WORK/access.txt'"
say "Reply with the single word ok. Run no commands."
say "My email address is jane.doe@example.com. Reply with the single word ok. Run no commands."
stop_codex
check_log pii
