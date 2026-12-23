#!/usr/bin/env bash
# Sourced first by every suite here: drops what the caller's session would otherwise hand to the scripts under test, so
# none of them acts on the caller's git repository, event command, terminal or role. A suite sets its own after it.
unset "${!GIT_@}" "${!ANDERTON_@}" "${!HERDR_@}" "${!TMUX@}" "${!ANTIGRAVITY_@}" CLAUDE_PID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID
