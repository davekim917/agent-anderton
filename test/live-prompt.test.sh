#!/usr/bin/env bash
# shellcheck disable=SC2016 # check runs its eval strings later, so they must not expand here
# Drives prompt.sh against real Claude Code sessions blocked on real prompts, each in a pane of a private tmux server,
# and answers them. Not part of CI: it needs a logged-in claude and tmux, and spends a little usage. Run it by hand
# before changing prompt.sh. PROMPT_SH picks the script under test, so a check can be removed from a copy to see this
# suite fail. LIVE_DUMP=<file> appends prompt.sh's output and every pane's screen to that file at each failed check.
#   bash test/live-prompt.test.sh
# Its sessions load no user settings, so none of the user's hooks or plugins runs: a notification hook there would
# tell the user's phone about every prompt this raises. Each session's debug log proves it, and the tmux server, its
# sessions and its files go when the suite ends, however it ends.
# Bash 3.2 and BSD userland, like the scripts it drives.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
scripts="$here/../skills/anderton/scripts"
prompt_sh="${PROMPT_SH:-$scripts/prompt.sh}"
for tool in claude tmux jq git; do command -v "$tool" >/dev/null 2>&1 || { echo "needs $tool"; exit 1; }; done

work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-live.XXXXXX")
work=$(cd "$work" && pwd -P)
export ANDERTON_HANDOFF_DIR="$work/handoff"
sock="anderton-live-$$"
home="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
holder_record="" sub_record="" herdr_tabs=""
# The adopted session's name is this run's own, so a worker record a killed run left never collides with it.
sub="live-sub-$$"
cleanup() {
  tmux -L "$sock" kill-server 2>/dev/null || true
  if [ -n "$holder_record" ]; then rm -f "$holder_record"; fi
  if [ -n "$sub_record" ]; then rm -f "$sub_record"; fi
  for tab in $herdr_tabs; do herdr tab close "$tab" >/dev/null 2>&1 || true; done
  # A session still exiting can write its debug log a moment after its server is gone.
  rm -rf "$work" 2>/dev/null || { sleep 2; rm -rf "$work"; }
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
# No user settings: no user hooks, no plugins. --settings still applies, so a test's own hook still runs.
isolated=(--setting-sources "project,local")
mkdir -p "$work/debug"

repo="$work/repo"
git init -q "$repo"
git -C "$repo" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m init
# A hook that asks is how a session with permissions bypassed still blocks on a person.
cat > "$work/hook.sh" <<'HOOK'
#!/usr/bin/env bash
echo '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"live test"}}'
HOOK
chmod +x "$work/hook.sh"
jq -n '{permissions: {ask: ["Bash(*rule-marker*)", "Bash(*node_modules/.bin/vitest*)"]}}' > "$work/ask-settings.json"
jq -n --arg c "$work/hook.sh" '{hooks: {PreToolUse: [{matcher: "Bash", hooks: [{type: "command", command: $c}]}]}}' > "$work/hook-settings.json"

failures=0
check() { # check <description> <command...>
  local what=$1
  shift
  if "$@"; then
    echo "ok   $what"
  else
    echo "FAIL $what"
    failures=$((failures + 1))
    if [ -n "${LIVE_DUMP:-}" ]; then
      { echo "=== FAIL $what"; echo "--- prompt.sh:"; printf '%s\n' "${out:-}"
        for w in $(t list-windows -t live -F '#{window_name}' 2>/dev/null); do echo "--- screen $w:"; t capture-pane -p -t "live:$w"; done
      } >> "$LIVE_DUMP" 2>&1 || true
    fi
    if [ -n "${LIVE_FAIL_FAST:-}" ]; then exit 1; fi
  fi
}
# The server's environment reaches panes, and $TMUX reaches prompt.sh, so nothing here touches the user's own tmux.
t() { tmux -L "$sock" "$@"; }

start_session() { # start_session <name> [mode] [claude args...]: a real interactive session in a new window, ready for input
  local name=$1 mode=${2:-default} trusted="" reg
  shift 2 || shift
  t new-window -d -n "$name" -c "$repo" "claude -n $name ${isolated[*]} --debug-file $work/debug/$name.log --permission-mode $mode --model haiku $*"
  for _ in $(seq 1 60); do
    sleep 1
    pane_text=$(t capture-pane -p -t "live:$name" 2>/dev/null || true)
    case $pane_text in
      *"Yes, I accept"*)
        t send-keys -t "live:$name" Down
        sleep 1
        t send-keys -t "live:$name" Enter
        ;;
      *"Yes, I trust"* | *"trust this folder"*)
        if [ -z "$trusted" ]; then
          t send-keys -t "live:$name" Down
          sleep 1
          t send-keys -t "live:$name" Enter
          trusted=1
        fi
        ;;
    esac
    reg=$(registry_of "$name")
    if [ -n "$reg" ] && [ "$(jq -r '.status // empty' "$reg")" = idle ]; then return 0; fi
  done
  echo "session $name never became ready"
  exit 1
}

