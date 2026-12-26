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
           Example to run, a folder under examples/: httpbin (default) or
           wikipedia.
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
  ANTHROPIC_API_KEY  API key for the wikipedia example's Claude Code run.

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

pick_engine() {
  local engine
  for engine in ${E2E_ENGINE:-docker podman}; do
    if command -v "$engine" >/dev/null 2>&1 && "$engine" info >/dev/null 2>&1; then
      echo "$engine"
      return
    fi
  done
  cat >&2 <<EOF
FAIL no running container engine. Install and start one of:
  Docker Desktop (macOS, Windows with WSL2)  https://docs.docker.com/desktop/
  Docker Engine (Linux)                      https://docs.docker.com/engine/install/
  Podman                                     https://podman.io/docs/installation
       on macOS or Windows also run: podman machine init --memory 4096 && podman machine start
EOF
  exit 1
}
[[ -f "$HERE/examples/$EXAMPLE/checks.sh" ]] || { echo "no example named $EXAMPLE in $HERE/examples" >&2; exit 2; }
ENGINE="$(pick_engine)"
echo "INFO using $ENGINE"

# Each compile job can take 2-3 GiB: one job below 8 GiB, else one per 4 GiB.
memory_bytes() {
  if [[ "$ENGINE" == podman ]]; then
    podman info --format '{{.Host.MemTotal}}'
  else
    docker info --format '{{.MemTotal}}'
  fi
}
# A VM set to 4 GiB reports a little less, so round to the nearest GiB.
MEMORY_GIB=$(( ($(memory_bytes 2>/dev/null || echo 0) + 536870912) / 1073741824 ))
JOBS="${E2E_BUILD_JOBS:-$(( MEMORY_GIB < 8 ? 1 : MEMORY_GIB / 4 ))}"
if [[ -z "${E2E_IMAGE:-}" ]] && (( MEMORY_GIB > 0 && MEMORY_GIB < 4 )); then
  echo "FAIL $ENGINE has ${MEMORY_GIB} GiB of memory; building the image needs at least 4 GiB." >&2
  if [[ "$ENGINE" == podman ]]; then
    echo "     Raise it: podman machine stop && podman machine set --memory 4096 && podman machine start" >&2
  else
    echo "     Raise it in Docker Desktop: Settings > Resources > Memory." >&2
  fi
  exit 1
fi

if [[ -z "${E2E_IMAGE:-}" ]]; then
  echo "INFO building $IMAGE from this checkout with $JOBS compile job(s) (the first build takes a while)"
  ignore=(--ignorefile "$HERE/Containerfile.dockerignore")
  [[ "$ENGINE" == docker ]] && ignore=()
  DOCKER_BUILDKIT=1 "$ENGINE" build ${ignore[@]+"${ignore[@]}"} \
    --build-arg BUILD_JOBS="$JOBS" \
    -f "$HERE/Containerfile" -t "$IMAGE" "$ROOT"
fi

NAME="switchboard-e2e-$$"
# The container is removed when it exits; keep its logs on this machine. After a
# pass only the request log is left there.
LOGS="$(mktemp -d "${TMPDIR:-/tmp}/switchboard-e2e.XXXXXX")"
tty=()
[[ "$KEEP" -eq 1 && -t 0 ]] && tty=(-it)
status=0
"$ENGINE" run --rm --name "$NAME" ${tty[@]+"${tty[@]}"} --privileged \
  -v "$VOLUME:/var/lib/containers" -v "$LOGS:/logs" -e E2E_LOGS=/logs -e E2E_HOST_LOGS="$LOGS" \
  -e KEEP="$KEEP" -e EXEC_PREFIX="$ENGINE exec $NAME" \
  -e E2E_EXAMPLE="$EXAMPLE" -e ANTHROPIC_API_KEY \
  ${E2E_SANDBOX_IMAGE:+-e E2E_SANDBOX_IMAGE="$E2E_SANDBOX_IMAGE"} \
  "$IMAGE" || status=$?
exit "$status"
