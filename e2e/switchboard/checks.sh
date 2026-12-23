#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Modified by openshell-switchboard contributors, 2026: switchboard end-to-end example.

# Starts the fake-answers middleware, a gateway, and a curl sandbox from
# already built parts, then checks which httpbin.org calls get fake answers and
# which reach httpbin.org. test.sh and runner.sh call it; set these first:
#
#   GATEWAY_BIN        openshell-gateway, with openshell-driver-$DRIVER beside it
#   CLI_BIN            openshell
#   DRIVER             docker or podman
#   SUPERVISOR_IMAGE   supervisor image the driver can use
#   SANDBOX_RUNTIME    Linux openshell-sandbox binary
#   MIDDLEWARE_PYTHON  command that runs middleware.py, such as "uv run"
#   HOST               non-loopback IPv4 address that sandboxes can reach
#   DRIVER_CONFIG      optional extra lines for the driver's gateway.toml table
#   E2E_SANDBOX_IMAGE  optional sandbox image with curl at /usr/bin/curl
#   KEEP               1 leaves the stack running after the checks
#   E2E_LOGS           optional log directory; E2E_HOST_LOGS is its name to print
#   EXEC_PREFIX        optional command that reaches this shell, for the hint
#                      KEEP prints, such as "podman exec <container>"

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${GATEWAY_BIN:?}" "${CLI_BIN:?}" "${DRIVER:?}" "${SUPERVISOR_IMAGE:?}" "${SANDBOX_RUNTIME:?}" \
  "${MIDDLEWARE_PYTHON:?}" "${HOST:?}"
KEEP="${KEEP:-0}"
SANDBOX_IMAGE="${E2E_SANDBOX_IMAGE:-docker.io/library/buildpack-deps:bookworm-curl}"
RUN_ID="switchboard-e2e-$$-$RANDOM"
SANDBOX_NAME="sb-$$-$RANDOM"
TMP="$(mktemp -d)"
LOGS="${E2E_LOGS:-$TMP/logs}"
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
name = "fake-answers"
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

echo "INFO starting middleware on $HOST:$MIDDLEWARE_PORT"
$MIDDLEWARE_PYTHON "$HERE/middleware.py" --port "$MIDDLEWARE_PORT" >"$LOGS/middleware.log" 2>&1 &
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
step "creating sandbox from $SANDBOX_IMAGE" "${CLI[@]}" sandbox create --name "$SANDBOX_NAME" \
  --policy "$HERE/policy.yaml" --no-tty --detach -- sleep infinity

FAILED=0
# check <label> <must-contain...> -- <curl args...>
check() {
  local label="$1" output
  shift
  local -a expect=()
  while [[ "$1" != -- ]]; do expect+=("$1"); shift; done
  shift
  output="$("${CLI[@]}" sandbox exec --name "$SANDBOX_NAME" --no-tty -- curl -sS -i --max-time 30 "$@" 2>&1 || true)"
  for text in "${expect[@]}"; do
    if ! grep -Fiq -- "$text" <<<"$output"; then
      printf 'FAIL %s: missing %q\n' "$label" "$text"
      sed 's/^/    /' <<<"$output"
      if [[ "$label" == *"passes through"* ]]; then
        echo "    This call goes to the real https://httpbin.org: check that it is up and reachable from this network."
      fi
      FAILED=1
      return
    fi
  done
  printf 'PASS %s\n' "$label"
}

check "GET /get passes through to httpbin.org" \
  "HTTP/1.1 200" '"url": "https://httpbin.org/get"' -- https://httpbin.org/get
check "GET /status/418 passes through to httpbin.org" \
  "HTTP/1.1 418" -- https://httpbin.org/status/418
check "GET /uuid gets the fake answer" \
  "HTTP/1.1 200" '"uuid": "00000000-0000-4000-8000-000000000000"' -- https://httpbin.org/uuid
check "POST /post gets the fake answer" \
  "HTTP/1.1 201" "set-cookie: order=FAKE-0001" '"order_id": "FAKE-0001"' -- \
  -X POST -H 'content-type: application/json' -d '{"item":"book"}' https://httpbin.org/post
check "DELETE /delete is denied by the middleware" \
  "HTTP/1.1 403" "middleware_denied" "deletes_not_allowed" -- -X DELETE https://httpbin.org/delete

# The fake file is a 1x1 PNG; httpbin.org's own /image/png is a larger picture.
FAKE_PNG_SHA256=6b7fa434f92a8b80aab02d9bf1a12e49ffcae424e4013a1c4f68b67e3d2bbcd0
download="$("${CLI[@]}" sandbox exec --name "$SANDBOX_NAME" --no-tty -- \
  sh -c 'cd "$HOME" && curl -sS -OJ --max-time 30 https://httpbin.org/image/png && sha256sum fake.png' 2>&1 || true)"
if grep -q "^$FAKE_PNG_SHA256  fake.png" <<<"$download"; then
  echo "PASS GET /image/png downloads the fake file"
else
  echo "FAIL GET /image/png downloads the fake file"
  sed 's/^/    /' <<<"$download"
  FAILED=1
fi

echo "INFO middleware decisions:"
grep -E '^(pass|fake|deny) ' "$LOGS/middleware.log" | sed 's/^/    /'

if [[ "$KEEP" -eq 1 ]]; then
  cat <<EOF

Stack is running. Try:
  ${EXEC_PREFIX:+$EXEC_PREFIX }${CLI[*]} sandbox exec --name $SANDBOX_NAME --no-tty -- curl -sS -i https://httpbin.org/uuid
Ctrl-C stops it.
EOF
  wait "$GATEWAY_PID"
fi

[[ "$FAILED" -eq 0 ]] && echo "ALL PASS switchboard e2e"
exit "$FAILED"
