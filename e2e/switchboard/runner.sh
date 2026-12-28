#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Entry point of the e2e/switchboard/Containerfile image: runs checks.sh with
# the binaries built into the image, after setup.sh starts Podman.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=setup.sh
source "$HERE/setup.sh"
exec "$HERE/checks.sh"
