#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Pushes the switchboard image to GitHub's container registry, so others can
# run the examples and agents without building it. Run with --help for options.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
IMAGE=localhost/switchboard-e2e:latest
NAME=switchboard-e2e
OWNER=""
TAG=latest
BUILD=0

usage() {
  cat <<EOF
usage: $0 [--owner NAME] [--tag TAG] [--build]

Pushes $IMAGE to ghcr.io/OWNER/$NAME:TAG and to a tag named
after the commit the image was built from.

  --owner NAME  GitHub user or organization (default: the gh CLI's login).
  --tag TAG     Tag to push besides the commit's (default: latest).
  --build       Build the image from this checkout first, even if it exists.

Signing in uses GHCR_TOKEN if set, else the gh CLI's token. Either needs the
write:packages scope; the script asks gh to add it if missing. The package
starts private: make it public in its settings on GitHub to share it.
EOF
}

while (($#)); do
  case "$1" in
    --owner) OWNER="${2:?--owner needs a name}"; shift ;;
    --tag) TAG="${2:?--tag needs a tag}"; shift ;;
    --build) BUILD=1 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

# This publishes the image built here, whatever E2E_IMAGE names.
unset E2E_IMAGE
# shellcheck source=engine.sh
source "$HERE/engine.sh"
if [[ "$BUILD" == 1 ]]; then prepare_image always; else prepare_image missing; fi

if [[ -n "${GHCR_TOKEN:-}" ]]; then
  token="$GHCR_TOKEN"
  [[ -n "$OWNER" ]] || { echo "FAIL --owner is required with GHCR_TOKEN" >&2; exit 2; }
else
  command -v gh >/dev/null || { echo "FAIL set GHCR_TOKEN or install the gh CLI" >&2; exit 2; }
  gh auth status >/dev/null 2>&1 || { echo "FAIL sign in first: gh auth login" >&2; exit 2; }
  if ! gh auth status 2>&1 | grep -q "write:packages"; then
    echo "INFO adding the write:packages scope to the gh CLI's token; follow its prompt"
    gh auth refresh --hostname github.com --scopes write:packages
  fi
  token="$(gh auth token)"
  [[ -n "$OWNER" ]] || OWNER="$(gh api user --jq .login)"
fi
# Registry names are lowercase.
OWNER="$(tr '[:upper:]' '[:lower:]' <<<"$OWNER")"
TARGET="ghcr.io/$OWNER/$NAME"
COMMIT="$("$ENGINE" image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$IMAGE")"
[[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] ||
  { echo "FAIL $IMAGE was not built from a clean commit (${COMMIT:-no commit recorded}); commit your changes and use --build" >&2; exit 1; }
COMMIT="${COMMIT:0:12}"

echo "INFO signing in to ghcr.io as $OWNER"
# Do not leave the token in the engine's saved sign-ins.
trap '"$ENGINE" logout ghcr.io >/dev/null 2>&1 || true' EXIT
"$ENGINE" login ghcr.io --username "$OWNER" --password-stdin <<<"$token" >/dev/null

for tag in "$TAG" "$COMMIT"; do
  echo "INFO pushing $TARGET:$tag"
  "$ENGINE" tag "$IMAGE" "$TARGET:$tag"
  "$ENGINE" push "$TARGET:$tag"
done

arch="$("$ENGINE" image inspect --format '{{.Architecture}}' "$IMAGE")"
cat <<EOF
PASS pushed $TARGET:$TAG and :$COMMIT ($arch only)

The package starts private. To share it, open the package on GitHub (under
Packages on the owner's page), choose Package settings, and change its
visibility to public. An organization must first allow public packages in its
own settings. Others then run, from a checkout:
  E2E_IMAGE=$TARGET:$TAG e2e/switchboard/agents/codex.sh ~/.codex "\$PWD"
EOF