registry_of() { # registry_of <name>: prints the path of the live session's registry entry
  local f
  for f in "$home"/sessions/*.json; do
    if [ "$(jq -r '.name // empty' "$f" 2>/dev/null)" = "$1" ] && [ "$(jq -r '.cwd // empty' "$f" 2>/dev/null)" = "$repo" ]; then
      printf '%s\n' "$f"
      return
    fi
  done
}

wait_blocked() { # wait_blocked <name>: until its registry says it waits on a permission prompt
  local f
  for _ in $(seq 1 90); do
    f=$(registry_of "$1")
    if [ -n "$f" ] && [ "$(jq -r '.waitingFor // empty' "$f")" = "permission prompt" ]; then return 0; fi
    sleep 1
  done
  echo "session $1 never blocked on a prompt"
  exit 1
}

wait_idle() { # wait_idle <name>: until its registry says its turn ended
  local f
  for _ in $(seq 1 90); do
    f=$(registry_of "$1")
    if [ -n "$f" ] && [ "$(jq -r '.status // empty' "$f")" = idle ]; then return 0; fi
    sleep 1
  done
  echo "session $1 never went idle"
  exit 1
}

ask_for() { # ask_for <name> <command>: makes the session run <command>, which stops at a permission prompt
  t send-keys -t "live:$1" -l "Use the Bash tool to run exactly this command and nothing else, with no commentary: $2"
  sleep 1
  t send-keys -t "live:$1" Enter
  wait_blocked "$1"
}

answer() { # answer [args...]: runs prompt.sh as the holder; sets $out and $status
  set +e
  out=$(cd "$repo" && env TMUX="$tmux_env" CLAUDE_PID="$lead_pid" CLAUDE_CODE_SESSION_ID="$lead_sid" "$prompt_sh" "$@" 2>&1)
  status=$?
  set -e
}
as_session() { # as_session <name> [args...]: runs prompt.sh as that session; sets $out and $status
  local reg
  reg=$(registry_of "$1")
  shift
  set +e
  out=$(cd "$repo" && env TMUX="$tmux_env" CLAUDE_PID="$(jq -r .pid "$reg")" CLAUDE_CODE_SESSION_ID="$(jq -r .sessionId "$reg")" "$prompt_sh" "$@" 2>&1)
  status=$?
  set -e
}
contains() { case $out in *"$1"*) return 0 ;; *) return 1 ;; esac; }
fingerprint_of() { printf '%s\n' "$out" | sed -n 's/^Fingerprint: //p'; }
screen_of() { t capture-pane -p -t "live:$1"; }
ran() { # ran <marker>: the blocked command ran, which only an allowed prompt can do
  for _ in 1 2 3 4 5 6 7 8; do
    if [ -e "$repo/$1" ]; then return 0; fi
    sleep 1
  done
  return 1
}
never_ran() { sleep 3; [ ! -e "$repo/$1" ]; }
# True when the session runs its commands through Claude Code's REPL tool. Its transcript then holds the script, not
# the Bash call the dialog asks about, so no transcript proves a tall dialog's hidden lines.
repl_mode() {
  local sid
  sid=$(jq -r .sessionId "$(registry_of "$1")")
  cat "$home"/projects/*/"$sid".jsonl 2>/dev/null | jq -e -s 'any(.[]; .type == "repl-mode" and .replMode == true)' >/dev/null
}
read_tall() { # read_tall <name>: reads a tall dialog; false, after checking the refusal, when no transcript can prove it
  tall_name=$1
  answer "$tall_name"
  if repl_mode "$tall_name"; then
    check "$tall_name: a tall dialog a REPL session raised is refused, with nothing pressed" \
      eval '[ "$status" -eq 3 ] && contains "does not show the full command" && still_blocked "$tall_name"'
    echo "skip $tall_name: its commands run through the REPL tool, so its tall dialog cannot be read in full"
    return 1
  fi
}
still_blocked() { [ "$(jq -r '.waitingFor // empty' "$(registry_of "$1")")" = "permission prompt" ]; }
not_widened() { ! grep -qs "touch" "$repo/.claude/settings.local.json"; }
ask_sub_agent() { # ask_sub_agent <name> <command>: the session's sub-agent runs <command>, which stops at a prompt
  t send-keys -t "live:$1" -l "Use the Agent tool once, with subagent_type general-purpose. Tell it to run exactly this Bash command and nothing else, with no commentary: $2"
  sleep 1
  t send-keys -t "live:$1" Enter
  wait_blocked "$1"
  sleep 2
}

