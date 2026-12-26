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
RUN_ID="switchboard-e2e-$$-$RANDOM"
SANDBOX_NAME="sb-$$-$RANDOM"
TMP="$(mktemp -d)"
LOGS="${E2E_LOGS:-$(mktemp -d "${TMPDIR:-/tmp}/switchboard-e2e.XXXXXX")}"
mkdir -p "$LOGS" "$TMP/jwt"
[[ "$HOST" != 127.* ]] || { echo "HOST must not be a loopback address" >&2; exit 1; }

free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("", 0)); print(s.getsockname()[1])'
}
MIDDLEWARE_PORT="$(free_port)"
GATEWAY_PORT="$(free_port)"
HEALTH_PORT="$(free_port)"

cleanup() {
  local status=$?
  trap - EXIT
  [[ -n "${CLI+x}" ]] && "${CLI[@]}" sandbox delete "$SANDBOX_NAME" >>"$LOGS/setup.log" 2>&1 || true
  for pid in ${GATEWAY_PID:-} ${MIDDLEWARE_PID:-}; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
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

step() {
  echo "INFO $1"
  shift
  "$@" >>"$LOGS/setup.log" 2>&1 || { echo "FAIL $*" >&2; tail -20 "$LOGS/setup.log" >&2; exit 1; }
}

wait_for() {
  local label="$1" pid="$2"
  shift 2
  for _ in {1..90}; do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "FAIL $label exited" >&2
      tail -20 "$LOGS/$label.log" >&2
      exit 1
    fi
    if "$@" >/dev/null 2>&1; then return; fi
    sleep 1
  done
  echo "FAIL $label did not start" >&2
  tail -20 "$LOGS/$label.log" >&2
  exit 1
}

cat >"$TMP/gateway.toml" <<EOF
[openshell]
version = 2

[openshell.gateway.auth]
allow_unauthenticated_users = true

[openshell.gateway.gateway_jwt]
signing_key_path = "$TMP/jwt/signing.pem"
public_key_path = "$TMP/jwt/public.pem"
kid_path = "$TMP/jwt/kid"
gateway_id = "$RUN_ID"

[[openshell.supervisor.middleware]]
name = "switchboard"
grpc_endpoint = "http://$HOST:$MIDDLEWARE_PORT"
allow_insecure_transport = true
max_payload_bytes = 262144
timeout = "5s"

[openshell.drivers.$DRIVER]
supervisor_image = "$SUPERVISOR_IMAGE"
default_image = "$SANDBOX_IMAGE"
sandbox_runtime_path = "$SANDBOX_RUNTIME"
${DRIVER_CONFIG:-}
EOF
openssl genpkey -algorithm ed25519 -out "$TMP/jwt/signing.pem" 2>/dev/null ||
  { echo "FAIL openssl cannot make an ed25519 key" >&2; exit 1; }
openssl pkey -in "$TMP/jwt/signing.pem" -pubout -out "$TMP/jwt/public.pem" 2>/dev/null
echo "$RUN_ID" >"$TMP/jwt/kid"

REQUEST_LOG="$LOGS/requests.jsonl"
echo "INFO starting $EXAMPLE middleware on $HOST:$MIDDLEWARE_PORT"
$MIDDLEWARE_PYTHON "$EXAMPLE_DIR/middleware.py" --port "$MIDDLEWARE_PORT" --log "$REQUEST_LOG" \
  >"$LOGS/middleware.log" 2>&1 &
MIDDLEWARE_PID=$!
wait_for middleware "$MIDDLEWARE_PID" grep -q serving "$LOGS/middleware.log"

echo "INFO starting gateway"
env -u OPENSHELL_DRIVERS -u OPENSHELL_COMPUTE_DRIVER "$GATEWAY_BIN" \
  --compute-driver "$DRIVER" --config "$TMP/gateway.toml" \
  --bind-address 127.0.0.1 --port "$GATEWAY_PORT" --health-port "$HEALTH_PORT" \
  --metrics-port 0 --disable-tls --db-url "sqlite://$TMP/gateway.db" >"$LOGS/gateway.log" 2>&1 &
GATEWAY_PID=$!
wait_for gateway "$GATEWAY_PID" curl -fsS "http://127.0.0.1:$HEALTH_PORT/healthz"

CLI=(env -u OPENSHELL_SANDBOX_POLICY "$CLI_BIN" --gateway-endpoint "http://127.0.0.1:$GATEWAY_PORT")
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
