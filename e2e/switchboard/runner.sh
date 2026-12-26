#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Entry point of the e2e/switchboard/Containerfile image. Starts Podman inside
# this container, loads the supervisor image into it, and runs checks.sh with
# the binaries built into the image.

set -euo pipefail

BIN=/opt/switchboard/bin
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOCKET=/run/podman/podman.sock

mkdir -p /run/podman
podman system service --time=0 "unix://$SOCKET" >/var/log/podman-service.log 2>&1 &
for _ in {1..30}; do
  [[ -S "$SOCKET" ]] && break
  sleep 1
done
[[ -S "$SOCKET" ]] || { echo "FAIL Podman did not start inside the container" >&2; cat /var/log/podman-service.log >&2; exit 1; }

# The supervisor image holds the supervisor binary built into this image. Tag
# it with the binary's hash so a rebuilt binary makes a new image, and an
# unchanged one reuses the image kept on the storage volume.
hash="$(sha256sum "$BIN/openshell-supervisor" | cut -c1-16)"
SUPERVISOR_IMAGE="localhost/switchboard/supervisor:$hash"
if ! podman image exists "$SUPERVISOR_IMAGE"; then
  echo "INFO building supervisor image"
  context="$(mktemp -d)"
  cp "$BIN/openshell-supervisor" "$context/"
  printf 'FROM docker.io/library/debian:trixie-slim\nCOPY --chmod=0555 openshell-supervisor /openshell-supervisor\nUSER 65534:65534\nENTRYPOINT ["/openshell-supervisor"]\n' \
    >"$context/Containerfile"
  podman build --quiet -t "$SUPERVISOR_IMAGE" "$context" >/dev/null
  rm -rf "$context"
fi

# E2E_SANDBOX_IMAGE=ml-sandbox builds e2e/ml-sandbox in this Podman. It is kept
# on the storage volume, so later runs reuse it.
if [[ "${E2E_SANDBOX_IMAGE:-}" == ml-sandbox ]]; then
  export E2E_SANDBOX_IMAGE=localhost/ml-sandbox:latest
  if ! podman image exists "$E2E_SANDBOX_IMAGE"; then
    echo "INFO building the ml-sandbox image (a few minutes the first time)"
    podman build --quiet -t "$E2E_SANDBOX_IMAGE" /opt/switchboard/e2e/ml-sandbox >/dev/null ||
      { echo "FAIL building the ml-sandbox image" >&2; exit 1; }
  fi
fi

export GATEWAY_BIN="$BIN/openshell-gateway"
export CLI_BIN="$BIN/openshell"
export DRIVER=podman
export SUPERVISOR_IMAGE
export SANDBOX_RUNTIME="$BIN/openshell-sandbox"
export MIDDLEWARE_PYTHON=/opt/middleware/bin/python
export HOST="${E2E_HOST:-$(ip route get 1.1.1.1 | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }')}"
export DRIVER_CONFIG="socket_path = \"$SOCKET\""
exec "$HERE/checks.sh"
