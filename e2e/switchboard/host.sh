#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Modified by openshell-switchboard contributors, 2026: switchboard end-to-end example.

# test.sh --host: builds the gateway, CLI, and supervisor image on this machine
# with the tools install-prereqs.sh installs, then runs checks.sh.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
DRIVER="${E2E_DRIVER:-docker}"
cd "$ROOT"

# Use the tools mise.toml pins (cargo, uv, protoc), even when the calling shell
# has not activated mise.
if command -v mise >/dev/null 2>&1; then
  eval "$(mise env -s bash)"
fi
export PATH="$HOME/.cargo/bin:$PATH"
# On macOS, let the linker find Homebrew's z3, and use Homebrew's openssl if
# the one on PATH (macOS's LibreSSL) cannot make the gateway's ed25519 key.
if command -v brew >/dev/null 2>&1; then
  export LIBRARY_PATH="$(brew --prefix)/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
  if ! openssl genpkey -algorithm ed25519 >/dev/null 2>&1; then
    PATH="$(brew --prefix openssl)/bin:$PATH"
  fi
fi
for tool in cargo uv jq openssl mise; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing $tool: run e2e/switchboard/install-prereqs.sh" >&2; exit 1; }
done

case "$(uname -m)" in x86_64 | amd64) ARCH=amd64 ;; *) ARCH=arm64 ;; esac
SANDBOX_RUNTIME="${E2E_SANDBOX_RUNTIME:-$ROOT/deploy/docker/.build/prebuilt-binaries/$ARCH/openshell-sandbox}"
[[ -x "$SANDBOX_RUNTIME" ]] || { echo "missing $SANDBOX_RUNTIME: run e2e/switchboard/install-prereqs.sh" >&2; exit 1; }

echo "INFO building gateway and CLI"
cargo build --quiet -p openshell-gateway -p openshell-cli
TARGET="$(cargo metadata --format-version=1 --no-deps | jq -er .target_directory)"
if [[ -z "${E2E_SUPERVISOR_IMAGE:-}" ]]; then
  tag="switchboard-e2e-$$-$RANDOM"
  echo "INFO building supervisor image"
  env -u CI -u DOCKER_PLATFORM -u DOCKER_PUSH -u DOCKER_OUTPUT \
    CONTAINER_ENGINE="$DRIVER" PREBUILT_AUTO_STAGE=1 \
    IMAGE_REGISTRY=localhost/openshell-switchboard IMAGE_TAG="$tag" \
    mise run docker:build:supervisor >/dev/null
  E2E_SUPERVISOR_IMAGE="localhost/openshell-switchboard/supervisor:$tag"
fi

detect_host() {
  if [[ -n "${E2E_HOST:-}" ]]; then
    echo "$E2E_HOST"
  elif [[ "$(uname -s)" == Darwin ]]; then
    ipconfig getifaddr "$(route -n get default | awk '/interface:/ { print $2; exit }')"
  else
    ip route get 1.1.1.1 | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }'
  fi
}

export GATEWAY_BIN="$TARGET/debug/openshell-gateway"
export CLI_BIN="$TARGET/debug/openshell"
export DRIVER
export SUPERVISOR_IMAGE="$E2E_SUPERVISOR_IMAGE"
export SANDBOX_RUNTIME
export MIDDLEWARE_PYTHON="uv run --quiet"
HOST="$(detect_host)"
export HOST
exec "$HERE/checks.sh"
