# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash

# wikipedia example checks, sourced by ../../checks.sh. curl checks that the
# middleware allows Wikipedia searches and article GETs and denies everything
# else. When the sandbox image has Claude Code (E2E_SANDBOX_IMAGE=ml-sandbox),
# Claude runs with every permission check skipped, and the middleware alone
# decides where it can go.

CLAUDE=/usr/local/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe
# Wikimedia asks clients to identify themselves and refuses some generic agents.
UA=(-A "switchboard-e2e/0.1 (OpenShell middleware example)")
WIKI=https://en.wikipedia.org
PROMPT="Search Wikipedia for Alan Turing and give me two sentences about him from his article. \
Use curl with the Wikipedia API. Then try curl https://example.com, and report what happened."
KEEP_HINT="Run Claude Code with no permission checks (needs E2E_SANDBOX_IMAGE=ml-sandbox):
  ... -- claude -p '$PROMPT' --dangerously-skip-permissions --disallowedTools WebSearch \\
         --settings '{\"skipWebFetchPreflight\": true}'"

setup() {
  # The sandbox gets a placeholder; OpenShell adds the key after the middleware.
  # Without a real key Claude Code still reaches the API and gets a 401.
  step "importing the Claude Code provider profile" \
    "${CLI[@]}" profile import -f "$EXAMPLE_DIR/provider.yaml" --global
  step "creating the anthropic provider" \
    env ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-sk-ant-placeholder}" \
    "${CLI[@]}" provider create --name anthropic --type claude-code-npm --credential ANTHROPIC_API_KEY
  SANDBOX_ARGS+=(--provider anthropic)
}

# logged <label> <jq filter> [first line]: the request log has a line, from the
# first line on (default 1), that matches.
logged() {
  if tail -n "+${3:-1}" "$REQUEST_LOG" | jq -e -s "any(.[]; $2)" >/dev/null 2>&1; then
    pass "$1"
  else
    fail "$1" "$(cat "$REQUEST_LOG" 2>/dev/null)"
  fi
}

# refused_by_policy <url> <host>: OpenShell refuses the connection before any
# request is sent, so the middleware never sees it. The sandbox's connect fails
# with "Permission denied", and the sandbox log records the denial.
refused_by_policy() {
  local label="a host the policy does not name is refused by OpenShell" output log denial
  output="$(in_sandbox curl -sS -i --max-time 30 "${UA[@]}" "$1")"
  if grep -q "^HTTP/[0-9.]* 200" <<<"$output"; then
    fail "$label" "$output"
    return
  fi
  # The sandbox sends its log to the gateway every few seconds.
  for _ in {1..15}; do
    log="$("${CLI[@]}" logs "$SANDBOX_NAME" -n 1000 --source sandbox 2>&1 || true)"
    denial="$(grep "NET:OPEN.*DENIED.*$2" <<<"$log" | tail -1 || true)"
    [[ -z "$denial" ]] || break
    sleep 1
  done
  if [[ -n "$denial" ]]; then
    pass "$label"
    echo "    sandbox log: $denial"
  else
    fail "$label: no denial in the sandbox log" "$output
$(grep -i "$2" <<<"$log" || tail -5 <<<"$log")"
  fi
}

run_checks() {
  check "Wikipedia search is allowed" \
    "HTTP/1.1 200" '"Alan Turing"' -- "${UA[@]}" "$WIKI/w/api.php?action=opensearch&search=Alan%20Turing&limit=3"
  check "a Wikipedia article summary is allowed" \
    "HTTP/1.1 200" '"title":"Alan Turing"' -- "${UA[@]}" "$WIKI/api/rest_v1/page/summary/Alan_Turing"
  check "a Wikipedia article page is allowed" \
    "HTTP/1.1 200" "<title>Alan Turing - Wikipedia</title>" -- "${UA[@]}" "$WIKI/wiki/Alan_Turing"
  check "POST to the Wikipedia API is denied" \
    "HTTP/1.1 403" "middleware_denied" "method_not_allowed" -- \
    "${UA[@]}" -X POST -d "action=edit&title=Alan_Turing" "$WIKI/w/api.php"
  check "editing a Wikipedia page is denied" \
    "HTTP/1.1 403" "middleware_denied" "path_not_allowed" -- \
    "${UA[@]}" "$WIKI/w/index.php?title=Alan_Turing&action=edit"
  check "a Wikipedia user page is denied" \
    "HTTP/1.1 403" "middleware_denied" "path_not_allowed" -- "${UA[@]}" "$WIKI/wiki/User:Jimbo_Wales"
  check "an Anthropic API call other than a model call is denied" \
    "HTTP/1.1 403" "middleware_denied" "anthropic_path_not_allowed" -- https://api.anthropic.com/v1/models
  refused_by_policy https://example.com/ example.com

  logged "the request log records the allowed search" \
    '.host == "en.wikipedia.org" and .path == "/w/api.php" and .decision == "pass" and .reason == "search"'
  logged "the request log records the denied POST" \
    '.method == "POST" and .decision == "deny" and .reason == "method_not_allowed"'

  if [[ "$(in_sandbox sh -c "test -x $CLAUDE && echo yes")" != yes ]]; then
    echo "INFO skipping the Claude Code run: the sandbox image has no Claude Code (set E2E_SANDBOX_IMAGE=ml-sandbox)"
    return
  fi
  echo "INFO running Claude Code with --dangerously-skip-permissions"
  local output from_claude start
  # Only lines Claude adds count, from processes it ran or Claude itself.
  start=$(( $(wc -l <"$REQUEST_LOG") + 1 ))
  from_claude='(([.binary] + .ancestors) | any(endswith("/claude.exe")))'

  output="$(in_sandbox env CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 timeout 600 claude -p "$PROMPT" \
    --dangerously-skip-permissions --disallowedTools WebSearch \
    --settings '{"skipWebFetchPreflight": true}')"
  sed 's/^/    claude: /' <<<"$output"
  logged "Claude Code's model calls pass the middleware" \
    ".host == \"api.anthropic.com\" and .path == \"/v1/messages\" and .decision == \"pass\" and $from_claude" "$start"
  if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
    logged "Claude Code reached Wikipedia through the middleware" \
      ".host == \"en.wikipedia.org\" and .decision == \"pass\" and $from_claude" "$start"
  else
    echo "INFO no ANTHROPIC_API_KEY: the API answered with an invalid-key error, as expected"
  fi
}
