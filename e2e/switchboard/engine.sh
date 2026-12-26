# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash

# Sourced by test.sh and agents/run-agent.sh: finds a running Docker or Podman
# and builds the switchboard image from this checkout. Set HERE (this folder),
# ROOT (the repository root), and IMAGE first.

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

memory_bytes() {
  if [[ "$ENGINE" == podman ]]; then
    podman info --format '{{.Host.MemTotal}}'
  else
    docker info --format '{{.MemTotal}}'
  fi
}

# prepare_image always|missing: pick the engine, then build $IMAGE from this
# checkout always, or only when the engine does not have it. E2E_IMAGE skips
# the build. Sets ENGINE.
prepare_image() {
  ENGINE="$(pick_engine)"
  echo "INFO using $ENGINE"
  [[ -z "${E2E_IMAGE:-}" ]] || return 0
  if [[ "$1" == missing ]] && "$ENGINE" image inspect "$IMAGE" >/dev/null 2>&1; then
    return 0
  fi

  # Each compile job can take 2-3 GiB: one job below 8 GiB, else one per 4 GiB.
  # A VM set to 4 GiB reports a little less, so round to the nearest GiB.
  local memory_gib jobs
  memory_gib=$(( ($(memory_bytes 2>/dev/null || echo 0) + 536870912) / 1073741824 ))
  jobs="${E2E_BUILD_JOBS:-$(( memory_gib < 8 ? 1 : memory_gib / 4 ))}"
  if (( memory_gib > 0 && memory_gib < 4 )); then
    echo "FAIL $ENGINE has ${memory_gib} GiB of memory; building the image needs at least 4 GiB." >&2
    if [[ "$ENGINE" == podman ]]; then
      echo "     Raise it: podman machine stop && podman machine set --memory 4096 && podman machine start" >&2
    else
      echo "     Raise it in Docker Desktop: Settings > Resources > Memory." >&2
    fi
    exit 1
  fi

  echo "INFO building $IMAGE from this checkout with $jobs compile job(s) (the first build takes a while)"
  local -a ignore=(--ignorefile "$HERE/Containerfile.dockerignore")
  # Docker reads Containerfile.dockerignore next to the Containerfile itself.
  [[ "$ENGINE" == docker ]] && ignore=()
  DOCKER_BUILDKIT=1 "$ENGINE" build ${ignore[@]+"${ignore[@]}"} \
    --build-arg BUILD_JOBS="$jobs" \
    -f "$HERE/Containerfile" -t "$IMAGE" "$ROOT"
}
