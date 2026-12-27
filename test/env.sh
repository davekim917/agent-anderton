#!/usr/bin/env bash
# Sourced first by every suite here: drops what the caller's session would otherwise hand to the scripts under test, so
# none of them acts on the caller's git repository, event command, terminal or role. A suite sets its own after it.
# shellcheck disable=SC2046 # one variable name per word
unset $(git rev-parse --local-env-vars) "${!ANDERTON_@}" "${!HERDR_@}" "${!TMUX@}" "${!ANTIGRAVITY_@}" \
  CLAUDE_PID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID
# Every look of a watch lists the background sessions afresh, since a suite changes them between looks.
export ANDERTON_AGENTS_MAX_AGE=0
