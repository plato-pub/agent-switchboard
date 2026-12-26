#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Runs Claude Code in an OpenShell sandbox with its permission prompts skipped.
# Every request it makes is decided by the rules in access.txt.
#
#   claude.sh [--access FILE] CONFIG_DIR WORK_DIR [-- CLAUDE_ARGS...]
#   claude.sh ~/.claude "$PWD"

AGENT=claude exec "$(dirname "${BASH_SOURCE[0]}")/run-agent.sh" "$@"