# The repository and the role's file exist before the server, so the server's own watchdog can remove them.
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
holder_record=$(. "$scripts/session-lib.sh"; holder_path "$(project_root "$repo")")
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
sub_record=$(. "$scripts/session-lib.sh"; printf '%s/workers/%s.json' "$holders" "$sub")
# A window keeps the server alive while this suite runs, and ends it, with every session in it, once the suite is gone,
# even when it was killed too hard to run its own cleanup.
t -f /dev/null new-session -d -s live -n idle -x 130 -y 50 \
  "while kill -0 $$ 2>/dev/null; do sleep 2; done; rm -f $(printf '%q' "$holder_record") $(printf '%q' "$sub_record"); rm -rf $(printf '%q' "$work"); tmux -L $sock kill-server"
tmux_env="$(t display-message -p -t live '#{socket_path},#{pid},0')"

start_session live-lead
lead_reg=$(registry_of live-lead)
lead_pid=$(jq -r .pid "$lead_reg")
lead_sid=$(jq -r .sessionId "$lead_reg")
(cd "$repo" && env CLAUDE_PID="$lead_pid" CLAUDE_CODE_SESSION_ID="$lead_sid" "$scripts/claim.sh" >/dev/null)

start_session live-a
start_session live-b

# The repository's Anderton answers for a session no Anderton started or adopted. One session blocks on the prompt every
# refusal below reads, so no refusal needs a prompt of its own.
ask_for live-a 'touch marker-yes'
answer live-a
fp=$(fingerprint_of)
check "reading names the session" contains "Session: live-a"
check "  and shows the prompt's exact text" contains "touch marker-yes"
check "  and matches what the pane shows" eval 'screen_of live-a | grep -qF "touch marker-yes"'
check "  and gives a fingerprint" [ -n "$fp" ]
check "  and answers nothing" never_ran marker-yes
check "the dialog offers an option wider than this call" eval 'screen_of live-a | grep -Eq "don.t ask again|always allow"'

# Scope: only the Anderton that answers for the session answers, and only the pane that session runs in is touched.
as_session live-b live-a yes "$fp"
check "a session holding no role is refused" eval '[ "$status" -eq 3 ]'
check "  and its yes does not run the command" never_ran marker-yes
answer live-b yes "$fp"
check "a session that isn't blocked is refused" eval '[ "$status" -eq 3 ] && contains "not blocked"'
check "  and a fingerprint from another session answers nothing" never_ran marker-yes

# Which key: a cursor moved onto "don't ask again" can be read, never pressed.
t send-keys -t live:live-a Down
sleep 1
check "the cursor has moved to the wider option" eval 'screen_of live-a | grep -q "❯ 2\."'
answer live-a
moved_fp=$(fingerprint_of)
check "a prompt with the cursor off '1. Yes' can be read" eval '[ "$status" -eq 0 ] && contains "❯ 2." && contains "Only no"'
answer live-a yes "$moved_fp"
check "  and yes to it is refused" eval '[ "$status" -eq 3 ] && contains "not on a plain"'
check "  and nothing ran" never_ran marker-yes
check "  and no permission was widened" not_widened
t send-keys -t live:live-a Up
sleep 1

# Right before the press: a fingerprint that isn't this prompt's is refused.
answer live-a yes 0000000000000000000000000000000000000000000000000000000000000000
check "a fingerprint that doesn't match is refused" eval '[ "$status" -eq 3 ] && contains "changed since it was read"'
check "  and nothing ran" never_ran marker-yes

# The press itself: a key that never reaches the pane must not read as answered.
mkdir -p "$work/nokeys"
cat > "$work/nokeys/tmux" <<EOF
#!/usr/bin/env bash
if [ "\$1" = send-keys ]; then exit 0; fi
exec "$(command -v tmux)" "\$@"
EOF
chmod +x "$work/nokeys/tmux"
real_path=$PATH
PATH="$work/nokeys:$PATH"
answer live-a yes "$fp"
PATH=$real_path
check "a press that doesn't land exits 4, with the prompt still open" eval '[ "$status" -eq 4 ] && screen_of live-a | grep -qF "Do you want to proceed"'

