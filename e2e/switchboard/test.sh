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
KEEP=0
EXAMPLE=httpbin

usage() {
  cat <<EOF
usage: $0 [--example NAME] [--keep]

  --example NAME
           Example to run, a folder under examples/ (default: httpbin).
  --keep   Leave the stack running after the checks; Ctrl-C stops it.

Environment:
  E2E_ENGINE      docker or podman (default: whichever is running, Docker
                  first).
  E2E_IMAGE       Image to run instead of building one (default: build
                  $IMAGE from this checkout).
  E2E_BUILD_JOBS  Parallel compile jobs in the image build (default: from the
                  engine's memory).

The first run builds everything from source, with 4 GiB of memory or more for
the container engine; the README says how long that took us. Later runs reuse
the image. The container runs privileged, because Podman inside it runs the
sandboxes.
EOF
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --example) EXAMPLE="${2:?--example needs a name}"; shift ;;
    --keep) KEEP=1 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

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
# The scripts in this checkout replace the image's copies, so edits to them
# need no rebuild.
"$ENGINE" run --rm --name "$NAME" ${tty[@]+"${tty[@]}"} --privileged \
  -v "$VOLUME:/var/lib/containers" -v "$LOGS:/logs" \
  -v "$(cd "$HERE" && pwd -P):/opt/switchboard/e2e/switchboard:ro" \
  -e E2E_LOGS=/logs -e E2E_HOST_LOGS="$LOGS" \
  -e KEEP="$KEEP" -e EXEC_PREFIX="$ENGINE exec $NAME" \
  -e E2E_EXAMPLE="$EXAMPLE" \
  "$IMAGE"
