#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Runs the switchboard end-to-end example. Needs only Docker or Podman: the
# gateway, CLI, middleware, and sandboxes all run inside one container built
# from this checkout. Run with --help for options.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
IMAGE="${E2E_IMAGE:-localhost/switchboard-e2e:latest}"
VOLUME=switchboard-e2e-storage
MODE=container
KEEP=0
EXAMPLE="${E2E_EXAMPLE:-httpbin}"

usage() {
  cat <<EOF
usage: $0 [--example NAME] [--keep] [--host]

  --example NAME
           Example to run, a folder under examples/ (default: httpbin).
  --keep   Leave the stack running after the checks; Ctrl-C stops it.
  --host   Build and run on this machine instead of in a container; needs the
           tools install-prereqs.sh installs.

Environment:
  E2E_ENGINE         docker or podman (default: whichever is running).
  E2E_IMAGE          Image to run instead of building one (default: build
                     $IMAGE from this checkout).
  E2E_BUILD_JOBS     Parallel compile jobs in the image build (default: from
                     the engine's memory).
  E2E_SANDBOX_IMAGE  Sandbox image with curl at /usr/bin/curl (default
                     docker.io/library/buildpack-deps:bookworm-curl). The name
                     ml-sandbox builds e2e/ml-sandbox, which has Claude Code,
                     inside the container.

The first run builds everything from source, which takes 30 minutes or more
with 4 GiB of memory for the container engine. Later runs reuse the build
cache. The container runs privileged, because Podman inside it runs the
sandboxes.
EOF
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --example) EXAMPLE="${2:?--example needs a name}"; shift ;;
    --keep) KEEP=1 ;;
    --host) MODE=host ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

if [[ "$MODE" == host ]]; then
  exec env KEEP="$KEEP" E2E_EXAMPLE="$EXAMPLE" "$HERE/host.sh"
fi

[[ -f "$HERE/examples/$EXAMPLE/checks.sh" ]] || { echo "no example named $EXAMPLE in $HERE/examples" >&2; exit 2; }
# shellcheck source=engine.sh
source "$HERE/engine.sh"
prepare_image always

NAME="switchboard-e2e-$$"
# The container is removed when it exits; keep its logs on this machine. After a
# pass only the request log is left there.
LOGS="$(mktemp -d "${TMPDIR:-/tmp}/switchboard-e2e.XXXXXX")"
tty=()
[[ "$KEEP" -eq 1 && -t 0 ]] && tty=(-it)
status=0
# The scripts in this checkout replace the image's copies, so edits to them
# need no rebuild.
"$ENGINE" run --rm --name "$NAME" ${tty[@]+"${tty[@]}"} --privileged \
  -v "$VOLUME:/var/lib/containers" -v "$LOGS:/logs" \
  -v "$(cd "$HERE" && pwd -P):/opt/switchboard/e2e/switchboard:ro" \
  -e E2E_LOGS=/logs -e E2E_HOST_LOGS="$LOGS" \
  -e KEEP="$KEEP" -e EXEC_PREFIX="$ENGINE exec $NAME" \
  -e E2E_EXAMPLE="$EXAMPLE" \
  ${E2E_SANDBOX_IMAGE:+-e E2E_SANDBOX_IMAGE="$E2E_SANDBOX_IMAGE"} \
  "$IMAGE" || status=$?
exit "$status"