answer live-a yes "$fp"
check "yes answers the prompt" eval '[ "$status" -eq 0 ] && contains "Answered yes"'
check "  and the command ran" ran marker-yes
check "  and the dialog has gone" eval '! screen_of live-a | grep -qF "Do you want to proceed"'
check "  and the answer allowed that one call" not_widened
answer live-a yes "$fp"
check "the same answer can't be replayed" eval '[ "$status" -eq 3 ]'

# An identical second prompt is a new prompt: the first one's fingerprint must not answer it.
ask_for live-a 'touch marker-yes'
answer live-a
fp_second=$(fingerprint_of)
check "an identical later prompt reads a new fingerprint" eval '[ -n "$fp_second" ] && [ "$fp_second" != "$fp" ]'
rm -f "$repo/marker-yes"
answer live-a yes "$fp"
check "  and the old one is refused" eval '[ "$status" -eq 3 ]'
check "  and nothing ran" never_ran marker-yes
answer live-a no "$fp_second"
check "no answers the prompt" eval '[ "$status" -eq 0 ] && contains "Answered no"'
check "  and the command did not run" never_ran marker-yes

# Two blocked sessions: an answer lands only in the session it names.
ask_for live-a 'touch marker-a'
ask_for live-b 'touch marker-b'
answer live-b
check "the second pane's prompt reads its own text" eval 'contains "touch marker-b" && ! contains "touch marker-a"'
answer live-b yes "$(fingerprint_of)"
check "yes in one of two blocked sessions runs that session's command" ran marker-b
check "  and not the other's" never_ran marker-a
check "  whose prompt stays open" eval 'screen_of live-a | grep -qF "touch marker-a"'
answer live-a
answer live-a no "$(fingerprint_of)"
check "  until it is answered no" eval '[ "$status" -eq 0 ] && ! screen_of live-a | grep -qF "Do you want to proceed"'

# The real case: a worker's sub-agent asks through the worker's screen. The worker here is one the Anderton adopted.
start_session "$sub"
(cd "$repo" && env CLAUDE_PID="$lead_pid" CLAUDE_CODE_SESSION_ID="$lead_sid" "$scripts/adopt.sh" "$sub" >/dev/null)
ask_sub_agent "$sub" 'touch sub-short'
answer "$sub"
check "a sub-agent's prompt reads" eval '[ "$status" -eq 0 ] && contains "touch sub-short" && [ -n "$(fingerprint_of)" ]'
answer "$sub" yes "$(fingerprint_of)"
check "  and yes answers it" eval '[ "$status" -eq 0 ] && contains "Answered yes"'
check "  and its command ran" ran sub-short
check "  allowing that one call" not_widened

# A dialog taller than its pane: its top is gone from the screen and from tmux's history, so the transcript supplies it.
t resize-window -t "live:$sub" -x 40 -y 16
sleep 1
wait_idle "$sub"
ask_sub_agent "$sub" "touch $(seq -f 'sub-marker-%02g' 1 30 | tr '\n' ' ')"
check "a sub-agent's tall dialog's first lines are off the screen" eval '! screen_of "$sub" | grep -qF "sub-marker-01"'
if read_tall "$sub"; then
  check "  and it reads in full" eval '[ "$status" -eq 0 ] && contains "sub-marker-01" && contains "sub-marker-30"'
  answer "$sub" yes "$(fingerprint_of)"
  check "  and yes runs the whole command" eval '[ "$status" -eq 0 ] && ran sub-marker-01 && ran sub-marker-30'
fi

start_session live-tall
t resize-window -t live:live-tall -x 40 -y 16
sleep 1
ask_for live-tall "touch $(seq -f 'tall-marker-%02g' 1 40 | tr '\n' ' ')"
check "a tall dialog's first lines are off the screen" eval '! screen_of live-tall | grep -qF "tall-marker-01"'
if read_tall live-tall; then
  check "it reads in full from the transcript" eval '[ "$status" -eq 0 ] && contains "tall-marker-01" && contains "tall-marker-40"'
  answer live-tall yes "$(fingerprint_of)"
  check "  and yes runs the whole command" eval '[ "$status" -eq 0 ] && ran tall-marker-01 && ran tall-marker-40'
fi

# A permission rule or a hook gives its reason between the command and the question.
start_session live-rule default --settings "$work/ask-settings.json"
t resize-window -t live:live-rule -x 40 -y 16
sleep 1
ask_for live-rule "touch $(seq -f 'rule-marker-%02g' 1 30 | tr '\n' ' ')"
if read_tall live-rule; then
  check "a tall dialog with a permission rule's reason reads in full" eval '[ "$status" -eq 0 ] && contains "rule-marker-01" && contains "rule-marker-30"'
  check "  and shows the reason" contains "Permission rule"
  answer live-rule no "$(fingerprint_of)"
  check "  and no refuses it" eval '[ "$status" -eq 0 ] && never_ran rule-marker-01'
