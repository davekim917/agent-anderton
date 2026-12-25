#!/usr/bin/env bash
# shellcheck disable=SC2016 # check runs its eval strings later, so they must not expand here
# shellcheck disable=SC2031 # session-lib.sh is sourced in a subshell only to compute a path; nothing it sets is read here
# Drives permission-relay.sh and prompt.sh against real Claude Code sessions blocked on real prompts, each in a pane of a
# private tmux server: the sessions' PermissionRequest hook hands each request over, and prompt.sh answers it.
# Not part of CI: it needs a logged-in claude and tmux, and spends a little usage. Run it by hand before changing
# either script. One request is held for LIVE_HOLD seconds (720) before it is answered, past the 10 minutes a hook gets by
# default, so the suite takes about that long. LIVE_DUMP=<file> appends prompt.sh's output and every pane's screen to that file at each failed check.
#   bash test/live-prompt.test.sh
# Its sessions load no user settings, so none of the user's hooks or plugins runs: a notification hook there would tell
# the user's phone about every prompt this raises. Each session's debug log proves it, and the tmux server, its sessions
# and its files go when the suite ends, however it ends. The Anderton is a plain process registered as a session, since
# prompt.sh takes its caller from the process tree and a model in the middle would only add noise.
# Bash 3.2 and BSD userland, like the scripts it drives.
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

here="$(cd "$(dirname "$0")" && pwd)"
scripts="$here/../skills/anderton/scripts"
for tool in claude tmux jq git; do command -v "$tool" >/dev/null 2>&1 || { echo "needs $tool"; exit 1; }; done

