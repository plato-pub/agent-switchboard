#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Runs Codex in an OpenShell sandbox with its approval prompts skipped. Every
# request it makes is decided by the rules in access.txt.
#
#   codex.sh [--access FILE] CONFIG_DIR WORK_DIR [-- CODEX_ARGS...]
#   codex.sh ~/.codex "$PWD"

AGENT=codex exec "$(dirname "${BASH_SOURCE[0]}")/run-agent.sh" "$@"