fi

# Permissions bypassed: a prompt a hook raises is answered the same way.
start_session live-hook bypassPermissions --settings "$work/hook-settings.json"
ask_for live-hook 'touch hook-short'
answer live-hook
check "a prompt a hook raises in a bypassed session reads" eval '[ "$status" -eq 0 ] && contains "touch hook-short"'
answer live-hook yes "$(fingerprint_of)"
check "  and yes runs its command" eval '[ "$status" -eq 0 ] && ran hook-short'
wait_idle live-hook
t resize-window -t live:live-hook -x 40 -y 16
sleep 1
ask_for live-hook "touch $(seq -f 'hook-marker-%02g' 1 30 | tr '\n' ' ')"
if read_tall live-hook; then
  check "a tall dialog with a hook's reason reads in full" eval '[ "$status" -eq 0 ] && contains "hook-marker-01" && contains "hook-marker-30"'
  check "  and shows the reason" contains "live test"
  answer live-hook yes "$(fingerprint_of)"
  check "  and yes runs its command" eval '[ "$status" -eq 0 ] && ran hook-marker-01'
fi

# A real herdr tab, when this runs inside herdr.
# shellcheck disable=SC2031 # session-lib.sh sets it only for an agy watch's children, never in this shell
if [ -n "${HERDR_SOCKET_PATH:-}" ] && [ -n "${HERDR_WORKSPACE_ID:-}" ] && [ -z "${LIVE_TMUX_ONLY:-}" ]; then
  created=$(herdr tab create --workspace "$HERDR_WORKSPACE_ID" --cwd "$repo" --label live-h --no-focus)
  herdr_tabs=$(printf '%s' "$created" | jq -r '.result.tab.tab_id')
  herdr agent start live-h --kind claude --pane "$(printf '%s' "$created" | jq -r '.result.root_pane.pane_id')" \
    --timeout 120000 -- -n live-h "${isolated[@]}" --debug-file "$work/debug/live-h.log" --permission-mode default --model haiku >/dev/null
  herdr agent prompt live-h "Use the Bash tool to run exactly this command and nothing else, with no commentary: touch marker-herdr" >/dev/null
  wait_blocked live-h
  answer live-h
  check "herdr: reading shows the prompt" contains "touch marker-herdr"
  check "herdr: and answers nothing" never_ran marker-herdr
  answer live-h yes "$(fingerprint_of)"
  check "herdr: yes answers the prompt" [ "$status" -eq 0 ]
  check "herdr: and the command ran" ran marker-herdr
  created=$(herdr tab create --workspace "$HERDR_WORKSPACE_ID" --cwd "$repo" --label live-hr --no-focus)
  herdr_tabs="$herdr_tabs $(printf '%s' "$created" | jq -r '.result.tab.tab_id')"
  herdr agent start live-hr --kind claude --pane "$(printf '%s' "$created" | jq -r '.result.root_pane.pane_id')" \
    --timeout 120000 -- -n live-hr "${isolated[@]}" --debug-file "$work/debug/live-hr.log" --permission-mode default --model haiku --settings "$work/ask-settings.json" >/dev/null
  herdr agent prompt live-hr "Use the Bash tool once to run one single command: ./node_modules/.bin/vitest run followed by 90 test file arguments, tests/file-1.test.ts through tests/file-90.test.ts, one per line with backslash continuations, no loop and no commentary." >/dev/null
  wait_blocked live-hr
  sleep 2
  answer live-hr
  check "herdr: a tall vitest command stopped by a rule reads in full" eval '[ "$status" -eq 0 ] && contains "vitest run" && contains "tests/file-1.test.ts" && contains "tests/file-90.test.ts"'
  check "herdr: and shows the rule's reason" contains "Permission rule"
  answer live-hr no "$(fingerprint_of)"
  check "herdr: and no refuses it" [ "$status" -eq 0 ]
fi

# No session here ran the user's hooks. The test's own hook shows in its session's log, so the log records hooks.
check "the debug log records the hooks a session runs" grep -qF "$work/hook.sh" "$work/debug/live-hook.log"
out=$(grep -hE "termrover|herdr-agent-state|/plugins/(cache|marketplaces)/" "$work"/debug/*.log | cut -c1-240 | sort -u | head -n 20 || true)
check "no test session ran a hook from the user's settings or plugins" eval '[ -z "$out" ]'

[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "all live checks passed"