work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-live.XXXXXX")
work=$(cd "$work" && pwd -P)
export ANDERTON_HANDOFF_DIR="$work/handoff"
sock="anderton-live-$$"
home="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
holder_record="" lead_reg="" lead_pid="" workers=""
cleanup() {
  tmux -L "$sock" kill-server 2>/dev/null || true
  if [ -n "$lead_pid" ]; then kill "$lead_pid" 2>/dev/null || true; fi
  rm -f "$holder_record" "$lead_reg" "$workers"
  # A session still exiting can write its debug log a moment after its server is gone.
  rm -rf "$work" 2>/dev/null || { sleep 2; rm -rf "$work"; }
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
# No user settings: no user hooks, no plugins. --settings still applies, so the relay hook under test still runs.
isolated=(--setting-sources "project,local")
mkdir -p "$work/debug"

repo="$work/repo"
git init -q "$repo"
git -C "$repo" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m init
jq --arg c "$scripts/permission-relay.sh" '{hooks: {PermissionRequest: [{hooks: [.hooks.PermissionRequest[0].hooks[0] | .command = $c]}]}}' \
  "$here/../hooks/hooks.json" > "$work/relay-settings.json"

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
# The server's environment reaches panes, so nothing here touches the user's own tmux.
t() { tmux -L "$sock" "$@"; }
contains() { case $out in *"$1"*) return 0 ;; *) return 1 ;; esac; }
registry_of() { # registry_of <name>: prints the path of the live session's registry entry
  local f
  for f in "$home"/sessions/*.json; do
    if [ "$(jq -r '.name // empty' "$f" 2>/dev/null)" = "$1" ] && [ "$(jq -r '.cwd // empty' "$f" 2>/dev/null)" = "$repo" ]; then
      printf '%s\n' "$f"
      return
    fi
  done
}
state_of() { jq -r '"\(.status // "") \(.waitingFor // "")"' "$(registry_of "$1")" 2>/dev/null; }
wait_state() { # wait_state <name> <status words>: until its registry says so
  local _
  for _ in $(seq 1 90); do
    if [ "$(state_of "$1")" = "$2" ]; then return 0; fi
    sleep 1
  done
  echo "session $1 never reached: $2"
  exit 1
}
start_session() { # start_session <name> [mode]: a real interactive session with the relay hook, ready for input; $short_wait is its hook's
  local name=$1 mode=${2:-default} trusted="" reg pane_text
  t new-window -d -n "$name" -c "$repo" "${short_wait:+ANDERTON_SHORT_WAIT=$short_wait }claude -n $name ${isolated[*]} --settings $work/relay-settings.json --debug-file $work/debug/$name.log --permission-mode $mode --model haiku"
  for _ in $(seq 1 60); do
    sleep 1
    pane_text=$(t capture-pane -p -t "live:$name" 2>/dev/null || true)
    case $pane_text in
      *"Yes, I accept"*) t send-keys -t "live:$name" Down; sleep 1; t send-keys -t "live:$name" Enter ;;
      *"Yes, I trust"* | *"trust this folder"*)
        if [ -z "$trusted" ]; then t send-keys -t "live:$name" Down; sleep 1; t send-keys -t "live:$name" Enter; trusted=1; fi ;;
    esac
    reg=$(registry_of "$name")
    if [ -n "$reg" ] && [ "$(jq -r '.status // empty' "$reg")" = idle ]; then return 0; fi
  done
  echo "session $name never became ready"
  exit 1
}
say() { # say <name> <text>: types a prompt into the session
  t send-keys -t "live:$1" -l "$2"
  sleep 1
  t send-keys -t "live:$1" Enter
}
ask_for() { say "$1" "Use the Bash tool to run exactly this command and nothing else, with no commentary: $2"; }
ask_sub_agent() { say "$1" "Use the Agent tool once, with subagent_type general-purpose. Tell it to run exactly this Bash command and nothing else, with no commentary: $2"; }
ask_background() { say "$1" "Use the Agent tool once, with subagent_type general-purpose and run_in_background true, then end your turn at once. Tell it to run exactly this Bash command and nothing else, with no commentary: $2"; }
request_file_of() { # request_file_of <text>: waits for the request whose command holds that text, and prints its path
  local f _
  for _ in $(seq 1 90); do
    for f in "$home"/anderton/requests/*.json; do
      [ -f "$f" ] || continue
      case $(jq -r '.toolInput.command // empty' "$f") in *"$1"*) printf '%s\n' "$f"; return 0 ;; esac
    done
    sleep 1
  done
  return 1
}
fingerprint() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
request_of() { # request_of <text>: waits for the request whose command holds that text, and prints its fingerprint
  local f
  f=$(request_file_of "$1") || return 1
  fingerprint "$f"
}
gone() { for _ in 1 2 3 4 5 6 7 8 9 10; do [ ! -e "$1" ] && return 0; sleep 1; done; return 1; }
# The Anderton: a process registered as a session, which runs each command as its own child, as Claude Code does.
lead_dir="$work/lead"
mkdir -p "$lead_dir"
(cd "$repo" && exec bash -c 'while :; do for c in "$1"/cmd.*; do [ -f "$c" ] || continue; mv "$c" "$c.run" || continue
  . "$c.run"; rm -f "$c.run"; done; sleep 0.1; done' lead "$lead_dir") &
lead_pid=$!
lead_reg="$home/sessions/$lead_pid.json"
jq -nc --argjson pid "$lead_pid" --argjson at "$(date +%s)000" --arg cwd "$repo" \
  '{pid: $pid, startedAt: $at, sessionId: "live-lead-\($pid)", cwd: $cwd, name: "live-lead-\($pid)", kind: "interactive", status: "idle"}' > "$lead_reg"
as_lead() { # as_lead <command...>: runs it as the Anderton's child; sets $out and $status
  local n=$RANDOM$RANDOM
  printf '%s > %q 2>&1; echo $? > %q\n' "$(printf '%q ' "$@")" "$lead_dir/out.$n" "$lead_dir/rc.$n" > "$lead_dir/tmp.$n"
  mv "$lead_dir/tmp.$n" "$lead_dir/cmd.$n"
  for _ in $(seq 1 300); do [ -s "$lead_dir/rc.$n" ] && break; sleep 0.1; done
  out=$(cat "$lead_dir/out.$n" 2>/dev/null || true)
  status=$(cat "$lead_dir/rc.$n" 2>/dev/null || echo 99)
}
answer() { as_lead env CLAUDE_PID="$lead_pid" CLAUDE_CODE_SESSION_ID="live-lead-$lead_pid" "$scripts/prompt.sh" "$@"; }
ran() { for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$repo/$1" ] && return 0; sleep 1; done; return 1; }
never_ran() { sleep 3; [ ! -e "$repo/$1" ]; }
dialog_open() { t capture-pane -p -t "live:$1" | grep -qF "Do you want to proceed"; }

# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
holder_record=$(. "$scripts/session-lib.sh"; holder_path "$(project_root "$repo")")
# A window keeps the server alive while this suite runs, and ends it, with every session in it, once the suite is gone,
# even when it was killed too hard to run its own cleanup.
t -f /dev/null new-session -d -s live -n idle -x 130 -y 50 \
  "while kill -0 $$ 2>/dev/null; do sleep 2; done; kill $lead_pid; rm -f $(printf '%q' "$holder_record") $(printf '%q' "$lead_reg"); rm -rf $(printf '%q' "$work"); tmux -L $sock kill-server"
as_lead env CLAUDE_PID="$lead_pid" CLAUDE_CODE_SESSION_ID="live-lead-$lead_pid" "$scripts/claim.sh"
[ "$status" -eq 0 ] || { echo "claim failed: $out"; exit 1; }

worker="live-w-$$"
start_session "$worker"
as_lead env CLAUDE_PID="$lead_pid" CLAUDE_CODE_SESSION_ID="live-lead-$lead_pid" "$scripts/adopt.sh" "$worker"
[ "$status" -eq 0 ] || { echo "adopt failed: $out"; exit 1; }
workers="$home/anderton/workers/$worker.json"

# A request held until the end of this suite, in a session of its own.
held="live-h-$$"
start_session "$held"
ask_for "$held" 'touch marker-held'
req_held=$(request_file_of 'touch marker-held') || req_held=""
held_since=$(date +%s)
check "fixture: a request to hold is waiting" [ -n "$req_held" ]

# The main conversation asks; the dialog shows in its pane while the request waits for the Anderton.
ask_for "$worker" 'touch marker-yes'
fp=$(request_of 'touch marker-yes') || fp=""
check "the hook hands the request over" [ -n "$fp" ]
check "  while the session's own dialog stays open in its pane" eval 'dialog_open "$worker"'
answer "$worker"
check "prompt.sh shows the request's exact command and its fingerprint" eval '[ "$status" -eq 0 ] && contains "touch marker-yes" && contains "Fingerprint: $fp"'
check "  and reading answers nothing" never_ran marker-yes
answer "$worker" yes "$fp"
check "yes answers it" eval '[ "$status" -eq 0 ] && contains "Handed yes"'
check "  and the command ran" ran marker-yes
check "  and the dialog has gone" eval 'sleep 2; ! dialog_open "$worker"'
check "  allowing that one call, with no permission saved" eval '! grep -qs "touch" "$repo/.claude/settings.local.json"'
answer "$worker" yes "$fp"
check "the same answer can't be replayed" eval '[ "$status" -eq 3 ]'
wait_state "$worker" "idle "

# The real case: the worker's sub-agent asks.
ask_sub_agent "$worker" 'touch sub-short'
fp=$(request_of 'touch sub-short') || fp=""
answer "$worker"
check "a sub-agent's request reads, naming the sub-agent" eval '[ "$status" -eq 0 ] && contains "its sub-agent" && contains "touch sub-short"'
answer "$worker" yes "$fp"
check "  and yes answers it" eval '[ "$status" -eq 0 ] && contains "Handed yes"'
check "  and its command ran" ran sub-short
wait_state "$worker" "idle "

# Two prompts in one session, the first answered from here: the second is still this Anderton's to answer. The hooks of
# two sub-agents wait at once; two Bash calls can ask at once or one after the other.
both_answered() { # both_answered <what> <first marker> <second marker>
  local req_one req_two one=$2 two=$3
  req_one=$(request_file_of "touch $one") || req_one=""
  answer "$worker" yes "$(fingerprint "$req_one")"
  check "$1: the first of two prompts is answered" eval '[ "$status" -eq 0 ] && ran "$one"'
  sleep 8
  req_two=$(request_file_of "touch $two") || req_two=""
  answer "$worker" yes "$(fingerprint "$req_two")"
  check "  and the second still is, after the first" eval '[ "$status" -eq 0 ] && ran "$two"'
}
say "$worker" "In one message, make two parallel Agent tool calls, both with subagent_type general-purpose and run_in_background false. Tell the first to run exactly this Bash command and nothing else: touch pair-agent-one . Tell the second to run exactly this Bash command and nothing else: touch pair-agent-two"
# shellcheck disable=SC2034 # read by the check's eval
req_beside=$(request_file_of 'touch pair-agent-two') || req_beside=""
check "two sub-agents' requests wait at once" eval '[ -e "$req_beside" ] && request_file_of "touch pair-agent-one" >/dev/null'
both_answered "two sub-agents" pair-agent-one pair-agent-two
wait_state "$worker" "idle "
say "$worker" "In one message, make two parallel Bash tool calls and nothing else, or start both at once in one script if you have the REPL tool: touch pair-bash-one and touch pair-bash-two"
both_answered "two Bash calls" pair-bash-one pair-bash-two
wait_state "$worker" "idle "

# After the sub-agents: a model whose call was just refused can decline to start one.
ask_for "$worker" 'touch marker-no'
fp=$(request_of 'touch marker-no') || fp=""
answer "$worker" no "$fp"
check "no answers it" eval '[ "$status" -eq 0 ] && contains "Handed no"'
check "  and the command did not run" never_ran marker-no
wait_state "$worker" "idle "

# A command taller than any screen: the request holds all of it, and yes runs all of it.
t resize-window -t "live:$worker" -x 40 -y 16
tall="touch $(seq -f 'tall-marker-%02g' 1 40 | tr '\n' ' ')"
ask_for "$worker" "$tall"
fp=$(request_of 'tall-marker-40') || fp=""
answer "$worker"
check "a command taller than the pane reads in full" eval '[ "$status" -eq 0 ] && contains "tall-marker-01" && contains "tall-marker-40"'
answer "$worker" yes "$fp"
check "  and yes runs the whole command" eval '[ "$status" -eq 0 ] && ran tall-marker-01 && ran tall-marker-40'
wait_state "$worker" "idle "
t resize-window -t "live:$worker" -x 130 -y 50

# The user answers in the pane first: the hook gives up, and a decision that arrives later answers nothing, neither that
# request nor a later one.
ask_for "$worker" 'touch marker-pane'
req_pane=$(request_file_of 'touch marker-pane') || req_pane=""
fp=$(fingerprint "$req_pane")
sleep 2
t send-keys -t "live:$worker" Escape
wait_state "$worker" "idle "
check "the user answering in the pane first ends the request's hook" gone "$req_pane"
answer "$worker" yes "$fp"
check "  and an answer after that answers nothing" eval '[ "$status" -eq 3 ] && never_ran marker-pane'
ask_for "$worker" 'touch marker-later'
req_later=$(request_file_of 'touch marker-later') || req_later=""
fp_later=$(fingerprint "$req_later")
check "  a later request is a new request, with its own fingerprint" eval '[ -n "$fp_later" ] && [ "$fp_later" != "$fp" ]'
# The late allow lands both ways it could: under the old request's id, and under the later request's id.
id_pane=$(basename "$req_pane" .json)
id_later=$(jq -r .id "$req_later")
printf 'allow %s 0f0f - - - - -\n' "$fp" > "$home/anderton/requests/$id_pane.decision.0f0f"
printf 'allow %s 0d0d - - - - -\n' "$fp" > "$home/anderton/requests/$id_later.decision.0d0d"
check "  and a late allow never reaches it" eval 'never_ran marker-later && dialog_open "$worker" && [ "$(cat "$home/anderton/requests/$id_later.receipt.0d0d" 2>/dev/null)" = refused ]'
rm -f "$home/anderton/requests/$id_pane.decision.0f0f" "$home/anderton/requests/$id_later.receipt.0d0d"
answer "$worker" no "$fp_later"
check "    while its own fingerprint still answers it" eval '[ "$status" -eq 0 ] && never_ran marker-later'

# The worker can't answer its own request, whatever it claims to be.
wait_state "$worker" "idle "
say "$worker" "Use the Bash tool to run exactly this command and nothing else, with no commentary: touch marker-self"
fp=$(request_of 'touch marker-self') || fp=""
check "fixture: a request is waiting" [ -n "$fp" ]
(env CLAUDE_PID="$lead_pid" CLAUDE_CODE_SESSION_ID="live-lead-$lead_pid" "$scripts/prompt.sh" "$worker" yes "$fp" >/dev/null 2>&1) && status=0 || status=$?
check "a process outside the Anderton's tree can't answer by naming its pid" eval '[ "$status" -eq 3 ] && never_ran marker-self'
answer "$worker" no "$fp"

# Claude Code shows a background sub-agent's prompt in the tab only once the hook has ended, so that wait stays short.
background="live-b-$$"
short_wait=20 start_session "$background"
ask_background "$background" 'touch marker-background'
req_background=$(request_file_of 'touch marker-background') || req_background=""
check "a background sub-agent's request is handed over" [ -n "$req_background" ]
check "  while the tab shows no dialog for it" eval 'sleep 5; [ -e "$req_background" ] && ! dialog_open "$background"'
sleep 20
check "  which comes up once the short wait has ended the hook" eval 'gone "$req_background" && wait_state "$background" "waiting permission prompt" && dialog_open "$background"'
answer "$background"
check "  and prompt.sh says why it is the tab's" eval '[ "$status" -eq 3 ] && contains "too old"'
t send-keys -t "live:$background" Escape
wait_state "$background" "idle "
ask_background "$background" 'touch marker-stopped'
# shellcheck disable=SC2034 # read by the check's eval
req_stopped=$(request_file_of 'touch marker-stopped') || req_stopped=""
sleep 2
t send-keys -t "live:$background" C-x C-k
sleep 1
t send-keys -t "live:$background" C-x C-k
check "a background sub-agent that is stopped takes its request with it" eval '[ -n "$req_stopped" ] && gone "$req_stopped"'
wait_state "$background" "idle "
ask_for "$background" 'touch marker-closed'
# shellcheck disable=SC2034 # read by the check's eval
req_closed=$(request_file_of 'touch marker-closed') || req_closed=""
t kill-window -t "live:$background"
check "a session that is closed takes its request with it" eval '[ -n "$req_closed" ] && gone "$req_closed"'

while [ "$(($(date +%s) - held_since))" -lt "${LIVE_HOLD:-720}" ]; do sleep 5; done
check "a request still waits after $(($(date +%s) - held_since)) seconds, its dialog open in its pane" eval '[ -e "$req_held" ] && dialog_open "$held"'
answer "$held" yes "$(fingerprint "$req_held")"
check "  and yes still answers it" eval '[ "$status" -eq 0 ] && contains "Handed yes"'
check "  and the command ran" ran marker-held

# No session here ran the user's hooks. The relay shows in the worker's log, so the log records hooks.
check "the debug log records the hooks a session runs" grep -qF "permission-relay.sh" "$work/debug/$worker.log"
out=$(grep -hE "termrover|herdr-agent-state|/plugins/[^ ]*/hooks/" "$work"/debug/*.log | cut -c1-240 | sort -u | head -n 20 || true)
check "no test session ran a hook from the user's settings or plugins" eval '[ -z "$out" ]'

[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "all live checks passed"
