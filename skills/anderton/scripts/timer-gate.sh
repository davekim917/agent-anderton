#!/usr/bin/env bash
# The plugin's PreToolUse hook on CronCreate. In a session that holds an Anderton role whose claim has a --probe,
# refuses recurring CronCreate schedules, self-polling/sweep one-shots, and chained self-rearming one-shots armed
# without a new human user turn. Genuine one-shot deadline reminders (recurring: false) remain permitted.
# Sessions holding no Anderton role, or holding a role with no --probe, pass untouched.
# A habit guard, not a security boundary: it fails open. Its only verdict is exit 2 (reason on stderr), and it
# never prints hook verdict JSON.
# Portable to macOS's bash 3.2 and BSD userland.

input=$(cat)

claude_last_human_turn() {
  local transcript=$1
  [ -n "$transcript" ] && [ -r "$transcript" ] || return 1
  python3 -B -c '
import json, sys
last = ""
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as f:
    for idx, line in enumerate(f, 1):
        line = line.strip()
        if not line:
            continue
        try:
            e = json.loads(line)
        except Exception:
            continue
        if e.get("type") != "user" or e.get("isMeta") is True:
            continue
        if (e.get("origin") or {}).get("kind") == "task-notification":
            continue
        msg = e.get("message") or {}
        content = msg.get("content")
        if isinstance(content, list):
            texts = [b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text"]
            text = "\n".join(texts).strip()
        elif isinstance(content, str):
            text = content.strip()
        else:
            text = ""
        if not text:
            continue
        if text.startswith(("<task-notification>", "<system-reminder>", "<local-command-")):
            continue
        last = str(e.get("uuid") or idx)
print(last)
' "$transcript" 2>/dev/null
}

main() {
  local cwd sid transcript recurring prompt claim marker turn_id
  IFS=$'\x1f' read -r cwd sid transcript recurring <<EOF
$(printf '%s' "$input" | jq -r '[
  (.cwd // "" | tostring),
  (.session_id // "" | tostring),
  (.transcript_path // "" | tostring),
  (if (.tool_input // {} | has("recurring")) and (.tool_input.recurring == false) then "false" else "true" end)
] | join("\u001f")' 2>/dev/null)
EOF
  prompt=$(printf '%s' "$input" | jq -r '(.tool_input.prompt // "" | tostring)' 2>/dev/null) || exit 0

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

  if printf '%s' "$prompt" | timer_prompt_is_polling; then
    {
      echo "Not started: this Anderton role ($(claim_name "$claim")) already has a --probe. Do not use a one-shot"
      echo "CronCreate timer to poll, sweep, monitor status, or re-arm itself; put that check in the zero-token shell"
      echo "probe instead. Genuine one-shot deadline reminders for the user remain permitted."
    } >&2
    exit 10
  fi

  turn_id=$(claude_last_human_turn "$transcript" || true)
  marker="claude:${sid:-unknown}:${turn_id:-no-transcript}"
  if ! oneshot_timer_check "$claim" "$marker"; then
    {
      echo "Not started: this Anderton role ($(claim_name "$claim")) already armed a one-shot timer on this user turn."
      echo "Chained self-rearming one-shot timers without a new human turn are forbidden on a probed role; put"
      echo "periodic checks in the zero-token shell probe instead."
    } >&2
    exit 10
  fi
}

(main)
[ $? -eq 10 ] && exit 2
exit 0
