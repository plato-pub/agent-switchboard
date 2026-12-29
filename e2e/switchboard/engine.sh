# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash

# Sourced by test.sh and agents/run-agent.sh: finds a running Docker or Podman
# and builds the switchboard image from this checkout. Set HERE (this folder),
# ROOT (the repository root), and IMAGE first.

# start_podman_machine: on macOS and Windows Podman runs in a VM. Start it if
# it is stopped, or create one with 4 GiB if there is none.
start_podman_machine() {
  local log machine
  command -v podman >/dev/null 2>&1 && [[ "$(uname -s)" != Linux ]] || return 1
  log="$(mktemp)"
  machine="$(podman machine inspect --format '{{.Name}}' 2>/dev/null)"
  if [[ -z "$machine" ]]; then
    echo "INFO creating a Podman machine with 4 GiB of memory; this downloads about 1 GB" >&2
    podman machine init --memory 4096 >"$log" 2>&1 || { tail -20 "$log" >&2; rm -f "$log"; return 1; }
    machine="$(podman machine inspect --format '{{.Name}}')"
  fi
  echo "INFO starting the Podman machine $machine" >&2
  podman machine start "$machine" >"$log" 2>&1 || { tail -20 "$log" >&2; rm -f "$log"; return 1; }
  rm -f "$log"
  podman info >/dev/null 2>&1
}

pick_engine() {
  local engine
  for engine in ${E2E_ENGINE:-docker podman}; do
    if command -v "$engine" >/dev/null 2>&1 && "$engine" info >/dev/null 2>&1; then
      echo "$engine"
      return
    fi
  done
  if [[ " ${E2E_ENGINE:-docker podman} " == *" podman "* ]] && start_podman_machine; then
    echo podman
    return
  fi
  cat >&2 <<EOF
FAIL no running container engine. Install and start one of:
  Docker Desktop (macOS, Windows with WSL2)  https://docs.docker.com/desktop/
  Docker Engine (Linux)                      https://docs.docker.com/engine/install/
  Podman                                     https://podman.io/docs/installation
EOF
  exit 1
}

# memory_gib: the engine's memory, or 0 if unknown. A VM set to 4 GiB reports a
# little less, so round to the nearest GiB.
memory_gib() {
  local format='{{.MemTotal}}'
  [[ "$ENGINE" == podman ]] && format='{{.Host.MemTotal}}'
  echo $(( ($("$ENGINE" info --format "$format" 2>/dev/null || echo 0) + 536870912) / 1073741824 ))
}

# raise_machine_memory: give the Podman machine (macOS, Windows) 4 GiB. It
# restarts the machine, so it refuses while containers run on it.
raise_machine_memory() {
  local machine running log
  [[ "$ENGINE" == podman ]] || return 1
  machine="$(podman machine inspect --format '{{.Name}}' 2>/dev/null)" || return 1
  running="$(podman ps --quiet | wc -l | tr -d ' ')"
  if [[ "$running" != 0 ]]; then
    echo "FAIL the Podman machine $machine needs 4 GiB of memory, and raising it restarts the" >&2
    echo "     machine, which would stop the $running container(s) running on it. Stop them, or run:" >&2
    echo "     podman machine stop $machine && podman machine set --memory 4096 $machine && podman machine start $machine" >&2
    exit 1
  fi
  echo "INFO raising the Podman machine $machine to 4 GiB of memory; it restarts"
  log="$(mktemp)"
  if ! { podman machine stop "$machine" && podman machine set --memory 4096 "$machine" &&
    podman machine start "$machine"; } >"$log" 2>&1; then
    echo "FAIL could not raise the Podman machine's memory:" >&2
    tail -20 "$log" >&2
    exit 1
  fi
  rm -f "$log"
}

# prepare_image always|missing: pick the engine, then build $IMAGE from this
# checkout always, or only when the engine does not have it. With E2E_IMAGE
# set, the engine pulls that image instead and nothing is built. Sets ENGINE.
prepare_image() {
  ENGINE="$(pick_engine)"
  echo "INFO using $ENGINE"
  if [[ -n "${E2E_IMAGE:-}" ]]; then
    [[ "$1" == missing ]] ||
      { echo "FAIL E2E_IMAGE is set, so nothing is built; unset it to build from this checkout" >&2; exit 1; }
    "$ENGINE" image inspect "$IMAGE" >/dev/null 2>&1 || "$ENGINE" pull "$IMAGE" ||
      { echo "FAIL cannot pull $IMAGE; unset E2E_IMAGE to build from this checkout" >&2; exit 1; }
    return 0
  fi
  if [[ "$1" == missing ]] && "$ENGINE" image inspect "$IMAGE" >/dev/null 2>&1; then
    return 0
  fi

  # Building needs 4 GiB, and each compile job can take 2-3 GiB: one job below
  # 8 GiB, else one per 4 GiB.
  local memory jobs
  memory="$(memory_gib)"
  if (( memory > 0 && memory < 4 )) && raise_machine_memory; then
    memory="$(memory_gib)"
  fi
  if (( memory > 0 && memory < 4 )); then
    echo "FAIL $ENGINE has ${memory} GiB of memory; building the image needs at least 4 GiB." >&2
    if [[ "$ENGINE" == podman ]]; then
      echo "     Give Podman at least 4 GiB of memory." >&2
    else
      echo "     Raise it in Docker Desktop: Settings > Resources > Memory." >&2
    fi
    exit 1
  fi
  jobs="${E2E_BUILD_JOBS:-$(( memory < 8 ? 1 : memory / 4 ))}"

  # The image records the commit it was built from, for publish.sh.
  local revision
  revision="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
  git -C "$ROOT" diff --quiet HEAD 2>/dev/null || revision+="-dirty"

  echo "INFO building $IMAGE from this checkout with $jobs compile job(s) (the first build takes a while)"
  local -a ignore=(--ignorefile "$HERE/Containerfile.dockerignore")
  # Docker reads Containerfile.dockerignore next to the Containerfile itself.
  [[ "$ENGINE" == docker ]] && ignore=()
  DOCKER_BUILDKIT=1 "$ENGINE" build ${ignore[@]+"${ignore[@]}"} \
    --build-arg BUILD_JOBS="$jobs" \
    --label "org.opencontainers.image.revision=$revision" \
    -f "$HERE/Containerfile" -t "$IMAGE" "$ROOT"
}

# require_shared DIR...: on macOS and Windows the engine runs in a VM that sees
# only some host folders. Fail, naming them, if it cannot mount any of DIR.
require_shared() {
  local dir missing=()
  for dir in "$@"; do
    "$ENGINE" run --rm -v "$dir:/probe:ro" --entrypoint true "$IMAGE" >/dev/null 2>&1 ||
      missing+=("$dir")
  done
  (( ${#missing[@]} == 0 )) && return
  echo "FAIL the $ENGINE VM cannot see these host folders:" >&2
  printf '       %s\n' "${missing[@]}" >&2
  if [[ "$ENGINE" == podman ]]; then
    cat >&2 <<'EOF'
     A Podman machine shares /Users, /private and /var/folders by default, and a
     shared folder can only be added when the machine is created. Move the folders
     under /Users, or recreate the machine sharing their volume (this deletes its
     images; podman save keeps one):
       podman machine rm -f
       podman machine init --memory 4096 -v /Users:/Users -v /private:/private \
         -v /var/folders:/var/folders -v "$HOME/.config/containers:/etc/containers" \
         -v /Volumes:/Volumes
       podman machine start
EOF
  else
    echo "     Add them under Docker Desktop > Settings > Resources > File sharing." >&2
  fi
  exit 1
}
