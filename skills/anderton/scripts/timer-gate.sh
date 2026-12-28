#!/usr/bin/env bash
# The plugin's PreToolUse hook on CronCreate. In a session that holds an Anderton role whose claim has a --probe,
# refuses recurring CronCreate schedules (recurring != false) unconditionally, and refuses one-shot CronCreate timers
# (recurring: false) on autonomous/timer/watch turns after Stop has ended the last human turn (or on a
# task-notification wake). One-shot deadline reminders during an active human turn remain permitted.
# Sessions holding no Anderton role, or holding a role with no --probe, pass untouched.
# A habit guard, not a security boundary: it fails open. Its only verdict is exit 2 (reason on stderr), and it
# never prints hook verdict JSON.
# Portable to macOS's bash 3.2 and BSD userland.

input=$(cat)

main() {
  local cwd sid transcript recurring claim marker turn_id="" last_kind=""
  IFS=$'\x1f' read -r cwd sid transcript recurring <<EOF
$(printf '%s' "$input" | jq -r '[
  (.cwd // "" | tostring),
  (.session_id // "" | tostring),
  (.transcript_path // "" | tostring),
  (if (.tool_input // {} | has("recurring")) and (.tool_input.recurring == false) then "false" else "true" end)
] | join("\u001f")' 2>/dev/null)
EOF

  # shellcheck source=SCRIPTDIR/session-lib.sh
  . "$(dirname "$0")/session-lib.sh" || exit 0
  [ "$(invoking_provider)" = claude ] && [ -n "${CLAUDE_PID:-}" ] || exit 0
  [ -z "$cwd" ] || cd "$cwd" 2>/dev/null || true
  claim=$(caller_claim "$(invoking_root)")
  [ -n "$claim" ] || exit 0
  jq -e '(.probe.command // "") != ""' "$claim" >/dev/null 2>&1 || exit 0

  if [ "$recurring" != false ]; then
    {
      echo "Not started: this Anderton role ($(claim_name "$claim")) already has a --probe, so watch.sh wakes you"
      echo "automatically when new items arrive. Recurring CronCreate timers are forbidden on a probed role; put any"
      echo "missing source in the zero-token shell probe instead (one-shot deadline reminders need recurring: false)."
    } >&2
    exit 10
  fi

  IFS=$'\x1f' read -r turn_id last_kind <<EOF
$(claude_turn_state "$transcript" || true)
EOF
  sid=${sid:-${CLAUDE_CODE_SESSION_ID:-}}
  if [ -z "$sid" ]; then sid=$(jq -r '.sessionId // empty' "$claim" 2>/dev/null || true); fi
  marker="claude:${sid:-unknown}:${turn_id:-no-transcript}"
  if [ "$last_kind" = auto ] || oneshot_timer_locked "$claim" "$marker"; then
    {
      echo "Not started: this Anderton role ($(claim_name "$claim")) already has a --probe. One-shot CronCreate"
      echo "timers are permitted only during an active human turn and are refused on autonomous, timer, or watch"
      echo "turns without a new human message; put periodic checks in the zero-token shell probe instead."
    } >&2
    exit 10
  fi
}

(main)
[ $? -eq 10 ] && exit 2
exit 0
