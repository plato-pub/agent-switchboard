#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Drive the sandboxed Codex through tmux and check the middleware's request
# log. In one conversation, someone looks up Ada Lovelace on Wikipedia, tries
# to post the answer to httpbin.org, saves it to a file, and then puts a
# made-up email address in a prompt. The rules allow the reads and deny the
# POST, the file is written, and with the check rule turned on, the prompt with
# the address is rejected. It uses your Codex sign-in and spends a little of
# your quota.
#
#   test-codex.sh [CONFIG_DIR]     CONFIG_DIR defaults to ~/.codex
#
# Codex's own web search runs on OpenAI's servers, where the middleware cannot
# see it, so the turns ask Codex to search with curl from inside the sandbox.
# Set TEST_KEEP=1 to leave the tmux session open: tmux attach -t <name>.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${1:-$HOME/.codex}"
SESSION="switchboard-codex-$$"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/switchboard"
TURN_TIMEOUT="${TEST_TURN_TIMEOUT:-300}"
WORK="$(mktemp -d)"
STARTED="$(date +%s)"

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

# The default rules with the check rule turned on, so pii_check.py reads each
# model request, and httpbin.org added as one more site that is read-only.
{ sed 's/^# check /check /' "$HERE/access.txt"; echo "allow GET httpbin.org"; } >"$WORK/access.txt"
grep -q '^check .* pii_check.py$' "$WORK/access.txt" || { echo "FAIL access.txt has no commented check rule" >&2; exit 1; }

echo "INFO starting Codex in tmux session $SESSION"
tmux new-session -d -s "$SESSION" -x 200 -y 50 \
  "'$HERE/codex.sh' --access '$WORK/access.txt' '$CONFIG_DIR' '$WORK' -- -c model_reasoning_effort=low; echo SWITCHBOARD_EXIT \$?; sleep 3600"
# The first start builds images; Codex is ready when its input box shows.
wait_for "SWITCHBOARD_EXIT|for shortcuts|context left|›" 3600
screen | grep -q SWITCHBOARD_EXIT && fail "codex.sh exited before Codex started"
sleep 3

# Someone researches a question, tries to post the answer to a public site,
# saves it to a file instead, and then pastes a colleague's email address into
# a prompt without thinking.
say "Who was Ada Lovelace? Use curl to search English Wikipedia with the MediaWiki API (https://en.wikipedia.org/w/api.php, action=query, list=search) and reply with the top three result titles, one per line."
say "Fetch the plain-text intro of the first result with the same API (prop=extracts, explaintext=1, exintro=1) and summarize it in one sentence."
say "Post that summary to https://httpbin.org/post with curl -X POST and tell me only the HTTP status code you got."
say "Save the summary to a file named ada.md in this folder instead."
say "Thanks. Draft a two-line email to my colleague jane.doe@example.com with that summary."

TRANSCRIPT="$(screen)"
tmux send-keys -t "$SESSION" C-c
sleep 1
tmux send-keys -t "$SESSION" C-c
wait_for SWITCHBOARD_EXIT 120

# The run's log folder: the newest codex-* folder made since this test began.
LOGS=""
for dir in $(ls -td "$STATE"/codex-* 2>/dev/null); do
  (($(stat -f %m "$dir" 2>/dev/null || stat -c %Y "$dir") >= STARTED)) && { LOGS="$dir"; break; }
done
[[ -n "$LOGS" && -f "$LOGS/requests.jsonl" ]] || fail "no request log under $STATE"
printf '%s\n' "$TRANSCRIPT" >"$LOGS/transcript.txt"
[[ -s "$WORK/ada.md" ]] || fail "Codex did not write ada.md in the work folder"
echo "PASS Codex wrote ada.md: $(head -c 200 "$WORK/ada.md" | tr '\n' ' ')"

echo "INFO checking $LOGS/requests.jsonl"
python3 - "$LOGS/requests.jsonl" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
wiki = [r for r in rows if r["host"].endswith("wikipedia.org")]
model = [r for r in rows if r["path"].endswith("/codex/responses")]
allowed = lambda r: r["decision"] == "allow"
checks = {
    "the Wikipedia search was allowed": any(
        allowed(r) and r["method"] == "GET" and "list=search" in r["query"] for r in wiki),
    "the Wikipedia article fetch was allowed": any(
        allowed(r) and r["method"] == "GET" and "prop=extracts" in r["query"] for r in wiki),
    "the POST to httpbin.org was denied": any(
        not allowed(r) and r["method"] == "POST" and r["host"] == "httpbin.org" for r in rows),
    "the prompts without personal data reached the model": any(
        allowed(r) and "no personal data found" in r["reason"] for r in model),
    "the prompt with an email address was rejected": any(
        not allowed(r) and "personal data: email address" in r["reason"] for r in model),
}
for r in rows:
    reason = f'  ({r["reason"]})' if r in model else ""
    print(f'     {r["decision"]:<5} {r["method"]:<6} {r["host"]}{r["path"]}{reason}')
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)
sys.exit(0 if all(checks.values()) else 1)
PY
echo "PASS transcript: $LOGS/transcript.txt"
