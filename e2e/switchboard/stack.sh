# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Modified by openshell-switchboard contributors, 2026: switchboard end-to-end example.
# shellcheck shell=bash

# Sourced by checks.sh and agents/agent-runner.sh: starts a middleware service
# and a gateway that calls it. Set these first:
#
#   GATEWAY_BIN        openshell-gateway, with openshell-driver-$DRIVER beside it
#   CLI_BIN            openshell
#   DRIVER             the compute driver: podman
#   SUPERVISOR_IMAGE   supervisor image the driver can use
#   SANDBOX_RUNTIME    Linux openshell-sandbox binary
#   SANDBOX_IMAGE      default sandbox image
#   MIDDLEWARE_PYTHON  command that runs a middleware script, such as "uv run"
#   HOST               non-loopback IPv4 address that sandboxes can reach
#   DRIVER_CONFIG      optional extra lines for the driver's gateway.toml table
#   TMP, LOGS          scratch and log directories

free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("", 0)); print(s.getsockname()[1])'
}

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

# start_stack <middleware script> [args...]: start the middleware, which logs
# each request to $REQUEST_LOG, and a gateway registered with it as
# "switchboard". Sets CLI, the openshell command for that gateway, and
# MIDDLEWARE_PID and GATEWAY_PID for stop_stack.
start_stack() {
  local script="$1" run_id="switchboard-$$-$RANDOM" middleware_port gateway_port health_port
  shift
  [[ "$HOST" != 127.* ]] || { echo "HOST must not be a loopback address" >&2; exit 1; }
  middleware_port="$(free_port)"
  gateway_port="$(free_port)"
  health_port="$(free_port)"
  mkdir -p "$TMP/jwt" "$LOGS"

  cat >"$TMP/gateway.toml" <<EOF
[openshell]
version = 2

[openshell.gateway.auth]
allow_unauthenticated_users = true

[openshell.gateway.gateway_jwt]
signing_key_path = "$TMP/jwt/signing.pem"
public_key_path = "$TMP/jwt/public.pem"
kid_path = "$TMP/jwt/kid"
gateway_id = "$run_id"

[[openshell.supervisor.middleware]]
name = "switchboard"
grpc_endpoint = "http://$HOST:$middleware_port"
allow_insecure_transport = true
# The most OpenShell allows: model API requests carry the whole conversation,
# and a check rule must see all of it. The timeout leaves room for a check
# script, which gate.py stops after 20 seconds.
max_payload_bytes = 4194304
timeout = "30s"

[openshell.drivers.$DRIVER]
supervisor_image = "$SUPERVISOR_IMAGE"
default_image = "$SANDBOX_IMAGE"
sandbox_runtime_path = "$SANDBOX_RUNTIME"
${DRIVER_CONFIG:-}
EOF
  openssl genpkey -algorithm ed25519 -out "$TMP/jwt/signing.pem" 2>/dev/null ||
    { echo "FAIL openssl cannot make an ed25519 key" >&2; exit 1; }
  openssl pkey -in "$TMP/jwt/signing.pem" -pubout -out "$TMP/jwt/public.pem" 2>/dev/null
  echo "$run_id" >"$TMP/jwt/kid"

  REQUEST_LOG="$LOGS/requests.jsonl"
  echo "INFO starting middleware $(basename "$(dirname "$script")")/$(basename "$script") on $HOST:$middleware_port"
  $MIDDLEWARE_PYTHON "$script" --port "$middleware_port" --log "$REQUEST_LOG" "$@" \
    >"$LOGS/middleware.log" 2>&1 &
  MIDDLEWARE_PID=$!
  wait_for middleware "$MIDDLEWARE_PID" grep -q serving "$LOGS/middleware.log"

  echo "INFO starting gateway"
  # OpenShell reports usage to its own project by default. These are a fork's
  # binaries, so turn that off; the gateway passes the setting to sandboxes.
  env -u OPENSHELL_DRIVERS -u OPENSHELL_COMPUTE_DRIVER OPENSHELL_TELEMETRY_ENABLED=false "$GATEWAY_BIN" \
    --compute-driver "$DRIVER" --config "$TMP/gateway.toml" \
    --bind-address 127.0.0.1 --port "$gateway_port" --health-port "$health_port" \
    --metrics-port 0 --disable-tls --db-url "sqlite://$TMP/gateway.db" >"$LOGS/gateway.log" 2>&1 &
  GATEWAY_PID=$!
  wait_for gateway "$GATEWAY_PID" curl -fsS "http://127.0.0.1:$health_port/healthz"

  CLI=(env -u OPENSHELL_SANDBOX_POLICY "$CLI_BIN" --gateway-endpoint "http://127.0.0.1:$gateway_port")
}

# stop_stack [sandbox]: delete the sandbox, if named, and stop the gateway and
# middleware.
stop_stack() {
  if [[ -n "${1:-}" && -n "${CLI+x}" ]]; then
    "${CLI[@]}" sandbox delete "$1" >>"$LOGS/setup.log" 2>&1 || true
  fi
  local pid
  for pid in ${GATEWAY_PID:-} ${MIDDLEWARE_PID:-}; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
}
