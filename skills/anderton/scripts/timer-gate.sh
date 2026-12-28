#!/usr/bin/env bash
# The plugin's PreToolUse hook on CronCreate. In a session that holds an Anderton role whose claim has a --probe,
# refuses CronCreate so the role stays asleep until watch.sh wakes it instead of burning tokens on self-polling LLM
# sweeps. Sessions holding no Anderton role, or holding a role with no --probe, pass untouched.
# A habit guard, not a security boundary: it fails open. When the session cannot be identified as a probed Anderton,
# on unreadable input, or on any failure, it exits 0 and prints nothing. Its only verdict is exit 2 (reason on stderr),
# and it never prints a hook verdict JSON.
# Portable to macOS's bash 3.2 and BSD userland.

input=$(cat)

main() {
  local cwd claim
  cwd=$(printf '%s' "$input" | jq -r '.cwd // "" | tostring' 2>/dev/null) || exit 0

  # shellcheck source=SCRIPTDIR/session-lib.sh
  . "$(dirname "$0")/session-lib.sh" || exit 0
  [ "$(invoking_provider)" = claude ] && [ -n "${CLAUDE_PID:-}" ] || exit 0
  [ -z "$cwd" ] || cd "$cwd" 2>/dev/null || true
  claim=$(caller_claim "$(invoking_root)")
  [ -n "$claim" ] || exit 0
  jq -e '(.probe.command // "") != ""' "$claim" >/dev/null 2>&1 || exit 0
  {
    echo "Not started: this Anderton role ($(claim_name "$claim")) already has a --probe, so watch.sh wakes you"
    echo "automatically when new items arrive. Do not arm a self-polling CronCreate timer; add any missing source to"
    echo "the zero-token shell probe instead."
  } >&2
  exit 10
}

(main)
[ $? -eq 10 ] && exit 2
exit 0
