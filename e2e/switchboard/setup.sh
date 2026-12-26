# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash

# Sourced inside the e2e/switchboard/Containerfile image by runner.sh and
# agents/agent-runner.sh. Starts Podman in this container, loads the
# supervisor image into it, and exports what stack.sh needs.

BIN=/opt/switchboard/bin
SOCKET=/run/podman/podman.sock

# containers.conf stages image layers under the storage volume.
mkdir -p /run/podman /var/lib/containers/storage/tmp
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

export GATEWAY_BIN="$BIN/openshell-gateway"
export CLI_BIN="$BIN/openshell"
export DRIVER=podman
export SUPERVISOR_IMAGE
export SANDBOX_RUNTIME="$BIN/openshell-sandbox"
export MIDDLEWARE_PYTHON=/opt/middleware/bin/python
export HOST="${E2E_HOST:-$(ip route get 1.1.1.1 | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }')}"
export DRIVER_CONFIG="socket_path = \"$SOCKET\""

# ml_sandbox_image: build e2e/ml-sandbox in this Podman unless the storage
# volume already has it, and print its name.
ml_sandbox_image() {
  local image=localhost/ml-sandbox:latest
  if ! podman image exists "$image"; then
    echo "INFO building the ml-sandbox image (a few minutes the first time)" >&2
    local log
    log="$(mktemp)"
    # Show each Dockerfile step so a long download does not look stuck.
    local status=0
    podman build -t "$image" /opt/switchboard/e2e/ml-sandbox 2>&1 | tee "$log" |
      { grep --line-buffered '^STEP' || true; } | sed -u 's/^/     /' >&2 || status=$?
    [[ "$status" == 0 ]] ||
      { echo "FAIL building the ml-sandbox image:" >&2; tail -20 "$log" >&2; exit 1; }
    rm -f "$log"
  fi
  echo "$image"
}
