#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Modified by openshell-switchboard contributors, 2026: switchboard end-to-end example.

# Starts one example's middleware, a gateway, and a sandbox from already built
# parts, then runs the example's checks. An example is a folder under examples/
# with middleware.py, policy.yaml, and checks.sh, which defines run_checks and
# may define setup. host.sh and runner.sh call this script; set these first:
#
#   E2E_EXAMPLE        example to run (default httpbin)
#   GATEWAY_BIN        openshell-gateway, with openshell-driver-$DRIVER beside it
#   CLI_BIN            openshell
#   DRIVER             docker or podman
#   SUPERVISOR_IMAGE   supervisor image the driver can use
#   SANDBOX_RUNTIME    Linux openshell-sandbox binary
#   MIDDLEWARE_PYTHON  command that runs middleware.py, such as "uv run"
#   HOST               non-loopback IPv4 address that sandboxes can reach
#   DRIVER_CONFIG      optional extra lines for the driver's gateway.toml table
#   E2E_SANDBOX_IMAGE  optional sandbox image with curl at /usr/bin/curl
#   ANTHROPIC_API_KEY  optional, for examples that run Claude Code
#   KEEP               1 leaves the stack running after the checks
#   E2E_LOGS           optional log directory; E2E_HOST_LOGS is its name to print.
#                      After a pass it keeps only requests.jsonl, the request log.
#   EXEC_PREFIX        optional command that reaches this shell, for the hint
#                      KEEP prints, such as "podman exec <container>"

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${GATEWAY_BIN:?}" "${CLI_BIN:?}" "${DRIVER:?}" "${SUPERVISOR_IMAGE:?}" "${SANDBOX_RUNTIME:?}" \
  "${MIDDLEWARE_PYTHON:?}" "${HOST:?}"
KEEP="${KEEP:-0}"
EXAMPLE="${E2E_EXAMPLE:-httpbin}"
EXAMPLE_DIR="$HERE/examples/$EXAMPLE"
[[ -f "$EXAMPLE_DIR/checks.sh" ]] || { echo "no example named $EXAMPLE in $HERE/examples" >&2; exit 1; }
SANDBOX_IMAGE="${E2E_SANDBOX_IMAGE:-docker.io/library/buildpack-deps:bookworm-curl}"
SANDBOX_NAME="sb-$$-$RANDOM"
TMP="$(mktemp -d)"
LOGS="${E2E_LOGS:-$(mktemp -d "${TMPDIR:-/tmp}/switchboard-e2e.XXXXXX")}"

# shellcheck source=stack.sh
source "$HERE/stack.sh"

cleanup() {
  local status=$?
  trap - EXIT
  stop_stack "$SANDBOX_NAME"
  if [[ "$status" -eq 0 ]]; then
    rm -rf "$TMP"
    # Keep only the request log.
    find "$LOGS" -type f ! -name requests.jsonl -delete
  else
    echo "logs retained in ${E2E_HOST_LOGS:-$LOGS}" >&2
  fi
  exit "$status"
}
trap cleanup EXIT

start_stack "$EXAMPLE_DIR/middleware.py"
# in_sandbox <command...>: run a command in the sandbox and print its output.
in_sandbox() {
  "${CLI[@]}" sandbox exec --name "$SANDBOX_NAME" --no-tty -- "$@" 2>&1 || true
}

FAILED=0
pass() { printf 'PASS %s\n' "$1"; }
fail() {
  printf 'FAIL %s\n' "$1"
  [[ -z "${2:-}" ]] || sed 's/^/    /' <<<"$2"
  FAILED=1
}
# check <label> <must-contain...> -- <curl args...>
check() {
  local label="$1" output
  shift
  local -a expect=()
  while [[ "$1" != -- ]]; do expect+=("$1"); shift; done
  shift
  output="$(in_sandbox curl -sS -i --max-time 30 "$@")"
  for text in "${expect[@]}"; do
    if ! grep -Fiq -- "$text" <<<"$output"; then
      fail "$label: missing $text" "$output"
      [[ -z "${PASS_THROUGH_HINT:-}" || "$label" != *"passes through"* ]] || echo "    $PASS_THROUGH_HINT"
      return
    fi
  done
  pass "$label"
}

SANDBOX_ARGS=()
KEEP_HINT=""
# shellcheck source=/dev/null
source "$EXAMPLE_DIR/checks.sh"
if declare -F setup >/dev/null; then setup; fi
step "creating sandbox from $SANDBOX_IMAGE" "${CLI[@]}" sandbox create --name "$SANDBOX_NAME" \
  --policy "$EXAMPLE_DIR/policy.yaml" ${SANDBOX_ARGS[@]+"${SANDBOX_ARGS[@]}"} --no-tty --detach -- sleep infinity
run_checks

echo "INFO middleware decisions:"
grep -E '^(pass|fake|deny) ' "$LOGS/middleware.log" | sed 's/^/    /'
echo "INFO request log: ${E2E_HOST_LOGS:-$LOGS}/requests.jsonl"

if [[ "$KEEP" -eq 1 ]]; then
  cat <<EOF

Stack is running. Run commands in the sandbox with:
  ${EXEC_PREFIX:+$EXEC_PREFIX }${CLI[*]} sandbox exec --name $SANDBOX_NAME --no-tty -- <command>
$KEEP_HINT
Ctrl-C stops it.
EOF
  wait "$GATEWAY_PID"
fi

[[ "$FAILED" -eq 0 ]] && echo "ALL PASS switchboard e2e: $EXAMPLE"
exit "$FAILED"
