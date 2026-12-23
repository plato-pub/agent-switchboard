#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Installs what e2e/switchboard/test.sh --host needs, on macOS (Homebrew) or
# Debian/Ubuntu (apt). Safe to run again: each step skips what is present.
# Run with --help for options.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# The Docker and Podman compute drivers live in the ai-openshell/desktop
# repository. This commit is known to work with this checkout.
DESKTOP_REPO="https://github.com/ai-openshell/desktop"
DESKTOP_COMMIT="cf15f84a01a9e0c27f1c012411979d288980ab1a"
DESKTOP_DIR="$ROOT/.cache/desktop"
DRIVER="${E2E_DRIVER:-docker}"
CHECK=0

usage() {
  cat <<EOF
usage: $0 [--driver docker|podman] [--check]

  --driver   Container engine test.sh --host will use (default: \$E2E_DRIVER or docker).
  --check    Only report what is missing; install nothing.

Installs: system packages (z3, pkg-config, jq, openssl, git, uv, mise), Rust
(rustup), the tools pinned in mise.toml, Podman when --driver podman, the
compute driver from $DESKTOP_REPO, and the Linux openshell-sandbox binary.
Docker itself is not installed: install Docker Desktop or Docker Engine first.
EOF
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --driver) DRIVER="${2:?--driver needs a value}"; shift 2 ;;
    --check) CHECK=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
case "$DRIVER" in docker | podman) ;; *) echo "--driver must be docker or podman" >&2; exit 2 ;; esac

case "$(uname -m)" in
  x86_64 | amd64) ARCH=amd64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac
SANDBOX_BIN="$ROOT/deploy/docker/.build/prebuilt-binaries/$ARCH/openshell-sandbox"
DRIVER_BIN="openshell-driver-$DRIVER"

MISSING=0
have() { command -v "$1" >/dev/null 2>&1; }
info() { printf 'INFO %s\n' "$*"; }
# need <description> <test command...>: in --check mode report, otherwise
# return whether the step must run.
need() {
  local what="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    printf 'OK   %s\n' "$what"
    return 1
  fi
  if [[ "$CHECK" -eq 1 ]]; then
    printf 'MISS %s\n' "$what"
    MISSING=1
    return 1
  fi
  info "installing $what"
}

# 1. System packages.
if [[ "$(uname -s)" == Darwin ]]; then
  have brew || { echo "Homebrew is required: https://brew.sh" >&2; exit 1; }
  if need z3 brew list --formula z3; then brew install z3; fi
  commands=(pkg-config jq git uv mise)
  [[ "$DRIVER" == podman ]] && commands+=(podman)
  for command in "${commands[@]}"; do
    if need "$command" have "$command"; then brew install "$command"; fi
  done
  # The gateway JWT keys are ed25519, which macOS's LibreSSL cannot make.
  if need "openssl with ed25519" openssl genpkey -algorithm ed25519; then
    brew install openssl
    echo "NOTE put Homebrew's openssl first on PATH: export PATH=\"$(brew --prefix openssl)/bin:\$PATH\""
  fi
  # Let the linker find Homebrew's z3.
  export LIBRARY_PATH="$(brew --prefix)/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
elif have apt-get; then
  packages=(build-essential pkg-config libz3-dev jq openssl git curl ca-certificates)
  # Debian/Ubuntu's OpenSSL 3 makes ed25519 keys.
  [[ "$DRIVER" == podman ]] && packages+=(podman)
  absent=()
  for package in "${packages[@]}"; do
    if need "$package" dpkg -s "$package"; then absent+=("$package"); fi
  done
  if [[ "${#absent[@]}" -gt 0 ]]; then
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends "${absent[@]}"
  fi
  if need uv have uv; then curl -LsSf https://astral.sh/uv/install.sh | sh; fi
  if need mise have mise; then curl -fsSL https://mise.run | sh; fi
  export PATH="$HOME/.local/bin:$PATH"
else
  echo "unsupported system: use macOS with Homebrew, or Debian/Ubuntu" >&2
  exit 1
fi

# 2. Rust. rust-toolchain.toml selects the version.
export PATH="$HOME/.cargo/bin:$PATH"
if need "rustup" have rustup; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain none
fi

# 3. Tools pinned in mise.toml: protoc, zig, cargo-zigbuild, sccache, and others.
cd "$ROOT"
mise_ready() { [[ -z "$(mise ls --current --missing 2>/dev/null)" ]] && mise which protoc; }
if need "mise tools from mise.toml" mise_ready; then
  mise trust "$ROOT"
  mise install --locked
fi

# 4. The container engine.
if [[ "$DRIVER" == docker ]]; then
  if ! docker info >/dev/null 2>&1; then
    echo "MISS a running Docker: install Docker Desktop or Docker Engine and start it" >&2
    MISSING=1
  else
    echo "OK   docker is running"
  fi
elif [[ "$(uname -s)" == Darwin ]]; then
  if need "a running podman machine" podman info; then
    # test.sh needs at least 4 GiB to build its image.
    podman machine list --format '{{.Name}}' | grep -q . || podman machine init --memory 4096
    podman machine start
  fi
fi

# 5. The compute driver, built from ai-openshell/desktop and placed next to the
#    gateway binary, where the gateway looks for it.
TARGET="$ROOT/target/debug"
if need "$DRIVER_BIN" test -x "$TARGET/$DRIVER_BIN"; then
  if [[ ! -d "$DESKTOP_DIR/.git" ]]; then
    git clone "$DESKTOP_REPO" "$DESKTOP_DIR"
  fi
  git -C "$DESKTOP_DIR" fetch --quiet origin "$DESKTOP_COMMIT"
  git -C "$DESKTOP_DIR" checkout --quiet "$DESKTOP_COMMIT"
  # Build with the Rust version desktop's rust-toolchain.toml pins, which
  # rustup reads from the current directory. mise sets RUSTUP_TOOLCHAIN to
  # this repository's version, so leave it out.
  (
    cd "$DESKTOP_DIR"
    PROTOC="$(mise which protoc 2>/dev/null || command -v protoc || true)"
    env -u RUSTUP_TOOLCHAIN ${PROTOC:+PROTOC="$PROTOC"} cargo build -p "$DRIVER_BIN"
  )
  mkdir -p "$TARGET"
  ln -sf "$DESKTOP_DIR/target/debug/$DRIVER_BIN" "$TARGET/$DRIVER_BIN"
fi

# 6. The Linux openshell-sandbox binary the driver mounts into sandboxes.
if need "Linux openshell-sandbox binary" test -x "$SANDBOX_BIN"; then
  PREBUILT_ARCH="$ARCH" mise exec -- tasks/scripts/stage-prebuilt-binaries.sh sandbox
fi

if [[ "$MISSING" -ne 0 ]]; then
  echo "Some prerequisites are missing; see MISS above."
  exit 1
fi
cat <<EOF

Ready. Run the example with:
  E2E_DRIVER=$DRIVER e2e/switchboard/test.sh --host
EOF
