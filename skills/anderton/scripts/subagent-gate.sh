#!/usr/bin/env bash
# The plugin's PreToolUse hook on Agent. In a session that holds an Anderton role, the repository's or a project's, it
# refuses a named sub-agent that runs in the background (a name, and run_in_background anything but false): the shape
# a long job takes when it hides inside the Anderton instead of running in a worker's tab the user can watch. Unnamed
# one-shots and the read-only built-in roles pass whatever their flags. Any other session is never judged.
# A habit guard, not a boundary: it fails open. When the session cannot be identified as an Anderton, on input it
# cannot read, or on any failure, it exits 0 and prints nothing. It blocks (exit 2, the reason on stderr) and never
# prints a decision, so it cannot approve anything. The body runs in a subshell that reports a block as 10, so a
# crash, which bash may report as 2, is read as allow. Its timeout is not its own to answer: Claude Code then refuses the
# call in a session that has run code, and lets it through in any other.

input=$(cat)

main() {
  local cwd claim
  # The shape is judged before anything is read about the session, so most calls cost one jq.
  cwd=$(printf '%s' "$input" | jq -r '
    (.tool_input // {}) as $t
    | select(($t.name | type) == "string" and ($t.name | test("\\S")) and $t.run_in_background != false
        and (["Explore", "web-fetch", "claude-code-guide"] | index($t.subagent_type) | not))
    | "retained:" + (.cwd // "" | tostring)' 2>/dev/null) || exit 0
  case $cwd in retained:*) cwd=${cwd#retained:} ;; *) exit 0 ;; esac

  # shellcheck source=SCRIPTDIR/session-lib.sh
  . "$(dirname "$0")/session-lib.sh" || exit 0
  # The session is the Claude Code process the hook's environment names: Claude Code sets CLAUDE_PID for a hook, and a
  # session id alone can name two processes, so a hook without it is not judged. The payload's directory stands in only
  # where that process's registry entry has none.
  [ "$(invoking_provider)" = claude ] && [ -n "${CLAUDE_PID:-}" ] || exit 0
  [ -z "$cwd" ] || cd "$cwd" 2>/dev/null || true
  claim=$(caller_claim "$(invoking_root)")
  [ -n "$claim" ] || exit 0
  {
    echo "Not started: this session is an Anderton, and a named sub-agent in the background runs inside it, where the"
    echo "user cannot watch or steer it. Work that owns a PR, builds, fixes or iterates goes to a worker in its own tab:"
    echo "  $anderton_scripts/spawn.sh --model <model> --effort <level> <name> <brief-file>"
    echo "In an Anderton this overrides any plugin's advice to keep a retained sub-agent as a task's owner: that owner is"
    echo "a spawn.sh worker. Quick one-shot helpers stay allowed: start one without a name, and it returns its result."
  } >&2
  exit 10
}

(main)
[ $? -eq 10 ] && exit 2
exit 0
