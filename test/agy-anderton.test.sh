#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # check runs its eval strings later, so they must not expand here, and they read what is set for them
# An agy Anderton against fake herdr and agy CLIs: the launcher, the claim, the watch that tells it things through its
# pane, and the workers it starts.
# Runs under macOS's bash 3.2 as well as Linux: bash test/agy-anderton.test.sh
set -euo pipefail
# A session and process group of its own, so every process this test starts is found at its end: by its process group,
# which a process left running when its parent ends keeps, or, for a watch, which starts a session of its own, by the
# test's folder in its command line.
if [ "$(python3 -c 'import os; print(os.getsid(0))')" != "$$" ] && [ -z "${ANDERTON_TEST_SETSID:-}" ]; then
  exec env ANDERTON_TEST_SETSID=1 python3 -c 'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "$BASH" "$0" "$@"
fi
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd)"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agy-anderton-test.XXXXXX")
tmp=$(cd "$tmp" && pwd -P)
agy_procs=""
# Process groups a fixture starts in a session of its own, whose members' command lines need not name the test's folder.
fixture_groups=""
# The processes this test started that still run: those in its process group, those in a fixture's (fixture_groups), and
# those whose command line names its folder. The folder comes in through the environment, so the search does not find
# itself; what the search itself starts has ended by the time each is checked.
test_processes() {
  local found p me
  # The shell this runs in, a subshell when its output is captured; bash 3.2 has no BASHPID.
  me=$(exec sh -c 'echo $PPID')
  found=$(ps -eo pid=,pgid=,stat=,args= | T="$tmp/" S="$$" G=" $fixture_groups " awk '
    $3 !~ /^Z/ && ($2 == ENVIRON["S"] || index(ENVIRON["G"], " " $2 " ") || index($0, ENVIRON["T"])) { print $1 }')
  for p in $found; do
    if [ "$p" != "$$" ] && [ "$p" != "$me" ] && kill -0 "$p" 2>/dev/null; then printf '%s\n' "$p"; fi
  done
}
cleanup() {
  local status=$? left _
  for pid in $agy_procs; do kill "$pid" 2>/dev/null || true; done
  for pid in $fixture_groups; do kill -TERM -- "-$pid" 2>/dev/null || true; done
  rm -f "$tmp"/claude/anderton/*.json 2>/dev/null || true
  # With its agy stand-ins ended and its claims gone, every watch this test started ends within seconds, on every way out
  # of it. One still running ten seconds on is a leak: the test fails, and the leak is ended here.
  for _ in $(seq 1 100); do
    left=$(test_processes)
    [ -n "$left" ] || break
    sleep 0.1
  done
  if [ -n "$left" ]; then
    # shellcheck disable=SC2086 # one pid per word
    echo "FAIL processes this test started outlived it: $(ps -o pid=,args= -p "$(printf '%s,' $left | sed 's/,$//')" 2>/dev/null | cut -c1-160)"
    # shellcheck disable=SC2086 # one pid per word
    kill $left 2>/dev/null || true
    sleep 1
    # shellcheck disable=SC2046 # one pid per word
    kill -KILL $(test_processes) 2>/dev/null || true
    status=1
  fi
  sleep 0.5
  chmod -R u+w "$tmp" 2>/dev/null || true
  # A watch or a sweep in the background can still be writing there for a moment after its claim is gone.
  rm -rf "$tmp" 2>/dev/null || { sleep 2; rm -rf "$tmp" 2>/dev/null; } || { sleep 5; rm -rf "$tmp"; }
  exit "$status"
}
trap cleanup EXIT
failures=0
check() { # check <description> <command...>
  local description=$1
  shift
  if "$@"; then echo "ok   $description"; else echo "FAIL $description"; failures=$((failures + 1)); fi
}
contains() { case $out in *"$1"*) return 0 ;; *) return 1 ;; esac; }
eventually() { # eventually <command...>: true once it is, within five seconds
  local _
  for _ in $(seq 1 50); do
    if "$@"; then return 0; fi
    sleep 0.1
  done
  return 1
}

export HOME="$tmp/home" CLAUDE_CONFIG_DIR="$tmp/claude" ANDERTON_WORKTREES="$tmp/worktrees" ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0.2
export FAKE="$tmp/fake"
mkdir -p "$HOME/.gemini/config" "$HOME/.gemini/antigravity-cli/presence" "$tmp/bin" "$FAKE" "$CLAUDE_CONFIG_DIR/sessions" \
  "$tmp/guard/plugins/workflow-agents/hooks" "$tmp/repo"
export PATH="$tmp/bin:$PATH"
# No check reaches this machine's tmux: spawn.sh asks tmux for the pane hosting a caller without multiplexer variables.
printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/tmux"
chmod +x "$tmp/bin/tmux"

# A fake herdr: one tab per create, its root pane w9:p5. agent get answers from $FAKE/agent-get.<pane>, else
# agent_not_found; pane get from $FAKE/panes; pane process-info names the process in $FAKE/pid.<pane> as the pane's agy; prompts are logged one per line as "<pane> <text>".
# pane read shows $FAKE/screen.<pane>, else agy's input box empty; keys or text sent to a pane are logged in $FAKE/keys.
# Anything that would type into a pane listed in $FAKE/no-typing (a prompt, keys or text) is logged in $FAKE/typed and
# refused.
cat > "$tmp/bin/herdr" <<'FAKEHERDR'
#!/usr/bin/env bash
case "$1 $2" in
  "agent prompt" | "agent send-keys" | "pane send-keys" | "pane send-text")
    if grep -qx -- "$3" "$FAKE/no-typing" 2>/dev/null; then printf '%s\n' "$*" >> "$FAKE/typed"; exit 1; fi
    ;;
esac
case "$1 $2" in
  "tab create") echo '{"result":{"root_pane":{"pane_id":"w9:p5","tab_id":"w9:t5"},"tab":{"tab_id":"w9:t5"}}}' ;;
  "agent start") printf '%s\n' "$@" > "$FAKE/start" ;;
  "agent read") printf 'Antigravity CLI example\n? for shortcuts\n' ;;
  "agent prompt")
    printf '%s %s\n' "$3" "$(printf '%s' "$4" | tr '\n' ' ')" >> "$FAKE/prompts"
    # The turn a Claude worker's brief begins, in the transcript of the session started there.
    sid=$(grep -A1 -x -- --session-id "$FAKE/start" 2>/dev/null | tail -n 1)
    if [ -n "$sid" ]; then
      mkdir -p "$CLAUDE_CONFIG_DIR/projects/herdr"
      jq -nc --arg sid "$sid" --arg text "$4" '{type: "user", sessionId: $sid, message: {role: "user", content: $text}}' \
        > "$CLAUDE_CONFIG_DIR/projects/herdr/$sid.jsonl"
    fi
    ;;
  "pane read")
    cat "$FAKE/screen.$3" 2>/dev/null ||
      printf '%s\n' "  Example reply." "" "────────────────────" ">" "────────────────────" "? for shortcuts"
    ;;
  "pane send-text" | "pane send-keys" | "agent send-keys") printf '%s\n' "$*" >> "$FAKE/keys" ;;
  "agent get") cat "$FAKE/agent-get.$3" 2>/dev/null || { echo '{"error":{"code":"agent_not_found"}}' >&2; exit 1; } ;;
  "pane get")
    grep -qx "$3" "$FAKE/panes" 2>/dev/null || { echo '{"error":{"code":"pane_not_found"}}'; exit 1; }
    printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "$3"
    ;;
  "pane process-info")
    pid=$(cat "$FAKE/pid.$4" 2>/dev/null) || { echo '{"error":{"code":"pane_not_found"}}'; exit 1; }
    if [ "$pid" = empty ]; then echo '{"result":{"process_info":{"foreground_processes":[]}}}'; exit 0; fi
    case $pid in noname:*) printf '{"result":{"process_info":{"foreground_processes":[{"name":"","pid":%s}]}}}\n' "${pid#noname:}"; exit 0 ;; esac
    printf '{"result":{"process_info":{"foreground_process_group_id":%s,"foreground_processes":[{"name":"agy","pid":%s}]}}}\n' "$pid" "$pid"
    ;;
  "pane close") rm -f "$FAKE/agent-get.$3"; grep -vx "$3" "$FAKE/panes" > "$FAKE/panes.tmp" || true; mv "$FAKE/panes.tmp" "$FAKE/panes" ;;
  *) exit 1 ;;
esac
FAKEHERDR
# A fake agy that records how it was started, and a claude that lists no sessions.
cat > "$tmp/bin/agy" <<'FAKEAGY'
#!/usr/bin/env bash
{
  echo "session=${ANDERTON_AGY_SESSION:-} name=${ANDERTON_AGY_NAME:-} claude=${CLAUDE_CODE_SESSION_ID:-}${CLAUDE_PID:-}"
  echo "dir=${ANDERTON_AGY_DIR:-} cwd=$(pwd -P) pid=${ANDERTON_AGY_PID:-} self=$$"
  printf '%s\n' "$@"
} > "$FAKE/agy-run"
FAKEAGY
printf '#!/bin/sh\ncase $1 in agents) echo "[]" ;; *) exit 2 ;; esac\n' > "$tmp/bin/claude"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/bun"
printf '#!/bin/sh\nexit 0\n' > "$tmp/guard/plugins/workflow-agents/hooks/agy-guard.sh"
printf 'export const WATCHDOG_SECONDS = 3630;\n' > "$tmp/guard/plugins/workflow-agents/hooks/agy-supervisor.ts"
chmod +x "$tmp/bin/"*
: > "$HOME/.gemini/config/.migrated"
printf '{"exampleSetting":true}' > "$HOME/.gemini/antigravity-cli/settings.json"
"$scripts/agy-hooks.sh" register --guard "$tmp/guard" >/dev/null
: > "$FAKE/panes"
: > "$FAKE/prompts"

cd "$tmp/repo"
git init -q
git -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m seed
repo=$(pwd -P)
herdr_env=(HERDR_ENV=1 HERDR_WORKSPACE_ID=w9 "HERDR_SOCKET_PATH=$tmp/herdr.sock")
# Stand-ins for agy processes, copies of bash named agy, under which the claims run as agy's tool shells do. The lead's
# runs each command it is sent as its child, across many commands, and a check below ends and replaces it; this shell
# stands in for the rest.
mkdir -p "$tmp/plainbin"
cp "$(command -v bash)" "$tmp/plainbin/agy"
start_agy() { # start_agy [conversation [sibling]]: holds the supplied conversations open via their presence locks.
  # Sets $agy_pid and $agy_jobs.
  agy_jobs=$(mktemp -d "$tmp/agy-jobs.XXXXXX")
  mkfifo "$agy_jobs/fifo"
  "$tmp/plainbin/agy" -c 'if [ -n "$2" ]; then exec 7> "$HOME/.gemini/antigravity-cli/presence/$2.lock"; fi
    if [ -n "$3" ]; then exec 8> "$HOME/.gemini/antigravity-cli/presence/$3.lock"; fi
    exec 9<> "$1/fifo"
    while IFS= read -r job <&9; do
      case $job in
        close-original) exec 7>&-; : > "$1/original-closed" ;;
        *) bash "$job" > "$job.out" 2>&1 < "$job.in"; echo $? > "$job.st"; mv "$job.st" "$job.status" ;;
      esac
    done' agy "$agy_jobs" "${1:-}" "${2:-}" &
  agy_pid=$!
  agy_procs="$agy_procs $agy_pid"
}
in_agy() { # in_agy <jobs> [--stdin <file>] <env...> -- <command...>: runs it under that agy, here; sets $out and $status
  local jobs=$1 input=/dev/null job
  shift
  if [ "$1" = --stdin ]; then input=$2; shift 2; fi
  job=$(mktemp "$jobs/job.XXXXXX")
  {
    printf 'cd %q || exit 1\nexec env' "$(pwd -P)"
    while [ "$1" != -- ]; do printf ' %q' "$1"; shift; done
    shift
    printf ' %q' "$@"
    printf '\n'
  } > "$job"
  cp "$input" "$job.in"
  echo "$job" > "$jobs/fifo"
  while [ ! -e "$job.status" ]; do sleep 0.1; done
  out=$(cat "$job.out")
  status=$(cat "$job.status")
}
start_agy
lead_agy=$agy_pid lead_jobs=$agy_jobs
# What agy gives its tool shells: its conversation, and the launcher's role name; herdr adds the pane.
lead=(ANTIGRAVITY_CONVERSATION_ID=conv-lead ANDERTON_AGY_NAME=agy-lead "${herdr_env[@]}" HERDR_PANE_ID=w9:p77)
agy_id() { jq -r '.sessionId' "$1"; } # a claim's session, which the scripts derive from its agy process
as() { # as <env...> -- <command...>: sets $out and $status
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  set +e
  out=$(env "${envs[@]}" "$@" 2>&1)
  status=$?
  set -e
}
agent_in() { # agent_in <pane> <agent> [status] [conversation] [dir] [pid]: what herdr shows in <pane>: the agent, in
  # <dir> (the repository), in the conversation herdr's agy integration names (conv-<pane>; "" for none), as process <pid>
  # (the one it showed there before, else this shell)
  if [ -n "${6:-}" ]; then echo "$6" > "$FAKE/pid.$1"; elif [ ! -e "$FAKE/pid.$1" ]; then echo $$ > "$FAKE/pid.$1"; fi
  jq -nc --arg pane "$1" --arg kind "$2" --arg status "${3:-idle}" --arg conv "${4-conv-$1}" --arg cwd "${5:-$repo}" \
    '{result: {agent: {agent: $kind, agent_status: $status, pane_id: $pane, cwd: $cwd,
      agent_session: (if $conv == "" then null else {value: $conv} end)}}}' > "$FAKE/agent-get.$1"
  grep -qx "$1" "$FAKE/panes" || echo "$1" >> "$FAKE/panes"
}

plain_agy() { # plain_agy <pane> [--dangerously-skip-permissions] [VAR=value...] -- <command...>: runs it under a one-off
  # plain agy in <pane>, here; sets $out and $status
  local pane=$1 flag=plain envs=()
  shift
  while [ "$1" != -- ]; do
    case $1 in *=*) envs+=("$1") ;; *) flag=$1 ;; esac
    shift
  done
  shift
  agent_in "$pane" agy
  as "${herdr_env[@]}" "HERDR_PANE_ID=$pane" ANTIGRAVITY_CONVERSATION_ID=conv-plain CLAUDE_CODE_SESSION_ID=parent-9 CLAUDE_PID=1 \
    ${envs[@]+"${envs[@]}"} -- "$tmp/plainbin/agy" -c 'echo "agy-pid=$$"; echo $$ > "$FAKE/pid.$1"; shift 2; "$@"; exit $?' agy "$pane" "$flag" "$@"
}
start_agy_in() { # start_agy_in <dir> [conversation]: start_agy, in <dir>
  (cd "$1" && start_agy "${2:-}" && echo "$agy_pid $agy_jobs" > "$tmp/started")
  read -r agy_pid agy_jobs < "$tmp/started"
  agy_procs="$agy_procs $agy_pid"
}
session_agy() { # session_agy <pane> [dir]: a long-lived agy in <pane>, started in <dir>; sets $agy_pid and $agy_jobs
  (cd "${2:-$PWD}" && start_agy && echo "$agy_pid $agy_jobs" > "$tmp/started")
  read -r agy_pid agy_jobs < "$tmp/started"
  agy_procs="$agy_procs $agy_pid"
  agent_in "$1" agy idle "conv-$1" "${3:-$repo}" "$agy_pid"
}

as HERDR_ENV= -- "$scripts/agy-anderton.sh" --name agy-lead
check "the launcher refuses outside herdr" eval '[ "$status" -eq 2 ] && contains "from a herdr pane"'
as "${herdr_env[@]}" HERDR_PANE_ID=w9:p77 CLAUDE_CODE_SESSION_ID=parent-1 CLAUDE_PID=1 -- "$scripts/agy-anderton.sh" --name agy-lead
check "the launcher starts the agy on PATH under the role's name, not as the session it was started from" eval '[ "$status" -eq 0 ] &&
  grep -qx "session= name=agy-lead claude=" "$FAKE/agy-run"'
check "and supplies no identity of its own, which the scripts read from the agy process" eval 'grep -qE "^dir= cwd=.* pid= self=[0-9]+$" "$FAKE/agy-run"'
check "with no permission prompts, pointed at the Anderton skill" eval 'grep -qx -- --dangerously-skip-permissions "$FAKE/agy-run" &&
  grep -qF "Read $(cd "$scripts/.." && pwd)/SKILL.md" "$FAKE/agy-run"'
check "trusting the repository for this session, with agy's saved settings kept" \
  grep -qxF "{\"exampleSetting\":true,\"trustedWorkspaces\":[\"$repo\"]}" "$FAKE/agy-run"
as "${herdr_env[@]}" HERDR_PANE_ID=w9:p77 -- "$scripts/agy-anderton.sh" --name agy-lead --mode plan -i "Example prompt."
check "or in the agy mode and with the prompt it is given" eval '[ "$status" -eq 0 ] && ! grep -qx -- --dangerously-skip-permissions "$FAKE/agy-run" &&
  ! grep -qF "SKILL.md" "$FAKE/agy-run"'
chmod u+w "$HOME/.gemini/config/hooks.json"
as "${herdr_env[@]}" HERDR_PANE_ID=w9:p77 -- "$scripts/agy-anderton.sh" --name agy-lead
check "the launcher refuses while agy would run unguarded" eval '[ "$status" -eq 1 ] && contains "agy would run unguarded"'
"$scripts/agy-hooks.sh" register --guard "$tmp/guard" >/dev/null

# The claim, from the agy session's tool shell.
agent_in w9:p77 agy idle conv-w9:p77 "$repo" "$lead_agy"
in_agy "$lead_jobs" "${lead[@]}" -- "$scripts/claim.sh"
record=$(ls "$CLAUDE_CONFIG_DIR"/anderton/*.json)
check "an agy session claims the repository's role, as the agy process it runs under" eval '[ "$status" -eq 0 ] &&
  contains "claimed by agy session agy-$lead_agy-" && contains "(agy-lead, herdr pane w9:p77)"'
check "recorded with its pane and name" [ "$(jq -r '"\(.provider) \(.pane) \(.name) \(.dir)"' "$record")" = "agy w9:p77 agy-lead $repo" ]
check "and the agy process it runs in" [ "$(jq -r .agyPid "$record")" = "$lead_agy" ]
check "and its watch runs" eventually [ -s "${record%.json}.watch" ]
plain_agy w9:p78 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh"
check "another agy session cannot take it while herdr shows the holder in its pane" eval '[ "$status" -eq 3 ] &&
  contains "held by agy session $(agy_id "$record")"'
in_agy "$lead_jobs" "${lead[@]}" ANDERTON_AGY_NAME=agy-lead-again -- "$scripts/claim.sh" --project second
check "one agy process holds one role, whatever it calls itself" eval '[ "$status" -eq 3 ] && contains "already holds the repository role"'
# The holder's session id, pane and pid are only variables: a shell that does not run under that agy is not the holder.
forged=("${lead[@]}" "ANDERTON_AGY_SESSION=$(agy_id "$record")" "ANDERTON_AGY_PID=$lead_agy" "ANDERTON_AGY_DIR=$repo")
as "${forged[@]}" -- "$scripts/claim.sh"
check "a shell naming the holder's session, pane and agy process, but not running under it, cannot claim as it" eval '[ "$status" -ne 0 ] &&
  [ "$(jq -r .agyPid "$record")" = "$lead_agy" ]'
printf 'Tidy the example module.\n' | as "${forged[@]}" -- "$scripts/spawn.sh" --provider claude --model opus --effort low forged-worker
check "nor act as the Anderton" eval '[ "$status" -ne 0 ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/forged-worker.json" ]'

# The holder hears its watch through its inbox listener, one of its agy's background tasks: agy hands a finished task's
# output to the conversation without touching the input box, and nothing is typed into the holder's pane.
lead_pending="${record%.json}.$(agy_id "$record").pending"
listen() { # listen: the holder's agy runs its inbox listener, here; sets $out, $status and $notice, the id it printed
  in_agy "$lead_jobs" "${lead[@]}" ANTIGRAVITY_CONVERSATION_ID="${listen_conv:-conv-w9:p77}" -- "$scripts/watch.sh" --agy-listen "$record"
  notice=$(printf '%s\n' "$out" | sed -n 's/^Anderton notice \([0-9a-f-]*\)\.$/\1/p' | head -n 1)
}
ack() { # ack <id>: the holder's agy starts its next listener as the last one's output says, with that id; the test stops
  # it, as a cancelled background task, once the watch has committed that notice
  local job f
  acked=$1
  job=$(mktemp "$lead_jobs/job.XXXXXX")
  {
    printf 'cd %q || exit 1\nexec env' "$(pwd -P)"
    printf ' %q' "${lead[@]}" ANTIGRAVITY_CONVERSATION_ID="${listen_conv:-conv-w9:p77}" "$scripts/watch.sh" --agy-listen "$record" --ack "$1"
    printf '\n'
  } > "$job"
  : > "$job.in"
  echo "$job" > "$lead_jobs/fifo"
  eventually eval '[ "$(cat "$lead_pending/id" 2>/dev/null)" != "$acked" ]'
  for f in "${record%.json}".listener.*; do
    if [ -f "$f" ]; then kill "$(head -n 1 "$f")" 2>/dev/null || true; fi
  done
  while [ ! -e "$job.status" ]; do sleep 0.1; done
}
listener_job() { # listener_job <jobs> <claim> <id or ""> <env...>: starts that agy's inbox listener, with --ack <id> when one is
  # given, as its background task; sets $bg_job
  local jobs=$1 claim=$2 id=$3
  shift 3
  bg_job=$(mktemp "$jobs/job.XXXXXX")
  {
    printf 'cd %q || exit 1\nexec env' "$(pwd -P)"
    printf ' %q' "$@" "$scripts/watch.sh" --agy-listen "$claim"
    if [ -n "$id" ]; then printf ' --ack %q' "$id"; fi
    printf '\n'
  } > "$bg_job"
  : > "$bg_job.in"
  echo "$bg_job" > "$jobs/fifo"
}
stop_listeners() { # stop_listeners <claim> <job>: cancels its listeners, as agy cancels a background task, and waits for the job
  local f _
  for _ in $(seq 1 50); do
    for f in "${1%.json}".listener.*; do
      if [ -f "$f" ]; then kill "$(head -n 1 "$f")" 2>/dev/null || true; fi
    done
    if [ -e "$2.status" ]; then return 0; fi
    sleep 0.1
  done
}
drain() { # drain: every staged notice heard and acknowledged
  while [ -f "$lead_pending/message" ]; do
    listen
    if [ -n "$notice" ]; then ack "$notice"; fi
  done
}
lead_mailbox=$(bash -c '. "$1/session-lib.sh" && mailbox_dir "$2" ""' mailbox "$scripts" "$repo")
sent=0
send_peer() { # send_peer <id> <text>: a peer Anderton's message, queued in the holder's mailbox as role-message.sh queues it
  sent=$((sent + 1))
  mkdir -p "$lead_mailbox"
  jq -nc --arg id "$1" --arg text "$2" '{id: $id, from: "example-peer", fromScope: null, fromRoot: "/example/peer", text: $text}' \
    > "$lead_mailbox/.incoming-$1"
  mv "$lead_mailbox/.incoming-$1" "$lead_mailbox/$(printf '%019d' "$sent")-$1.json"
}
queued() { ls "$lead_mailbox"/*-"$1".json >/dev/null 2>&1; } # queued <peer id>: its message is still in the mailbox
box_screen() { # box_screen <pane> <input box line>: agy's screen, its task panel below the input box
  printf '%s\n' "  Example reply." "" "────────────────────" "$2" "────────────────────" "  ● [00:00:00] example task running" \
    "────────────────────" "? for shortcuts" > "$FAKE/screen.$1"
}
# What agy loads hooks from in the Anderton's own checkout changes: its watch tells it once.
box_screen w9:p77 "> half-typed example text"
: > "$FAKE/keys"
echo w9:p77 > "$FAKE/no-typing"
mkdir -p "$repo/.agents"
printf '{}' > "$repo/.agents/hooks.json"
check "the holder's watch stages a notice of the change" eventually [ -f "$lead_pending/message" ]
sleep 1
check "and sends the holder's pane no prompt, keys or text, leaving the text in its input box as it was" eval '
  [ ! -s "$FAKE/typed" ] && ! grep -q "^w9:p77 " "$FAKE/prompts" && [ ! -s "$FAKE/keys" ] &&
  grep -qx "> half-typed example text" "$FAKE/screen.w9:p77"'
# A listener started in a conversation /clear has since replaced offers nothing: agy would hand it to the old one.
in_agy "$lead_jobs" "${lead[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-before-clear -- "$scripts/watch.sh" --agy-listen "$record"
check "a listener from an earlier conversation ends without offering the notice" eval '[ "$status" -eq 0 ] &&
  contains "started in an earlier conversation" && ! contains "Anderton watch:"'
listen
first=$notice
check "the holder's inbox listener prints the notice, with its id, and ends" eval '[ "$status" -eq 0 ] && [ -n "$first" ] &&
  contains "Anderton watch: a session you answer for is blocked" &&
  contains "=== Anderton agy-lead (agy hook or agent configuration changed since it claimed the role"'
check "saying how to start the next listener, with that id" contains "--ack $first as a background task"
sleep 1
check "the watch commits nothing on the offer alone" eval '[ "$(cat "$lead_pending/id")" = "$first" ]'
: > "$lead_pending/received-0000-example"
sleep 1
check "nor on the receipt of another notice" eval '[ "$(cat "$lead_pending/id")" = "$first" ]'
# Only the notice's id counts as its receipt: a listener started without it offers the notice again, since agy may never
# have read what the last one printed. A duplicate to the same Anderton can be; a lost notice cannot.
listen
check "a listener started without the id offers the notice again: delivery is at least once" eval '[ "$status" -eq 0 ] && [ "$notice" = "$first" ]'
send_peer peer-a "DIRECTION: example one."
ack "$first"
check "a listener started with the notice's id has the watch commit it" eval '[ "$(cat "$lead_pending/id" 2>/dev/null)" != "$first" ]'
check "and the next notice, the peer message, is staged once that one is committed" eventually grep -qF "DIRECTION: example one." "$lead_pending/message"
listen
check "which the next listener offers" eval '[ "$status" -eq 0 ] && contains "Peer message peer-a from Anderton example-peer"'
ack "$notice"
check "and the watch commits once acknowledged, taking it from the mailbox" eval '! queued peer-a'
# What a notice told the role and the role acknowledged is heard: a listener started again, without an id as agy's Stop
# hook starts one, is offered none of it again.
listener_job "$lead_jobs" "$record" "" "${lead[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-w9:p77
eventually eval 'ls "${record%.json}".listener.* > /dev/null 2>&1'
send_peer peer-r "DIRECTION: after the restart."
eventually [ -e "$bg_job.status" ]
check "a listener started again offers what is new, and nothing the role has acknowledged" eval '
  grep -qF "DIRECTION: after the restart." "$bg_job.out" && ! grep -qF "agent configuration changed" "$bg_job.out"'
ack "$(sed -n 's/^Anderton notice \([0-9a-f-]*\)\.$/\1/p' "$bg_job.out" | head -n 1)"
rm -rf "$repo/.agents"
drain
# agy's Stop hook: an agy holding the role with no listener in this conversation is told, at its turn's end, to start one.
stop_hook() { # stop_hook <executionNum>: agy's Stop hook as the holder's agy runs it at a turn's end; sets $out and $status
  printf '{"conversationId":"conv-w9:p77","hookEventName":"Stop","executionNum":%s}' "$1" > "$tmp/stop.json"
  in_agy "$lead_jobs" --stdin "$tmp/stop.json" "${lead[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-w9:p77 -- "$scripts/watch.sh" --agy-stop
}
asks() { [ "$status" -eq 0 ] && [ "$(printf '%s' "$out" | jq -r .decision)" = continue ] &&
  printf '%s' "$out" | jq -r .reason | grep -qF -- "--agy-listen $record as a background task"; }
stop_hook 0
check "agy's Stop hook keeps the holder's turn going with the command that starts its inbox listener" asks
stop_hook 1
check "once a turn: not again at the stop that continuation ends in" eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ]'
sleep 600 &
held_listener=$!
agy_procs="$agy_procs $held_listener"
held_start=$(bash -c '. "$1/session-lib.sh" && proc_start "$2"' proc-start "$scripts" "$held_listener")
printf '%s\n%s\nconv-w9:p77\n' "$held_listener" "$held_start" > "${record%.json}.listener.$held_listener"
stop_hook 0
check "it lets the turn end while a listener runs in this conversation" eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ]'
kill "$held_listener"
wait "$held_listener" 2>/dev/null || true
stop_hook 0
check "and asks again at the next turn's end once that listener has gone, however soon" asks
plain_agy w9:p95 -- bash -c '"$1" --agy-stop < "$2"' stop "$scripts/watch.sh" "$tmp/stop.json"
check "an agy holding no role is let end its turn" eval '[ "$status" -eq 0 ] && [ "$(printf "%s\n" "$out" | tail -n 1)" = "{}" ]'
# Where the role's state cannot be written, a listener cannot register: it says so once, and the Stop hook stops asking.
chmod u-w "$CLAUDE_CONFIG_DIR/anderton"
in_agy "$lead_jobs" "${lead[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-w9:p77 -- "$scripts/watch.sh" --agy-listen "$record"
listen_status=$status listen_out=$out
stop_hook 0
chmod u+w "$CLAUDE_CONFIG_DIR/anderton"
check "a listener that cannot register says so and ends" eval '[ "$listen_status" -eq 1 ] && case $listen_out in *"is not writable"*) true ;; *) false ;; esac'
check "and the Stop hook then lets the turn end" eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ]'
# A take-over can leave a notice staged for the earlier holder. The source is the truth: nothing commits from that
# notice, so its peer message stays queued and this holder hears it, and the block it carried is not taken as heard here.
earlier="${record%.json}.agy-earlier.pending"
mkdir -p "$tmp/earlier"
printf '%s\n' 00000000-0000-4000-8000-00000000000f > "$tmp/earlier/id"
{
  printf 'Anderton notice 00000000-0000-4000-8000-00000000000f.\n\nPeer message peer-f from Anderton example-peer.\n\nDIRECTION: peer-f.\n'
  printf 'Anderton watch: a session you answer for is blocked on a person. Nothing has been answered or approved.\n'
  printf '=== example-worker (an example block the earlier holder heard)\n'
} > "$tmp/earlier/message"
printf peer-f > "$tmp/earlier/peer"
printf '=== example-worker (an example block the earlier holder heard)' > "$tmp/earlier/blocked"
mv "$tmp/earlier" "$earlier"
send_peer peer-f "DIRECTION: peer-f."
eventually [ -f "$lead_pending/message" ]
listen
check "a peer message an earlier holder's staged notice carried is told to this holder, in a notice of its own" eval '
  [ "$status" -eq 0 ] && contains "DIRECTION: peer-f." && [ "$notice" != 00000000-0000-4000-8000-00000000000f ] &&
  ! contains "an example block the earlier holder heard"'
ack "$notice"
check "then committed" eval '! queued peer-f'
check "and the earlier holder's block is not taken as heard here" eval '! grep -qF "an example block the earlier holder heard" "$CLAUDE_CONFIG_DIR/anderton/"*.reported'
drain
check "the watch never sent the holder's pane a prompt, keys or text" eval '[ ! -s "$FAKE/typed" ] && ! grep -q "^w9:p77 " "$FAKE/prompts" && [ ! -s "$FAKE/keys" ]'
# A reclaim during an upgrade ends the earlier watch, which typed, and every process it started, before it returns.
mkdir -p "$tmp/earlier-watch"
printf '#!/usr/bin/env bash\nsleep 600 &\nwait\n' > "$tmp/earlier-watch/watch.sh"
chmod +x "$tmp/earlier-watch/watch.sh"
python3 -c 'import subprocess, sys; print(subprocess.Popen(sys.argv[1:], start_new_session=True, stdin=subprocess.DEVNULL,
  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).pid)' "$tmp/earlier-watch/watch.sh" --agy "$record" > "$tmp/earlier-watch/pid"
earlier_watch=$(cat "$tmp/earlier-watch/pid")
fixture_groups="$fixture_groups $earlier_watch"
eventually eval 'pgrep -P "$earlier_watch" > /dev/null'
earlier_child=$(pgrep -P "$earlier_watch" | head -n 1)
printf '%s %s 0 %s\n' "$earlier_watch" "$(agy_id "$record")" "$(bash -c '. "$1/session-lib.sh" && proc_start "$2"' proc-start "$scripts" "$earlier_watch")" \
  > "${record%.json}.watch"
rm -f "${record%.json}.watch.agy-inbox"
in_agy "$lead_jobs" "${lead[@]}" -- "$scripts/claim.sh"
check "a reclaim ends the watch from before the listener, and what it started, before it returns" eval '[ "$status" -eq 0 ] &&
  ! kill -0 -- "-$earlier_watch" 2>/dev/null && ! kill -0 "$earlier_child" 2>/dev/null'
check "and a watch of this version serves the role" eventually eval 'replacement=$(cut -d" " -f1 "${record%.json}.watch" 2>/dev/null) &&
  [ -n "$replacement" ] && [ "$replacement" != "$earlier_watch" ] && [ "$(cat "${record%.json}.watch.agy-inbox" 2>/dev/null)" = "$replacement" ]'
rm -f "$FAKE/screen.w9:p77"
# The input box is read as empty only when it plainly is; worker.sh message types an Anderton's direction into an agy
# worker's pane only then.
box_empty() { # box_empty <screen lines...>: whether agy_box_empty reads that screen as an empty input box
  printf '%s\n' "$@" > "$FAKE/screen.w9:p70"
  bash -c '. "$1/session-lib.sh" && agy_box_empty "$2" w9:p70' box "$scripts" "$tmp/herdr.sock"
}
rule="────────────────────"
check "an empty input box, with agy's task panel below it, reads as empty" box_empty "  Example reply." "$rule" ">" "$rule" "  ● task" "$rule" "? for shortcuts"
check "a draft over several lines does not, though an empty-looking box shows above it" eval '! box_empty "$rule" ">" "$rule" "  Example reply." "$rule" "> first line" "  second line" "$rule"'
check "nor a draft whose first line is blank" eval '! box_empty "$rule" ">" "  second line" "$rule"'
check "nor a box whose lower edge is not its upper edge" eval '! box_empty "$rule" ">" "──── example ────" "? for shortcuts"'
rule52="────────────────────────────────────────────────────"
ctx72="───────────────────────────────────────── ctx 72% ──"
ctx100="──────────────────────────────────────── ctx 100% ──"
check "an empty input box whose bottom border shows agy's ctx usage reads as empty" \
  box_empty "  Example reply." "$rule52" ">" "$ctx72" "  ● task" "$rule52" "? for shortcuts"
check "including ctx 100%" box_empty "  Example reply." "$rule52" ">" "$ctx100" "? for shortcuts"
check "nor a ctx border whose width does not match the upper edge" \
  eval '! box_empty "$rule52" ">" "──────────────────────────────────────── ctx 72% ──" "? for shortcuts"'
check "nor a ctx border using other rule characters or missing dash framing" eval '
  ! box_empty "$rule52" ">" "========================================= ctx 72% ==" "? for shortcuts" &&
  ! box_empty "$rule52" ">" "ctx 72% ────────────────────────────────────────────" "? for shortcuts" &&
  ! box_empty "$rule52" ">" "──────────────────────────────────────────── ctx 72%" "? for shortcuts"'
check "nor a draft or placeholder text above a ctx border" eval '
  ! box_empty "$rule52" "> draft text" "$ctx72" "? for shortcuts" &&
  ! box_empty "$rule52" "> Ask anything..." "$ctx72" "? for shortcuts"'
check "nor a ctx border missing agy's shortcuts hint" \
  eval '! box_empty "$rule52" ">" "$ctx72" "                        auto · example model"'
check "nor a dialog in place of the box" eval '! box_empty "  Allow this command?" "  1. Yes" "  2. No"'
check "nor a box holding only spaces, which reads as \">\" alone but hides agy's shortcuts hint" \
  eval '! box_empty "$rule" ">" "$rule" "                        auto · example model"'
rm -f "$FAKE/screen.w9:p70"
mkdir -p "$tmp/failbin"
printf '#!/bin/sh\nexit 1\n' > "$tmp/failbin/herdr"
chmod +x "$tmp/failbin/herdr"
check "nor a screen herdr cannot read" eval '! PATH="$tmp/failbin:$PATH" bash -c ". \"\$1/session-lib.sh\" && agy_box_empty x w9:p70" box "$scripts"'
: > "$FAKE/prompts"

# The workers it starts report to it the way they report to a Codex Anderton.
printf 'Tidy the example module.\n' > "$tmp/brief.md"
in_agy "$lead_jobs" --stdin "$tmp/brief.md" "${lead[@]}" -- "$scripts/spawn.sh" --provider claude --model opus --effort low lead-claude
no_bypass='{"disableBypassPermissionsMode":"disable"}'
check "an agy Anderton starts a Claude worker in herdr, in the permission mode Claude's settings give it" eval '[ "$status" -eq 0 ] &&
  ! grep -qx -- --permission-mode "$FAKE/start" && grep -qx -- --plugin-dir "$FAKE/start"'
check "with Claude told to refuse bypassPermissions mode" [ "$(grep -A1 -x -- --settings "$FAKE/start" | tail -n 1 | jq -c .permissions)" = "$no_bypass" ]
check "which reports in its final replies, to the agy Anderton" [ "$(jq -r '"\(.reportTransport) \(.spawnerProvider) \(.spawner)"' "$CLAUDE_CONFIG_DIR/anderton/workers/lead-claude.json")" = "transcript agy agy-lead" ]
check "and the brief says so" grep -qF "w9:p5 Tidy the example module." "$FAKE/prompts"
mv "$CLAUDE_CONFIG_DIR/anderton/workers/lead-claude.json" "$tmp/lead-claude.json"
git -C "$repo" worktree remove --force "$ANDERTON_WORKTREES/wt-lead-claude"
rm -f "$FAKE/start"
in_agy "$lead_jobs" --stdin "$tmp/brief.md" "${lead[@]}" -- "$scripts/spawn.sh" --provider claude --model opus --effort low --mode bypassPermissions bypass-claude
check "--mode bypassPermissions starts no Claude worker" eval '[ "$status" -eq 2 ] &&
  contains "use auto, default, acceptEdits or plan permission mode" && [ ! -e "$FAKE/start" ] &&
  [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/bypass-claude.json" ] && [ ! -e "$ANDERTON_WORKTREES/wt-bypass-claude" ]'
in_agy "$lead_jobs" --stdin "$tmp/brief.md" "${lead[@]}" -- "$scripts/spawn.sh" --provider claude --model opus --effort low --mode auto auto-claude
check "while --mode auto starts one in auto mode, still refusing bypassPermissions" eval '[ "$status" -eq 0 ] &&
  [ "$(grep -A1 -x -- --permission-mode "$FAKE/start" | tail -n 1)" = auto ] &&
  [ "$(grep -A1 -x -- --settings "$FAKE/start" | tail -n 1 | jq -c .permissions)" = "$no_bypass" ] && contains "(auto)"'
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/auto-claude.json"
git -C "$repo" worktree remove --force "$ANDERTON_WORKTREES/wt-auto-claude"
agent_in w9:p5 agy idle conv-w9 "$ANDERTON_WORKTREES/wt-lead-agy"
in_agy "$lead_jobs" --stdin "$tmp/brief.md" "${lead[@]}" -- "$scripts/spawn.sh" --provider agy --model default --effort low lead-agy
check "and an agy worker" eval '[ "$status" -eq 0 ] && grep -qx -- agy "$FAKE/start" &&
  [ "$(jq -r .spawnerProvider "$CLAUDE_CONFIG_DIR/anderton/workers/lead-agy.json")" = agy ]'
: > "$FAKE/prompts"
in_agy "$lead_jobs" "${lead[@]}" -- "$scripts/worker.sh" message lead-agy "Rebase on main."
check "which it directs through the worker's pane" eval '[ "$status" -eq 0 ] && grep -qx "w9:p5 Rebase on main." "$FAKE/prompts"'
# Its watch types the turns an agy worker ends into its pane.
: > "$FAKE/prompts"
worker_log="$HOME/.gemini/antigravity-cli/brain/conv-w9/.system_generated/logs"
mkdir -p "$worker_log"
printf '%s\n' '{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-01-01T00:00:00Z","content":"RESULT: done"}' > "$worker_log/transcript_full.jsonl"
check "whose ended turn its watch stages for the Anderton's inbox listener" \
  eventually grep -qF "agy worker lead-agy ended a turn; read it with worker.sh output lead-agy." "$lead_pending/message"
listen
check "which prints it" contains "agy worker lead-agy ended a turn"
ack "$notice"
sleep 2
check "once" eval '! grep -qF "lead-agy ended a turn" "$lead_pending/message" 2>/dev/null'
drain
# A direction is not typed over text a person left in the worker's input box.
box_screen w9:p5 "> example text a person is typing"
: > "$FAKE/prompts"
: > "$FAKE/keys"
in_agy "$lead_jobs" "${lead[@]}" -- "$scripts/worker.sh" message lead-agy "Rebase on main."
check "the Anderton's direction is not typed while the worker's input box holds text" eval '[ "$status" -eq 1 ] && contains "input box in pane w9:p5 is not empty" &&
  [ ! -s "$FAKE/prompts" ] && [ ! -s "$FAKE/keys" ]'
rm -f "$FAKE/screen.w9:p5"
in_agy "$lead_jobs" "${lead[@]}" -- "$scripts/retire.sh" lead-agy
check "and retires once it has read the pane" eval '[ "$status" -eq 4 ] && contains "agy keeps no transcript"'
in_agy "$lead_jobs" "${lead[@]}" -- "$scripts/retire.sh" lead-agy --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
check "then retires" eval '[ "$status" -eq 0 ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/lead-agy.json" ]'

# A named project's Anderton on agy is the same claim, scoped.
plain_agy w9:p78 ANDERTON_AGY_NAME=agy-proj -- "$scripts/claim.sh" --project example
check "an agy session claims a named project's role" eval '[ "$status" -eq 0 ] && contains "project example claimed by agy session agy-"'

# A project's role on agy, under a name with a colon and a slash, tells the host it started as any holder's does.
printf '#!/bin/sh\ncat >> "%s"\n' "$FAKE/events" > "$tmp/bin/event-log"
chmod +x "$tmp/bin/event-log"
plain_agy w9:p80 ANDERTON_AGY_NAME=agy-wg "ANDERTON_EVENT_COMMAND=$tmp/bin/event-log" -- "$scripts/claim.sh" --project team:example/demo
check "an agy session claims a namespaced project's role" eval '[ "$status" -eq 0 ] && contains "project team:example/demo claimed by agy session agy-"'
check "and the host hears it started" eventually grep -q '"scope":"team:example/demo","kind":"start"' "$FAKE/events"

# /clear starts a new conversation in the same agy process: the holder keeps the role, and its watch.
agent_in w9:p77 agy idle conv-cleared
lead_watch=$(cat "${record%.json}.watch")
plain_agy w9:p78 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh"
check "after /clear in the holder's pane, another session cannot take the role" eval '[ "$status" -eq 3 ] &&
  contains "held by agy session agy-$lead_agy-"'
sleep 1
check "and its watch still runs" eval '[ "$(cat "${record%.json}.watch")" = "$lead_watch" ] && kill -0 "${lead_watch%% *}"'
# A relaunch in that pane is another agy process. The claim records no conversation (its agy held no presence lock when
# it claimed), so nothing tells whether the new one resumed it: the role's holder is unknown, never gone, and the new
# agy takes it only with --take-over.
kill "$lead_agy"
start_agy
lead_agy=$agy_pid lead_jobs=$agy_jobs
agent_in w9:p77 agy idle conv-relaunched "$repo" "$lead_agy"
in_agy "$lead_jobs" "${lead[@]}" -- "$scripts/claim.sh"
check "an agy relaunched in the pane of a claim that records no conversation cannot claim without taking it over" eval '
  [ "$status" -eq 3 ] && contains "liveness: unknown" && [ "$(jq -r .agyPid "$record")" != "$lead_agy" ]'
in_agy "$lead_jobs" "${lead[@]}" -- "$scripts/release.sh" --root "$repo" --repository 'Example: relaunched.'
check "nor can release.sh retire it" eval '[ "$status" -eq 3 ] && [ -f "$record" ]'
in_agy "$lead_jobs" "${lead[@]}" -- "$scripts/claim.sh" --take-over
check "and claims it with --take-over" eval '[ "$status" -eq 0 ] &&
  contains "claimed by agy session agy-$lead_agy-" && [ "$(jq -r .agyPid "$record")" = "$lead_agy" ]'

# Once herdr no longer shows the holder in its pane, the role is free, and its watch leaves.
rm -f "$FAKE/agent-get.w9:p77"
grep -vx w9:p77 "$FAKE/panes" > "$FAKE/panes.tmp" || true
mv "$FAKE/panes.tmp" "$FAKE/panes"
session_agy w9:p79
other_agy=$agy_pid other_jobs=$agy_jobs
other=(ANTIGRAVITY_CONVERSATION_ID=conv-other ANDERTON_AGY_NAME=agy-other "${herdr_env[@]}" HERDR_PANE_ID=w9:p79)
in_agy "$other_jobs" "${other[@]}" -- "$scripts/claim.sh"
check "another agy session claims a role whose holder's pane is gone" eval '[ "$status" -eq 0 ] && contains "claimed by agy session agy-$other_agy-"'
# A re-claim behind the holder's live watch starts another watch, which waits for it, and ends once the role moves.
# What a watch forks shows the watch's own command line until it runs something else, so only one whose parent is no such
# process counts.
agy_watches() {
  local found p parent
  found=$(pgrep -f "watch.sh --agy $record\$" | tr '\n' ' ') || true
  for p in $found; do
    parent=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ') || continue
    case " $found" in *" $parent "*) ;; *) [ -z "$parent" ] || printf '%s\n' "$p" ;; esac
  done | sort
}
other_watch_for="$(agy_id "$record")@$other_agy"
check "fixture: its watch runs" eventually eval '
  { read -r w f _ < "${record%.json}.watch"; } 2>/dev/null &&
  [ "$f" = "$other_watch_for" ] && kill -0 "$w" 2>/dev/null &&
  agy_watches | grep -qx "$w"'
first_agy_watch=$(cut -d" " -f1 "${record%.json}.watch")
first_agy_gen=$(jq -r .watchGeneration "$record")
first_agy_claim=$(jq -r .claimId "$record")
in_agy "$other_jobs" "${other[@]}" -- "$scripts/claim.sh" --digest-every 1800
check "an agy re-claim hands off the role's watch cleanly, updating watchGeneration while keeping claimId" \
  eventually eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r .claimId "$record")" = "$first_agy_claim" ] &&
  [ "$(jq -r .watchGeneration "$record")" != "$first_agy_gen" ] &&
  [ "$(jq -r .digestEvery "$record")" = 1800 ] &&
  ! kill -0 "$first_agy_watch" 2>/dev/null &&
  w=$(cut -d" " -f1 "${record%.json}.watch" 2>/dev/null) &&
  [ -n "$w" ] && [ "$w" != "$first_agy_watch" ] && kill -0 "$w" 2>/dev/null &&
  [ "$(cat "${record%.json}.watch.gen" 2>/dev/null)" = "$w" ] &&
  [ ! -e "${record%.json}.watch.next" ]'
# A watch genuinely blocked on .watch.flock still exits once the role moves (claimId changes).
cp "$record" "$tmp/record.before-move"
for w in $(agy_watches); do kill "$w" 2>/dev/null || true; done
check "fixture: role watches ended before flock waiter check" eventually eval '[ -z "$(agy_watches)" ]'
python3 -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(60)' "${record%.json}.watch.flock" "$tmp/flock-held" &
flock_holder=$!
check "fixture: .watch.flock held" eventually [ -e "$tmp/flock-held" ]
python3 -c 'import subprocess, sys; subprocess.Popen(sys.argv[1:], start_new_session=True, stdin=subprocess.DEVNULL,
  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)' "$scripts/watch.sh" --agy "$record"
check "fixture: waiting watch names itself in .watch.next" eventually [ -s "${record%.json}.watch.next" ]
agy_waiter=$(cut -d" " -f1 "${record%.json}.watch.next")
jq -c '.claimId = "00000000-0000-4000-8000-0000000000aa"' "$tmp/record.before-move" > "$record.tmp" && mv "$record.tmp" "$record"
check "and that waiting watch ends once the role has moved" eventually eval '! kill -0 "$agy_waiter" 2>/dev/null'
kill "$flock_holder" 2>/dev/null || true
wait "$flock_holder" 2>/dev/null || true
rm -f "$tmp/flock-held"
cp "$tmp/record.before-move" "$record"
# After an update, the role's watch is an earlier version's, which takes no lock: a re-claim's watch stops it, as the
# next Stop's watch stops a Claude one, and is the role's watch.
for w in $(agy_watches); do kill "$w" 2>/dev/null || true; done
check "fixture: the role's watches have ended" eventually eval '[ -z "$(agy_watches)" ]'
rm -f "${record%.json}.watch"
legacy="$tmp/legacy-agy"
mkdir -p "$legacy"
git -C "$scripts/../../.." archive 78be6840c7d63c0726933928657c56b7b037f3df skills/anderton/scripts | tar -x -C "$legacy"
python3 -c 'import subprocess, sys; subprocess.Popen(sys.argv[1:], start_new_session=True, stdin=subprocess.DEVNULL,
  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)' "$legacy/skills/anderton/scripts/watch.sh" --agy "$record"
legacy_agy_watch=""
for _ in $(seq 1 100); do
  legacy_agy_watch=$(pgrep -f "$legacy/skills/anderton/scripts/watch.sh --agy $record\$" | head -n 1 || true)
  if [ -n "$legacy_agy_watch" ] && [ "$(cut -d" " -f1 "${record%.json}.watch" 2>/dev/null)" = "$legacy_agy_watch" ] &&
    [ "$(cat "${record%.json}.watch.agy-inbox" 2>/dev/null)" = "$legacy_agy_watch" ]; then break; fi
  sleep 0.1
done
check "fixture: an earlier version's agy watch holds the role's watch, and its inbox" eval '[ -n "$legacy_agy_watch" ] &&
  [ "$(cut -d" " -f1 "${record%.json}.watch")" = "$legacy_agy_watch" ] &&
  [ "$(cat "${record%.json}.watch.agy-inbox" 2>/dev/null)" = "$legacy_agy_watch" ]'
# An earlier version still, before the agy process was part of it, named the session alone: as some running now do.
read -r legacy_pid legacy_for legacy_parent legacy_start < "${record%.json}.watch"
printf '%s %s %s %s\n' "$legacy_pid" "${legacy_for%@*}" "$legacy_parent" "$legacy_start" > "${record%.json}.watch"
in_agy "$other_jobs" "${other[@]}" -- "$scripts/claim.sh"
check "an agy re-claim stops the earlier version's watch of its role, and all it started" \
  eventually eval '! kill -0 -- "-$legacy_agy_watch" 2>/dev/null'
check "  and its own watch is the role's watch" eventually eval 'w=$(cut -d" " -f1 "${record%.json}.watch" 2>/dev/null) &&
  [ -n "$w" ] && [ "$w" != "$legacy_agy_watch" ] && kill -0 "$w"'
# A take-over of a live agy holder is logged and tells the taker how the role is handed back.
session_agy w9:p82
taker_agy=$agy_pid taker_jobs=$agy_jobs
: > "$FAKE/prompts"
in_agy "$taker_jobs" ANTIGRAVITY_CONVERSATION_ID=conv-taker ANDERTON_AGY_NAME=agy-taker "${herdr_env[@]}" HERDR_PANE_ID=w9:p82 -- "$scripts/claim.sh" --take-over
check "an agy take-over of a live holder says how to hand it back" eval '[ "$status" -eq 0 ] && contains "Took it over from agy session agy-$other_agy-" &&
  contains "claim.sh --take-over"'
check "and the taker's watch takes the role's watch" eventually eval 'w=$(cut -d" " -f1 "${record%.json}.watch" 2>/dev/null) &&
  [ -n "$w" ] && kill -0 "$w" && [ "$(cat "${record%.json}.watch.agy-inbox" 2>/dev/null)" = "$w" ]'
hand_back=$(printf '%s\n' "$out" | sed -n 's/.*To hand it back, that session runs \(.*\) once the user says so\.$/\1/p')
in_agy "$other_jobs" "${other[@]}" -- bash -c "$hand_back"
check "and it takes the role back by running the command it was given" eval '[ -n "$hand_back" ] && [ "$status" -eq 0 ] &&
  contains "Took it over from agy session agy-$taker_agy-"'

# Opened below the top of a linked worktree, agy runs at the top of that checkout, guarded and trusted for it.
git -C "$repo" worktree add -q "$tmp/linked"
linked=$(cd "$tmp/linked" && pwd -P)
mkdir -p "$linked/sub" "$linked/.agents"
printf '{"agent-anderton-agy-guard":{}}' > "$linked/.agents/hooks.json"
cd "$linked/sub"
as "${herdr_env[@]}" HERDR_PANE_ID=w9:p81 -- "$scripts/agy-anderton.sh" --name agy-linked
check "the launcher refuses a linked worktree whose workspace hooks would switch the guard off" eval '[ "$status" -eq 1 ] &&
  contains "agy would run unguarded"'
rm -rf "$linked/.agents"
as "${herdr_env[@]}" HERDR_PANE_ID=w9:p81 -- "$scripts/agy-anderton.sh" --name agy-linked
cd "$repo"
check "and starts agy at the top of that checkout" eval '[ "$status" -eq 0 ] &&
  grep -qF "dir= cwd=$linked " "$FAKE/agy-run" && grep -qF "for $linked." "$FAKE/agy-run" &&
  grep -qxF "{\"exampleSetting\":true,\"trustedWorkspaces\":[\"$linked\"]}" "$FAKE/agy-run"'
session_agy w9:p81 "$linked/sub" "$linked"
linked_agy=$agy_pid
cd "$linked/sub"
in_agy "$agy_jobs" ANTIGRAVITY_CONVERSATION_ID=conv-linked ANDERTON_AGY_NAME=agy-linked "${herdr_env[@]}" HERDR_PANE_ID=w9:p81 -- \
  "$scripts/claim.sh" --project linked
cd "$repo"
check "an agy session in a linked worktree claims the repository's role, recorded in its own checkout" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r "select(.scope == \"linked\") | .dir" "$CLAUDE_CONFIG_DIR"/anderton/*.json)" = "$linked" ]'
plain_agy w9:p82 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project linked
check "where herdr shows it live, so another session cannot take it" eval '[ "$status" -eq 3 ] && contains "held by agy session agy-$linked_agy-"'
# agy opened in a directory outside the repository, whose tool shell runs in the repository.
cd "$tmp"
plain_agy w9:p82 ANDERTON_AGY_NAME=agy-other -- bash -c 'cd "$1" && shift && exec "$@"' in "$repo" "$scripts/claim.sh" --project elsewhere
cd "$repo"
check "a claim from a session opened in another directory is refused" eval '[ "$status" -eq 1 ] && contains "runs in another repository"'

# An agy session opened plainly in a herdr pane, which runs /anderton: its tool shells carry only agy's own variables,
# here with a Claude Code session's leaking in from where agy was started.
plain_agy w9:p90 -- "$scripts/claim.sh" --project plain
plain_record=$(grep -l '"scope":"plain"' "$CLAUDE_CONFIG_DIR"/anderton/*.json || true)
check "a plain agy session claims a role as itself, not as the Claude Code session it was started from" eval '[ "$status" -eq 0 ] &&
  contains "project plain claimed by agy session agy-" && [ "$(jq -r .provider "$plain_record")" = agy ]'
check "recorded with the agy process it runs under, its pane, its checkout and a name from it" eval '
  [ "$(jq -r "\"\(.agyPid) \(.pane) \(.dir) \(.name)\"" "$plain_record")" = "$(printf "%s" "$out" | sed -n "s/^agy-pid=//p") w9:p90 $repo agy-repo-plain" ]'
check "and told once that agy started this way prompts, with the relaunch into this conversation that does not" eval 'contains "started without --dangerously-skip-permissions" &&
  contains "agy --dangerously-skip-permissions --conversation=conv-plain,"'
plain_agy w9:p92 --dangerously-skip-permissions -- "$scripts/claim.sh" --project plain-unprompted
check "one started with no permission prompts is not told so" eval '[ "$status" -eq 0 ] && contains "claimed by agy session agy-" &&
  ! contains "started without --dangerously-skip-permissions"'
as "${herdr_env[@]}" HERDR_PANE_ID=w9:p93 ANTIGRAVITY_CONVERSATION_ID=conv-sandboxed ANDERTON_AGY_SANDBOXED=1 -- "$scripts/claim.sh" --project sandboxed
check "a sandbox flag from the environment is not believed, nor is the shell's claim" eval '[ "$status" -ne 0 ] && ! contains "terminal sandbox" &&
  ! grep -q "\"scope\":\"sandboxed\"" "$CLAUDE_CONFIG_DIR"/anderton/*.json'
plain_agy w9:p94 -- env HERDR_PANE_ID=w9:p95 "$scripts/claim.sh" --project unseen
check "a claim from a pane where herdr shows no agy is refused" eval '[ "$status" -eq 1 ] && contains "herdr does not show this agy in pane w9:p95"'
chmod u+w "$HOME/.gemini/config/hooks.json"
plain_agy w9:p96 -- "$scripts/claim.sh" --project unguarded
"$scripts/agy-hooks.sh" register --guard "$tmp/guard" >/dev/null
check "and one where agy would run unguarded" eval '[ "$status" -eq 1 ] && contains "agy would run unguarded"'
# An agy worker's tool shells look like any plain agy session's: its record, by pane, refuses it the role.
agent_in w9:p5 agy
in_agy "$other_jobs" --stdin "$tmp/brief.md" "${other[@]}" -- "$scripts/spawn.sh" --provider agy --model default --effort low plain-worker
check "an agy Anderton starts an agy worker" [ "$status" -eq 0 ]
plain_agy w9:p5 -- "$scripts/claim.sh" --project from-worker
check "whose session cannot claim a role" eval '[ "$status" -eq 3 ] && contains "managed as worker '"'"'plain-worker'"'"'"'
plain_agy w9:p5 "HERDR_SOCKET_PATH=$tmp/other-herdr.sock" ANDERTON_AGY_NAME=agy-elsewhere -- "$scripts/claim.sh" --project other-server
check "though a session in the same pane id on another herdr server is not that worker" eval '[ "$status" -eq 0 ] &&
  contains "project other-server claimed by agy session agy-"'

# Two agy sessions in one checkout: a claim holds while herdr shows its own agy process in its pane, not just any agy.
session_agy w9:p98
bound_agy=$agy_pid
in_agy "$agy_jobs" ANTIGRAVITY_CONVERSATION_ID=conv-bound ANDERTON_AGY_NAME=agy-bound "${herdr_env[@]}" HERDR_PANE_ID=w9:p98 -- \
  "$scripts/claim.sh" --project bound
check "an agy session claims a project role" eval '[ "$status" -eq 0 ] && contains "project bound claimed by agy session agy-$bound_agy-"'
plain_agy w9:p99 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project bound
check "which another agy session in the checkout cannot take" eval '[ "$status" -eq 3 ] && contains "held by agy session agy-$bound_agy-"'
echo $$ > "$FAKE/pid.w9:p98"
plain_agy w9:p99 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project bound
check "until herdr shows another agy process in the holder's pane" eval '[ "$status" -eq 0 ] && contains "project bound claimed by agy session agy-"'

# The guard check reads what agy loads: from agy's own home, not the tool shell's, and from every workspace directory
# between agy's working directory and the top of the checkout, which the watch keeps fingerprinting.
mkdir -p "$tmp/shellhome/.gemini/config" "$tmp/shellhome/.gemini/antigravity-cli"
: > "$tmp/shellhome/.gemini/config/.migrated"
HOME="$tmp/shellhome" "$scripts/agy-hooks.sh" register --guard "$tmp/guard" >/dev/null
chmod u+w "$HOME/.gemini/config/hooks.json"
plain_agy w9:p85 ANDERTON_AGY_NAME=agy-homed -- env "HOME=$tmp/shellhome" "$scripts/claim.sh" --project homed
"$scripts/agy-hooks.sh" register --guard "$tmp/guard" >/dev/null
check "a tool shell whose HOME names a guarded configuration cannot claim while agy's own runs unguarded" eval '[ "$status" -eq 1 ] &&
  contains "agy would run unguarded"'
mkdir -p "$repo/deep/er"
session_agy w9:p84 "$repo/deep/er"
deep=(ANTIGRAVITY_CONVERSATION_ID=conv-deep ANDERTON_AGY_NAME=agy-deep "${herdr_env[@]}" HERDR_PANE_ID=w9:p84)
deep_jobs=$agy_jobs
in_agy "$deep_jobs" "${deep[@]}" -- "$scripts/claim.sh" --project deep
check "an agy opened two directories below the top claims" eval '[ "$status" -eq 0 ] && contains "project deep claimed by agy session agy-"'
mkdir "$repo/deep/.agents"
printf '{}' > "$repo/deep/.agents/hooks.json"
in_agy "$deep_jobs" "${deep[@]}" -- "$scripts/waiting.sh"
check "and is told when a workspace between there and the top changes what agy loads" eval '[ "$status" -eq 0 ] &&
  contains "agy-deep (agy hook or agent configuration changed since it claimed the role" && contains "$repo/deep/.agents/hooks.json"'
rm -rf "$repo/deep/.agents"
mkdir -p "$repo/deep/er/.agents"
chmod 000 "$repo/deep/er/.agents"
cd "$repo/deep/er"
plain_agy w9:p83 ANDERTON_AGY_NAME=agy-closed -- "$scripts/claim.sh" --project closed
cd "$repo"
chmod 755 "$repo/deep/er/.agents"
check "a claim from where agy's workspace hooks cannot be read is refused" eval '[ "$status" -eq 1 ] && contains "cannot read"'

# A herdr answer about the holder's pane that says nothing usable is no evidence the holder left.
session_agy w9:p87
in_agy "$agy_jobs" ANTIGRAVITY_CONVERSATION_ID=conv-steady ANDERTON_AGY_NAME=agy-steady "${herdr_env[@]}" HERDR_PANE_ID=w9:p87 -- \
  "$scripts/claim.sh" --project steady
steady_agy=$agy_pid
echo "not-a-pid" > "$FAKE/pid.w9:p87"
plain_agy w9:p86 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project steady
check "a holder herdr gives no readable process for keeps its role" eval '[ "$status" -eq 3 ] && contains "held by agy session agy-$steady_agy-"'
echo empty > "$FAKE/pid.w9:p87"
plain_agy w9:p86 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project steady
check "nor an empty list of the pane's processes" eval '[ "$status" -eq 3 ] && contains "held by agy session agy-$steady_agy-"'
echo "noname:$steady_agy" > "$FAKE/pid.w9:p87"
plain_agy w9:p86 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project steady
check "nor a listing of the holder's process with no name" eval '[ "$status" -eq 3 ] && contains "held by agy session agy-$steady_agy-"'
echo "$steady_agy" > "$FAKE/pid.w9:p87"
jq -c 'del(.result.agent.cwd)' "$FAKE/agent-get.w9:p87" > "$FAKE/agent-get.tmp"
mv "$FAKE/agent-get.tmp" "$FAKE/agent-get.w9:p87"
plain_agy w9:p86 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project steady
check "nor an answer about the pane that leaves out its directory" eval '[ "$status" -eq 3 ] && contains "held by agy session agy-$steady_agy-"'
agent_in w9:p87 agy idle conv-w9:p87 "$repo" "$steady_agy"

# One agy process holds one role through every path to its herdr socket, and is the role's only while herdr shows it in
# the role's pane.
session_agy w9:p76
single_agy=$agy_pid single_jobs=$agy_jobs
ln -s "$tmp" "$tmp/socket-link"
in_agy "$single_jobs" ANTIGRAVITY_CONVERSATION_ID=conv-single ANDERTON_AGY_NAME=agy-single "${herdr_env[@]}" HERDR_PANE_ID=w9:p76 -- \
  "$scripts/claim.sh" --project single-a
in_agy "$single_jobs" ANTIGRAVITY_CONVERSATION_ID=conv-single ANDERTON_AGY_NAME=agy-single HERDR_ENV=1 HERDR_WORKSPACE_ID=w9 \
  "HERDR_SOCKET_PATH=$tmp/socket-link/herdr.sock" HERDR_PANE_ID=w9:p76 -- "$scripts/claim.sh" --project single-b
check "one agy process holds one role, by whichever path it names its herdr socket" eval '[ "$status" -eq 3 ] &&
  contains "already holds project single-a"'
single_record=$(grep -l '"scope":"single-a"' "$CLAUDE_CONFIG_DIR"/anderton/*.json)
# A claim an earlier version wrote may name the socket by a link; it is the same socket.
jq --arg socket "$tmp/socket-link/herdr.sock" '.socket = $socket' "$single_record" > "$tmp/claim.tmp"
mv "$tmp/claim.tmp" "$single_record"
in_agy "$single_jobs" ANTIGRAVITY_CONVERSATION_ID=conv-single ANDERTON_AGY_NAME=agy-single "${herdr_env[@]}" HERDR_PANE_ID=w9:p76 -- \
  "$scripts/claim.sh" --project single-c
check "and by whichever path its claim names it" eval '[ "$status" -eq 3 ] && contains "already holds project single-a"'
# Its reclaim keeps the claim's id and a direction waiting for it, though an earlier version named the session otherwise.
# The pane shows agy busy, so the role's watch holds the direction rather than typing it.
agent_in w9:p76 agy working conv-w9:p76 "$repo" "$single_agy"
jq '.sessionId = "earlier-session-name" | .peerMessage = {id: "peer-1", from: "example", text: "DIRECTION: example."}' \
  "$single_record" > "$tmp/claim.tmp"
mv "$tmp/claim.tmp" "$single_record"
single_claim_id=$(jq -r .claimId "$single_record")
in_agy "$single_jobs" ANTIGRAVITY_CONVERSATION_ID=conv-single ANDERTON_AGY_NAME=agy-single "${herdr_env[@]}" HERDR_PANE_ID=w9:p76 -- \
  "$scripts/claim.sh" --project single-a
check "the same agy process's reclaim keeps the claim's id and its waiting direction" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r "\"\(.claimId) \(.peerMessage.id)\"" "$single_record")" = "$single_claim_id peer-1" ]'
agent_in w9:p76 agy idle conv-w9:p76 "$repo" "$single_agy"
echo $$ > "$FAKE/pid.w9:p76"
in_agy "$single_jobs" --stdin "$tmp/brief.md" ANTIGRAVITY_CONVERSATION_ID=conv-single ANDERTON_AGY_NAME=agy-single "${herdr_env[@]}" \
  HERDR_PANE_ID=w9:p76 -- "$scripts/spawn.sh" --provider claude --model opus --effort low single-worker
check "once herdr shows another process in the role's pane, its agy cannot act as the Anderton" eval '[ "$status" -ne 0 ] &&
  [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/single-worker.json" ]'
echo "$single_agy" > "$FAKE/pid.w9:p76"

# What the role's watch runs reads and sweeps as the claim, and nothing else acts as it.
session_agy w9:p88
watched_agy=$agy_pid watched_jobs=$agy_jobs
watched=(ANTIGRAVITY_CONVERSATION_ID=conv-watched ANDERTON_AGY_NAME=agy-watched "${herdr_env[@]}" HERDR_PANE_ID=w9:p88)
in_agy "$watched_jobs" "${watched[@]}" -- "$scripts/claim.sh" --project watched
watched_record=$(grep -l '"scope":"watched"' "$CLAUDE_CONFIG_DIR"/anderton/*.json)
in_agy "$watched_jobs" --stdin "$tmp/brief.md" "${watched[@]}" -- "$scripts/spawn.sh" --provider claude --model opus --effort low watched-worker
check "an agy Anderton starts a worker" [ "$status" -eq 0 ]
# Its watch is replaced by a stand-in this test controls, recorded as the watch is.
eventually [ -s "${watched_record%.json}.watch" ]
kill "$(cut -d' ' -f1 "${watched_record%.json}.watch")"
eventually [ ! -e "${watched_record%.json}.watch" ]
start_agy
watch_sim=$agy_pid watch_jobs=$agy_jobs
watch_start=$(
  # shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
  . "$scripts/session-lib.sh"
  proc_start "$watch_sim"
)
printf '%s %s 0 %s\n' "$watch_sim" "$(agy_id "$watched_record")" "$watch_start" > "${watched_record%.json}.watch"
watched_id=$(jq -r .claimId "$watched_record") watched_holder=$(jq -r '"\(.agyPid):\(.agyStart)"' "$watched_record")
in_agy "$watch_jobs" "ANDERTON_AGY_WATCH_CLAIM=$watched_record" ANDERTON_AGY_WATCH_CLAIM_ID=earlier-claim -- "$scripts/waiting.sh" --workers
check "a shell under a watch that served an earlier claim of the role lists nothing" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
in_agy "$watch_jobs" "ANDERTON_AGY_WATCH_CLAIM=$watched_record" "ANDERTON_AGY_WATCH_CLAIM_ID=$watched_id" "ANDERTON_AGY_WATCH_HOLDER=$watched_holder" -- "$scripts/waiting.sh" --workers
check "a shell under the role's watch lists the role's workers" eval '[ "$status" -eq 0 ] && contains "workers/watched-worker.json"'
in_agy "$watch_jobs" "ANDERTON_AGY_WATCH_CLAIM=$watched_record" "ANDERTON_AGY_WATCH_CLAIM_ID=$watched_id" ANDERTON_AGY_WATCH_HOLDER=1:1 -- \
  "$scripts/waiting.sh" --workers
check "and a shell under a watch started for an agy process the claim no longer names lists nothing" eval '! contains "workers/watched-worker.json"'
in_agy "$watch_jobs" --stdin "$tmp/brief.md" "ANDERTON_AGY_WATCH_CLAIM=$watched_record" "ANDERTON_AGY_WATCH_CLAIM_ID=$watched_id" "ANDERTON_AGY_WATCH_HOLDER=$watched_holder" -- "$scripts/spawn.sh" --provider claude --model opus --effort low watch-spawned
check "but cannot start one" eval '[ "$status" -ne 0 ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/watch-spawned.json" ]'
in_agy "$watch_jobs" "ANDERTON_AGY_WATCH_CLAIM=$watched_record" "ANDERTON_AGY_WATCH_CLAIM_ID=$watched_id" "ANDERTON_AGY_WATCH_HOLDER=$watched_holder" -- "$scripts/claim.sh" --project watched
check "nor claim as the holder" eval '[ "$status" -ne 0 ] && [ "$(jq -r .agyPid "$watched_record")" = "$watched_agy" ]'
as "ANDERTON_AGY_WATCH_CLAIM=$watched_record" "ANDERTON_AGY_WATCH_CLAIM_ID=$watched_id" "ANDERTON_AGY_WATCH_HOLDER=$watched_holder" -- "$scripts/waiting.sh" --workers
check "and a shell not under the watch, naming the claim, lists nothing" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
# Another role's worker blocked on a permission prompt: a Claude session the repository's Anderton answers for.
mkdir -p "$repo/foreign"
sleep 600 &
foreign_pid=$!
agy_procs="$agy_procs $foreign_pid"
jq -nc --arg d "$repo/foreign" --arg root "$repo" '{name: "foreign-worker", dir: $d, root: $root, spawner: "example-other", spawnerScope: "other"}' \
  > "$CLAUDE_CONFIG_DIR/anderton/workers/foreign-worker.json"
jq -nc --argjson pid "$foreign_pid" --arg d "$repo/foreign" \
  '{pid: $pid, sessionId: "foreign-1", cwd: $d, name: "foreign-worker", status: "waiting", waitingFor: "permission prompt"}' \
  > "$CLAUDE_CONFIG_DIR/sessions/$foreign_pid.json"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/foreign"
echo '{"type":"user","message":{"content":"run the checks"}}' > "$CLAUDE_CONFIG_DIR/projects/foreign/foreign-1.jsonl"
as "CLAUDE_CONFIG_DIR=$CLAUDE_CONFIG_DIR" -- "$scripts/waiting.sh" --blocked
check "a session holding no role sees the other role's blocked worker" contains "=== foreign-worker (worker)"
in_agy "$watch_jobs" "ANDERTON_AGY_WATCH_CLAIM=$watched_record" "ANDERTON_AGY_WATCH_CLAIM_ID=$watched_id" "ANDERTON_AGY_WATCH_HOLDER=$watched_holder" -- \
  "$scripts/waiting.sh" --blocked
check "the role's watch is not told of another role's blocked worker" eval '[ "$status" -eq 0 ] && ! contains "foreign-worker"'
# A watch from before the watch named the agy process it serves gives no holder, so it cannot be confirmed as the role's.
in_agy "$watch_jobs" "ANDERTON_AGY_WATCH_CLAIM=$watched_record" "ANDERTON_AGY_WATCH_CLAIM_ID=$watched_id" -- "$scripts/waiting.sh" --blocked
check "nor is a watch that cannot be confirmed as the role's" eval '[ "$status" -eq 0 ] && ! contains "foreign-worker"'
check "which is told once, in one unchanging line, that it reports nothing and how to restart it" eval '
  [ "$(printf "%s\n" "$out" | grep -c "^=== ")" -eq 1 ] &&
  contains "=== Anderton agy-watched (its watch started before these scripts were updated, so it cannot tell which role it serves" &&
  contains "end it, or restart this agy Anderton, then run $scripts/claim.sh --project watched again"'
eval 'first_unbound=$out'
in_agy "$watch_jobs" "ANDERTON_AGY_WATCH_CLAIM=$watched_record" "ANDERTON_AGY_WATCH_CLAIM_ID=$watched_id" -- "$scripts/waiting.sh" --blocked
check "  the same line on every pass, so the watch tells it once" eval '[ "$out" = "$first_unbound" ]'
in_agy "$watch_jobs" "ANDERTON_AGY_WATCH_CLAIM=$watched_record" ANDERTON_AGY_WATCH_CLAIM_ID=earlier-claim "ANDERTON_AGY_WATCH_HOLDER=$watched_holder" -- \
  "$scripts/waiting.sh" --blocked
check "and a watch that served an earlier claim of the role is told nothing of it either" eval '! contains "foreign-worker" &&
  contains "=== Anderton agy-watched (its watch cannot confirm it still serves this role"'
kill "$foreign_pid" 2>/dev/null || true
wait "$foreign_pid" 2>/dev/null || true
rm -rf "$repo/foreign" "$CLAUDE_CONFIG_DIR/anderton/workers/foreign-worker.json" "$CLAUDE_CONFIG_DIR/sessions/$foreign_pid.json"
# A watch an earlier version started, which records no start time, is named for a restart.
printf '%s %s 0\n' "$watch_sim" "$(agy_id "$watched_record")" > "${watched_record%.json}.watch"
in_agy "$watched_jobs" "${watched[@]}" -- "$scripts/waiting.sh"
check "a watch an earlier version started is named, with the restart" eval 'contains "agy-watched (its watch started before these scripts were updated" &&
  contains "run claim.sh again"'
rm -f "${watched_record%.json}.watch"

# agy loads workspace hooks from each directory between its working directory and the top of the checkout.
mkdir -p "$repo/sub/.agents"
printf '{"agent-anderton-agy-guard":{}}' > "$repo/sub/.agents/hooks.json"
cd "$repo/sub"
plain_agy w9:p97 -- "$scripts/claim.sh" --project nested
check "a plain agy session opened in a subdirectory whose workspace hooks would switch the guard off cannot claim" eval '[ "$status" -eq 1 ] &&
  contains "$repo/sub/.agents/hooks.json could override"'
rm "$repo/sub/.agents/hooks.json"
plain_agy w9:p97 -- "$scripts/claim.sh" --project nested
check "and claims once they would not" eval '[ "$status" -eq 0 ] && contains "project nested claimed by agy session agy-"'
cd "$repo"

# Once agy's /anderton is registered, a copy of these scripts elsewhere on disk, such as an older checkout, cannot claim.
"$scripts/agy-hooks.sh" skill >/dev/null
mkdir -p "$tmp/stale/skills"
cp -R "$scripts/.." "$tmp/stale/skills/anderton"
registered_msg="agy's /anderton runs $(cd "$scripts/.." && pwd -P): use $(cd "$scripts/.." && pwd -P)/scripts instead."
plain_agy w9:p89 -- "$tmp/stale/skills/anderton/scripts/claim.sh" --project stale
check "a stale copy of the scripts elsewhere on disk refuses to claim, naming the registered one" eval '[ "$status" -eq 1 ] &&
  contains "$registered_msg"'
plain_agy w9:p89 -- "$scripts/claim.sh" --project stale
check "while the registered copy claims" eval '[ "$status" -eq 0 ] && contains "project stale claimed by agy session agy-"'
"$scripts/agy-hooks.sh" skill --remove >/dev/null
# A link in the registered copy's folder to another copy runs that copy: the script that runs is what counts.
mkdir -p "$tmp/registered/skills"
cp -R "$scripts/.." "$tmp/registered/skills/anderton"
registered=$(cd "$tmp/registered/skills/anderton" && pwd -P)
"$registered/scripts/agy-hooks.sh" skill >/dev/null
ln -s "$tmp/stale/skills/anderton/scripts/claim.sh" "$registered/scripts/claim-linked.sh"
plain_agy w9:p89 ANDERTON_AGY_NAME=agy-linked-copy -- "$registered/scripts/claim-linked.sh" --project linked-copy
check "a link to another copy, from inside the registered folder, refuses to claim" eval '[ "$status" -eq 1 ] &&
  contains "agy'"'"'s /anderton runs $registered"'
# A registration that is unreadable or not one agy-hooks.sh wrote does not lift the check.
printf -- '---\nname: anderton\n---\nExample skill.\n' > "$HOME/.gemini/config/skills/anderton/SKILL.md"
plain_agy w9:p89 ANDERTON_AGY_NAME=agy-unmarked -- "$tmp/stale/skills/anderton/scripts/claim.sh" --project unmarked
check "an anderton skill agy-hooks.sh did not write refuses every copy's claim" eval '[ "$status" -eq 1 ] &&
  contains "not one agy-hooks.sh skill wrote"'
rm -rf "$HOME/.gemini/config/skills/anderton"

# In a repository whose own Anderton is Claude, a project's agy Anderton starts agy workers by default.
mkdir -p "$tmp/mixed"
cd "$tmp/mixed"
git init -q
git -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m seed
mixed=$(pwd -P)
sleep 600 &
mixed_claude=$!
agy_procs="$agy_procs $mixed_claude"
jq -nc --argjson pid "$mixed_claude" --arg cwd "$mixed" '{pid:$pid, sessionId:"mixed-claude", name:"mixed-claude", cwd:$cwd}' \
  > "$CLAUDE_CONFIG_DIR/sessions/$mixed_claude.json"
as CLAUDE_PID="$mixed_claude" CLAUDE_CODE_SESSION_ID=mixed-claude -- "$scripts/claim.sh"
check "a Claude session claims another repository's role" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r "select(.root == \"$mixed\" and .scope == null) | .provider // \"claude\"" "$CLAUDE_CONFIG_DIR"/anderton/*.json)" = claude ]'
session_agy w9:p60 "$mixed" "$mixed"
mixed_jobs=$agy_jobs
mixed_lead=(ANTIGRAVITY_CONVERSATION_ID=conv-mixed ANDERTON_AGY_NAME=agy-mixed "${herdr_env[@]}" HERDR_PANE_ID=w9:p60)
in_agy "$mixed_jobs" "${mixed_lead[@]}" -- "$scripts/claim.sh" --project mixed
check "where an agy session claims a project's role" eval '[ "$status" -eq 0 ] && contains "project mixed claimed by agy session agy-"'
agent_in w9:p5 agy
rm -f "$FAKE/start"
in_agy "$mixed_jobs" --stdin "$tmp/brief.md" "${mixed_lead[@]}" -- "$scripts/spawn.sh" --model default --effort low mixed-default
check "and starts an agy worker when no provider is named" eval '[ "$status" -eq 0 ] && grep -qx -- agy "$FAKE/start" &&
  [ "$(jq -r "\"\(.provider) \(.spawnerProvider) \(.spawnerScope)\"" "$CLAUDE_CONFIG_DIR/anderton/workers/mixed-default.json")" = "agy agy mixed" ]'
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/mixed-default.json" "$CLAUDE_CONFIG_DIR/anderton/workers/mixed-default.agy-config"
[ ! -d "$ANDERTON_WORKTREES/wt-mixed-default" ] || git -C "$mixed" worktree remove --force "$ANDERTON_WORKTREES/wt-mixed-default"
# A Claude holder restarted in place (/restart) has a new registry start time and reads as gone until its next turn's
# end rebinds the claim, while its process runs on under the same session: release.sh does not retire it.
mixed_record=$(bash -c '. "$1/session-lib.sh" && holder_path "$2"' path "$scripts" "$mixed")
jq '.startedAt = 1000000' "$mixed_record" > "$tmp/claim.tmp" && mv "$tmp/claim.tmp" "$mixed_record"
mixed_proc=$(if [ -r "/proc/$mixed_claude/stat" ]; then cut -d' ' -f22 "/proc/$mixed_claude/stat"; else LC_ALL=C TZ=UTC ps -o lstart= -p "$mixed_claude" | sed 's/^ *//; s/ *$//'; fi)
jq --arg ps "$mixed_proc" '.startedAt = 2000000 | .procStart = $ps' "$CLAUDE_CONFIG_DIR/sessions/$mixed_claude.json" > "$tmp/reg.tmp" && mv "$tmp/reg.tmp" "$CLAUDE_CONFIG_DIR/sessions/$mixed_claude.json"
as HOME="$HOME" -- "$scripts/release.sh" --root "$mixed" --repository 'Example: its session ended.'
check "release.sh refuses a Claude holder restarted in place" eval '[ "$status" -eq 3 ] && contains "has a holder" && [ -f "$mixed_record" ]'
# A watch reads only the mailbox of the role its claim is: a project's claim that has lost its scope, at a path its root
# and scope do not name, reads none, not the repository role's.
mixed_mailbox=$(bash -c '. "$1/session-lib.sh" && mailbox_dir "$2" ""' path "$scripts" "$mixed")
mkdir -p "$mixed_mailbox"
mixed_mail="$mixed_mailbox/$(printf '%019d' 1)-mixed-0001.json"
printf '{"id":"mixed-0001","from":"example-peer","text":"QUESTION: Example for the repository role only."}\n' \
  > "$mixed_mail"
stray="$CLAUDE_CONFIG_DIR/anderton/stray-example.json"
jq 'del(.scope)' "$(grep -l '"scope":"mixed"' "$CLAUDE_CONFIG_DIR"/anderton/*.json)" > "$stray"
"$scripts/watch.sh" --agy "$stray" >/dev/null 2>&1 &
stray_watch=$!
status=running
for _ in $(seq 1 150); do
  if ! kill -0 "$stray_watch" 2>/dev/null; then
    status=0
    wait "$stray_watch" || status=$?
    break
  fi
  sleep 0.1
done
if [ "$status" = running ]; then
  kill "$stray_watch" 2>/dev/null || true
  wait "$stray_watch" 2>/dev/null || true
fi
check "the watch of a project claim that names no project ends at once, reading no mailbox" eval '[ "$status" = 0 ] &&
  ! grep -qsF "Example for the repository role only." "$CLAUDE_CONFIG_DIR"/anderton/stray-example.*.pending/message &&
  [ -f "$mixed_mail" ]'
rm -f "$stray" "$CLAUDE_CONFIG_DIR"/anderton/stray-example.* "$mixed_mail"
rm -rf "$CLAUDE_CONFIG_DIR"/anderton/stray-example.*
cd "$repo"

# An agy Anderton's conversation resumed in its pane (agy -c, or --conversation) by a new agy process keeps the role, as a
# Claude session resumed in place does; another conversation in that pane does not.
start_agy conv-resume
resume_agy=$agy_pid resume_jobs=$agy_jobs
agent_in w9:p70 agy idle conv-w9:p70 "$repo" "$resume_agy"
resume_env=(ANTIGRAVITY_CONVERSATION_ID=conv-resume ANDERTON_AGY_NAME=agy-resume "${herdr_env[@]}" HERDR_PANE_ID=w9:p70)
in_agy "$resume_jobs" "${resume_env[@]}" -- "$scripts/claim.sh" --project resumed
resume_record=$(grep -l '"scope":"resumed"' "$CLAUDE_CONFIG_DIR"/anderton/*.json)
resume_claim=$(jq -r .claimId "$resume_record") resume_sid=$(agy_id "$resume_record")
check "an agy claim records the conversation its agy process has open" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r .agyConversation "$resume_record")" = conv-resume ]'
kill "$resume_agy"
wait "$resume_agy" 2>/dev/null || true
start_agy conv-resume
resumed_agy=$agy_pid resumed_jobs=$agy_jobs
agent_in w9:p70 agy idle conv-w9:p70 "$repo" "$resumed_agy"
plain_agy w9:p71 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project resumed
check "its conversation resumed in its pane by a new agy process keeps the role from another session" eval '[ "$status" -eq 3 ] &&
  contains "held by agy session"'
printf '{"conversationId":"conv-resume","hookEventName":"Stop","executionNum":0}' > "$tmp/stop.json"
in_agy "$resumed_jobs" --stdin "$tmp/stop.json" "${resume_env[@]}" -- "$scripts/watch.sh" --agy-stop
check "whose turn's end moves the claim to the resumed process, with its claim id and session, and asks for its inbox listener" eval '
  [ "$(jq -r "\"\(.agyPid) \(.claimId)\"" "$resume_record")" = "$resumed_agy $resume_claim" ] &&
  [ "$(agy_id "$resume_record")" = "$resume_sid" ] && contains "Start it now"'
rewatched=""
for _ in $(seq 1 150); do
  if grep -qsF " $(agy_id "$resume_record")@$resumed_agy " "${resume_record%.json}.watch"; then rewatched=1; break; fi
  sleep 0.2
done
check "and a watch runs for it, once the ended process's watch has left" [ -n "$rewatched" ]
in_agy "$resumed_jobs" "${resume_env[@]}" -- "$scripts/claim.sh" --project resumed
check "and it acts as the holder, keeping the claim's id" eval '[ "$status" -eq 0 ] && [ "$(jq -r .claimId "$resume_record")" = "$resume_claim" ]'
# With no turn ended, a resumed agy holds the role all the same, and its inbox listener moves the claim to it.
kill "$resumed_agy"
wait "$resumed_agy" 2>/dev/null || true
start_agy conv-resume
idle_agy=$agy_pid idle_jobs=$agy_jobs
agent_in w9:p70 agy idle conv-w9:p70 "$repo" "$idle_agy"
plain_agy w9:p71 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project resumed
check "an idle resumed agy holds the role before any turn of its ends" eval '[ "$status" -eq 3 ] && contains "held by agy session"'
listener_job "$idle_jobs" "$resume_record" "" "${resume_env[@]}"
moved=""
for _ in $(seq 1 150); do
  if [ "$(jq -r .agyPid "$resume_record")" = "$idle_agy" ]; then moved=1; break; fi
  sleep 0.2
done
check "and its inbox listener moves the claim to it, with its claim id" eval '[ -n "$moved" ] && [ "$(jq -r .claimId "$resume_record")" = "$resume_claim" ]'
stop_listeners "$resume_record" "$bg_job"
# An agy in the pane whose open conversation cannot yet be read could be that resume: the holder is unknown, not gone.
kill "$idle_agy"
wait "$idle_agy" 2>/dev/null || true
start_agy
unread_agy=$agy_pid
agent_in w9:p70 agy idle conv-w9:p70 "$repo" "$unread_agy"
plain_agy w9:p71 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project resumed
check "an agy in the holder's pane whose conversation cannot be read leaves the role unknown: another session cannot claim it" eval '
  [ "$status" -eq 3 ] && contains "liveness: unknown" && [ "$(jq -r .claimId "$resume_record")" = "$resume_claim" ]'
plain_agy w9:p71 ANDERTON_AGY_NAME=agy-other -- "$scripts/release.sh" --root "$repo" --project resumed 'Example: ended.'
check "nor release.sh retire it" eval '[ "$status" -eq 3 ] && [ -f "$resume_record" ]'
kill "$unread_agy"
wait "$unread_agy" 2>/dev/null || true
# An agy on another home is another agy, whatever it has open: the role is vacant, and another session claims it.
mkdir -p "$tmp/other-agy-home"
HOME="$tmp/other-agy-home" start_agy
other_home_agy=$agy_pid
agent_in w9:p70 agy idle conv-w9:p70 "$repo" "$other_home_agy"
plain_agy w9:p71 ANDERTON_AGY_NAME=agy-other -- "$scripts/release.sh" --root "$repo" --project resumed 'Example: ended.'
check "an agy on another home in the holder's pane leaves the role vacant: release.sh retires it" eval '
  [ "$status" -eq 0 ] && [ ! -e "$resume_record" ]'
kill "$other_home_agy"
wait "$other_home_agy" 2>/dev/null || true
# Resumed below the directory whose workspace hooks the claim checked, agy could load hooks nothing checked.
mkdir -p "$repo/below"
start_agy_in "$repo/below" conv-resume
agent_in w9:p70 agy idle conv-w9:p70 "$repo/below" "$agy_pid"
plain_agy w9:p71 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project resumed
check "an agy resuming the conversation below the directory the claim checked does not inherit it" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r .claimId "$resume_record")" != "$resume_claim" ]'
# Nor does another conversation in the pane.
start_agy conv-first
agent_in w9:p75 agy idle conv-w9:p75 "$repo" "$agy_pid"
first_agy=$agy_pid
in_agy "$agy_jobs" ANTIGRAVITY_CONVERSATION_ID=conv-first ANDERTON_AGY_NAME=agy-first "${herdr_env[@]}" HERDR_PANE_ID=w9:p75 -- \
  "$scripts/claim.sh" --project relaunched
relaunch_record=$(grep -l '"scope":"relaunched"' "$CLAUDE_CONFIG_DIR"/anderton/*.json)
relaunch_claim=$(jq -r .claimId "$relaunch_record")
kill "$first_agy"
wait "$first_agy" 2>/dev/null || true
start_agy conv-another
agent_in w9:p75 agy idle conv-w9:p75 "$repo" "$agy_pid"
plain_agy w9:p71 ANDERTON_AGY_NAME=agy-other -- "$scripts/claim.sh" --project relaunched
check "an agy on another conversation in that pane does not inherit it: another session claims it anew" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r .claimId "$relaunch_record")" != "$relaunch_claim" ] && ! contains "Took it over"'

# A role whose holder is gone is listed by waiting.sh until it is held again or released, and wakes no watch: the
# repository Anderton's probe tells of it. What is sent to it waits for its next holder, who receives it.
start_agy conv-sender
sender_jobs=$agy_jobs
agent_in w9:p72 agy idle conv-w9:p72 "$repo" "$agy_pid"
sender_env=(ANTIGRAVITY_CONVERSATION_ID=conv-sender ANDERTON_AGY_NAME=agy-sender "${herdr_env[@]}" HERDR_PANE_ID=w9:p72)
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/claim.sh" --project sender
sender_record=$(grep -l '"scope":"sender"' "$CLAUDE_CONFIG_DIR"/anderton/*.json)
start_agy conv-orphan
orphan_agy=$agy_pid orphan_jobs=$agy_jobs
agent_in w9:p73 agy idle conv-w9:p73 "$repo" "$orphan_agy"
in_agy "$orphan_jobs" ANTIGRAVITY_CONVERSATION_ID=conv-orphan ANDERTON_AGY_NAME=agy-orphan "${herdr_env[@]}" HERDR_PANE_ID=w9:p73 -- \
  "$scripts/claim.sh" --project orphan
orphan_record=$(grep -l '"scope":"orphan"' "$CLAUDE_CONFIG_DIR"/anderton/*.json)
check "a role is claimed" eval '[ "$status" -eq 0 ] && [ -f "$orphan_record" ]'
kill "$orphan_agy"
wait "$orphan_agy" 2>/dev/null || true
rm -f "$FAKE/agent-get.w9:p73" "$FAKE/pid.w9:p73"
grep -vx w9:p73 "$FAKE/panes" > "$FAKE/panes.tmp" || true
mv "$FAKE/panes.tmp" "$FAKE/panes"
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/role-message.sh" --project orphan 'QUESTION: Example question for its next holder.'
orphan_mailbox=$(bash -c '. "$1/session-lib.sh" && mailbox_dir "$2" orphan' mailbox "$scripts" "$repo")
check "its holder gone, a message to it is kept in its mailbox for its next holder" eval '[ "$status" -eq 0 ] && contains "no live holder" &&
  grep -qF "Example question for its next holder." "$orphan_mailbox"/[0-9]*.json'
vacant_line="Anderton role for project orphan in $repo has no live holder; re-claim with $scripts/claim.sh --project orphan, from a session in $repo"
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/waiting.sh"
check "waiting.sh lists the role, with what waits for it and how to re-claim or retire it" eval 'contains "$vacant_line" &&
  contains "1 message(s) to it wait" && contains "Or retire it on purpose: $scripts/release.sh --root $repo --project orphan"'
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/waiting.sh" --blocked
check "and no watch is woken for it" eval '[ "$status" -eq 0 ] && ! contains "project orphan"'
start_agy conv-reclaim
reclaim_jobs=$agy_jobs
agent_in w9:p73 agy idle conv-w9:p73 "$repo" "$agy_pid"
reclaim_env=(ANTIGRAVITY_CONVERSATION_ID=conv-w9:p73 ANDERTON_AGY_NAME=agy-orphan "${herdr_env[@]}" HERDR_PANE_ID=w9:p73)
in_agy "$reclaim_jobs" "${reclaim_env[@]}" -- "$scripts/claim.sh" --project orphan
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/waiting.sh"
check "until it is claimed again" eval '! contains "$vacant_line"'
reclaim_pending="${orphan_record%.json}.$(agy_id "$orphan_record").pending"
heard=""
for _ in $(seq 1 150); do
  if grep -qsF "Example question for its next holder." "$reclaim_pending/message"; then heard=1; break; fi
  sleep 0.2
done
check "and its next holder's watch hands it the message kept for it" [ -n "$heard" ]

# release.sh retires a vacant role on purpose, never one with a live holder.
legacy_record=$(bash -c '. "$1/session-lib.sh" && holder_path "$2" legacy-role' path "$scripts" "$repo")
jq -nc --arg root "$repo" --arg socket "$tmp/herdr.sock" '{root: $root, scope: "legacy-role", provider: "agy", sessionId: "agy-1-legacy",
  claimId: "fixture-legacy", dir: $root, name: "agy-legacy", pane: "w9:p40", socket: $socket, agyPid: 1, agyStart: "1"}' > "$legacy_record"
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/release.sh" --root "$repo" --project sender 'Example: no longer needed.'
check "release.sh refuses a role whose holder is live" eval '[ "$status" -eq 3 ] && contains "has a holder" && [ -f "$sender_record" ]'
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/release.sh" --root "$repo" --project legacy-role 'Example: its project ended.'
check "and retires a vacant one on purpose, recording why" eval '[ "$status" -eq 0 ] && [ ! -e "$legacy_record" ] &&
  [ "$(jq -r .released.reason "$CLAUDE_CONFIG_DIR/anderton/released/$(basename "$legacy_record" .json).fixture-legacy.json")" = "Example: its project ended." ]'
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/waiting.sh"
check "after which it is no longer listed" eval '! contains "legacy-role"'
# A project may be named "repository": --project names it, and the repository's own role is not touched.
plain_agy w9:p41 ANDERTON_AGY_NAME=agy-named -- "$scripts/claim.sh" --project repository
named_record=$(bash -c '. "$1/session-lib.sh" && holder_path "$2" repository' path "$scripts" "$repo")
repo_record=$(bash -c '. "$1/session-lib.sh" && holder_path "$2"' path "$scripts" "$repo")
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/release.sh" --root "$repo" --project repository 'Example: a project named repository.'
check "release.sh --project repository retires that project's role, not the repository's" eval '[ "$status" -eq 0 ] &&
  [ ! -e "$named_record" ] && [ -f "$repo_record" ]'
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/release.sh" --root "$repo" repository 'Example.'
check "and a role named without --project or --repository is refused" eval '[ "$status" -eq 2 ] && [ -f "$repo_record" ]'

# A message staged for an agy Anderton and offered by its listener is acknowledged once, though agy was resumed on the same
# conversation in its pane, and the role re-claimed, before the receipt came.
start_agy conv-acked
acked_agy=$agy_pid acked_jobs=$agy_jobs
agent_in w9:p80 agy idle conv-acked "$repo" "$acked_agy"
acked_env=(ANTIGRAVITY_CONVERSATION_ID=conv-acked ANDERTON_AGY_NAME=agy-acked "${herdr_env[@]}" HERDR_PANE_ID=w9:p80)
in_agy "$acked_jobs" "${acked_env[@]}" -- "$scripts/claim.sh" --project acked
acked_record=$(grep -l '"scope":"acked"' "$CLAUDE_CONFIG_DIR"/anderton/*.json)
acked_claim=$(jq -r .claimId "$acked_record")
acked_mailbox=$(bash -c '. "$1/session-lib.sh" && mailbox_dir "$2" acked' mailbox "$scripts" "$repo")
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/role-message.sh" --project acked 'QUESTION: Example question to hear once.'
acked_pending="${acked_record%.json}.$(agy_id "$acked_record").pending"
staged=""
for _ in $(seq 1 150); do
  if grep -qsF "Example question to hear once." "$acked_pending/message"; then staged=1; break; fi
  sleep 0.2
done
check "a message to an agy Anderton is staged for it" [ -n "$staged" ]
in_agy "$acked_jobs" "${acked_env[@]}" -- "$scripts/watch.sh" --agy-listen "$acked_record"
# shellcheck disable=SC2031 # in_agy sets out in this shell
acked_notice=$(printf '%s\n' "$out" | sed -n 's/^Anderton notice \([0-9a-f-]*\)\.$/\1/p' | head -n 1)
check "and its listener offers it" eval '[ -n "$acked_notice" ] && contains "Example question to hear once."'
kill "$acked_agy"
wait "$acked_agy" 2>/dev/null || true
start_agy conv-acked
acked_agy=$agy_pid acked_jobs=$agy_jobs
agent_in w9:p80 agy idle conv-acked "$repo" "$acked_agy"
in_agy "$acked_jobs" "${acked_env[@]}" -- "$scripts/claim.sh" --project acked
check "agy resumed on that conversation in that pane re-claims the role, keeping its claim id" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r .claimId "$acked_record")" = "$acked_claim" ]'
listener_job "$acked_jobs" "$acked_record" "$acked_notice" "${acked_env[@]}"
committed=""
for _ in $(seq 1 150); do
  if ! grep -qsF "Example question to hear once." "$acked_mailbox"/[0-9]*.json; then committed=1; break; fi
  sleep 0.2
done
check "its next listener, started with that notice's id, is the receipt: the message leaves the role's mailbox" [ -n "$committed" ]
sleep 1
check "and it is not offered again" eval '! grep -qsF "Example question to hear once." "$bg_job.out" "${acked_record%.json}".*.pending/message'
stop_listeners "$acked_record" "$bg_job"

# Re-claim handoff preserves active agy_listen, saved digest queue + bookmarks, and unacked pending notices,
# and completes within seconds even when ANDERTON_WATCH_TICK is the production 30s default.
# This agy stand-in dispatches each job concurrently in the background (as real agy runs a background inbox listener
# alongside foreground tool calls like claim.sh), keeping every child under reload_agy.
reload_jobs=$(mktemp -d "$tmp/agy-jobs.XXXXXX")
mkfifo "$reload_jobs/fifo"
"$tmp/plainbin/agy" -c 'exec 7> "$HOME/.gemini/antigravity-cli/presence/conv-reload.lock"
  exec 8<> "$1/fifo"
  while :; do
    IFS= read -r job <&8 || continue
    [ -n "$job" ] || continue
    /bin/bash -c '\''bash "$1" > "$1.out" 2>&1 < "$1.in"; echo $? > "$1.st"; mv "$1.st" "$1.status"'\'' _ "$job" &
  done' agy "$reload_jobs" &
reload_agy=$!
agy_procs="$agy_procs $reload_agy"
agent_in w9:p83 agy idle conv-reload "$repo" "$reload_agy"
reload_env=(ANTIGRAVITY_CONVERSATION_ID=conv-reload ANDERTON_AGY_NAME=agy-reload "${herdr_env[@]}" HERDR_PANE_ID=w9:p83)
cat > "$tmp/reload-probe.sh" <<'PROBE'
#!/usr/bin/env bash
cursor=$(cat "$ANDERTON_PROBE_STATE/cursor" 2>/dev/null || true)
if [ "$cursor" != "item-1" ]; then
  printf '%s\n' "item-1" > "$ANDERTON_PROBE_STAGE/cursor"
  printf '%s\n' "Routine example update item-1"
fi
PROBE
chmod +x "$tmp/reload-probe.sh"
in_agy "$reload_jobs" "${reload_env[@]}" ANDERTON_WATCH_TICK=30 -- "$scripts/claim.sh" --project reload \
  --probe "$tmp/reload-probe.sh" --probe-every 10 --digest-every 300
reload_record=$(grep -l '"scope":"reload"' "$CLAUDE_CONFIG_DIR"/anderton/*.json)
reload_claim=$(jq -r .claimId "$reload_record")
reload_digest="${reload_record%.json}.digest"
reload_bookmarks="${reload_record%.json}.probe/bookmarks"
reload_pending="${reload_record%.json}.$(agy_id "$reload_record").pending"
reload_mailbox=$(bash -c '. "$1/session-lib.sh" && mailbox_dir "$2" reload' mailbox "$scripts" "$repo")
eventually_slow() { # eventually_slow <command...>: 30s budget for full watch+probe+listener cycles on slow macOS CI
  local _
  for _ in $(seq 1 150); do
    if "$@"; then return 0; fi
    sleep 0.2
  done
  return 1
}
eventually_handoff() { # eventually_handoff <command...>: 12s budget, materially shorter than the 30s tick
  local _
  for _ in $(seq 1 60); do
    if "$@"; then return 0; fi
    sleep 0.2
  done
  return 1
}
check "reload fixture: watch runs and defers routine probe item into digest without committing bookmark" \
  eventually_slow eval '[ -s "${reload_record%.json}.watch" ] && [ -d "$reload_digest/probes/custom/run" ] && [ ! -e "$reload_bookmarks/cursor" ]'
reload_watch_1=$(cut -d" " -f1 "${reload_record%.json}.watch")
# Active agy_listen started BEFORE settings-only re-claim stays alive and bound across the re-claim.
listener_job "$reload_jobs" "$reload_record" "" "${reload_env[@]}"
check "reload fixture: inbox listener registered before re-claim" eventually_slow eval 'ls "${reload_record%.json}.listener".* >/dev/null 2>&1'
# Re-claim with --digest-every 0 while old watch is sleeping a 30s tick: handoff completes well before the 30s tick
# elapses and flushes the saved digest item without losing it or prematurely committing its bookmark.
in_agy "$reload_jobs" "${reload_env[@]}" ANDERTON_WATCH_TICK=0.2 -- "$scripts/claim.sh" --project reload --digest-every 0
check "settings-only re-claim hands off 30s-tick watch within seconds and clears .watch.next" \
  eventually_handoff eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r .claimId "$reload_record")" = "$reload_claim" ] &&
  ! kill -0 "$reload_watch_1" 2>/dev/null &&
  w=$(cut -d" " -f1 "${reload_record%.json}.watch" 2>/dev/null) &&
  [ -n "$w" ] && [ "$w" != "$reload_watch_1" ] && kill -0 "$w" 2>/dev/null &&
  [ ! -e "${reload_record%.json}.watch.next" ]'
check "the same active agy_listen survives settings-only re-claim and delivers the flushed digest item" \
  eventually_slow eval '[ -e "$bg_job.status" ] && grep -qsF "Routine example update item-1" "$bg_job.out" &&
  ! grep -qsF "no longer holds" "$bg_job.out"'
reload_notice=$(sed -n 's/^Anderton notice \([0-9a-f-]*\)\.$/\1/p' "$bg_job.out" | head -n 1)
check "saved digest bookmark does not commit before listener ack" eval '[ -n "$reload_notice" ] && [ ! -e "$reload_bookmarks/cursor" ]'
# Now test an unacked pending notice surviving a second re-claim handoff intact.
reload_watch_2=$(cut -d" " -f1 "${reload_record%.json}.watch")
in_agy "$reload_jobs" "${reload_env[@]}" ANDERTON_WATCH_TICK=0.2 -- "$scripts/claim.sh" --project reload --digest-every 1200
check "second re-claim hands off while pending notice is unacked without losing pending or committing bookmark" \
  eventually_slow eval '[ "$status" -eq 0 ] &&
  ! kill -0 "$reload_watch_2" 2>/dev/null &&
  w=$(cut -d" " -f1 "${reload_record%.json}.watch" 2>/dev/null) &&
  [ -n "$w" ] && [ "$w" != "$reload_watch_2" ] && kill -0 "$w" 2>/dev/null &&
  grep -qsF "Routine example update item-1" "$reload_pending/message" &&
  [ ! -e "$reload_bookmarks/cursor" ]'
# Acking via the next listener commits the bookmark through the new watch.
stop_listeners "$reload_record" "$bg_job"
listener_job "$reload_jobs" "$reload_record" "$reload_notice" "${reload_env[@]}"
check "after handoff, listener ack commits the saved probe bookmark once" \
  eventually_slow eval '[ "$(cat "$reload_bookmarks/cursor" 2>/dev/null)" = "item-1" ] && [ ! -d "$reload_pending" ]'
# Verify active agy_listen stays alive across a quiet settings-only re-claim (no pending notice yet).
in_agy "$reload_jobs" "${reload_env[@]}" ANDERTON_WATCH_TICK=0.2 -- "$scripts/claim.sh" --project reload --digest-every 600
sleep 1
check "active agy_listen is not invalidated by a quiet settings-only re-claim" \
  eval '[ ! -e "$bg_job.status" ] && ! grep -qsF "no longer holds" "$bg_job.out"'
in_agy "$sender_jobs" "${sender_env[@]}" -- "$scripts/role-message.sh" --project reload 'QUESTION: Example after quiet re-claim.'
check "and that same listener delivers the next peer message" \
  eventually_slow eval '[ -e "$bg_job.status" ] && grep -qsF "Example after quiet re-claim." "$bg_job.out"'
reload_notice_2=$(sed -n 's/^Anderton notice \([0-9a-f-]*\)\.$/\1/p' "$bg_job.out" | head -n 1)
stop_listeners "$reload_record" "$bg_job"
listener_job "$reload_jobs" "$reload_record" "$reload_notice_2" "${reload_env[@]}"
check "and its ack clears the mailbox" eventually_slow eval '! grep -qsF "Example after quiet re-claim." "$reload_mailbox"/[0-9]*.json'
stop_listeners "$reload_record" "$bg_job"

# Upgrading from a pre-watchGeneration legacy watch that ALSO has a queued legacy waiter on .watch.flock:
# claim.sh stops both the queued waiter and the active legacy holder so the replacement watch acquires .watch.flock.
reload_cur_w=$(cut -d" " -f1 "${reload_record%.json}.watch" 2>/dev/null || true)
[ -z "$reload_cur_w" ] || kill "$reload_cur_w" 2>/dev/null || true
check "legacy-waiter fixture: current reload watch stopped" eventually eval '[ -z "$reload_cur_w" ] || ! kill -0 "$reload_cur_w" 2>/dev/null'
mkdir -p "$tmp/legacy-queued"
cat > "$tmp/legacy-queued/watch.sh" <<'LEG'
#!/usr/bin/env bash
rec=$2
flock_file="${rec%.json}.watch.flock"
python3 -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
if sys.argv[2]:
    open(sys.argv[2], "w").close()
time.sleep(600)' "$flock_file" "${LEGACY_LOCKED_FILE:-}"
LEG
chmod +x "$tmp/legacy-queued/watch.sh"
rm -f "${reload_record%.json}.watch" "${reload_record%.json}.watch.gen" "${reload_record%.json}.watch.next" "$tmp/legacy-active-locked"
legacy_active=$(LEGACY_LOCKED_FILE="$tmp/legacy-active-locked" python3 -c 'import subprocess, sys
print(subprocess.Popen(sys.argv[1:], start_new_session=True, stdin=subprocess.DEVNULL,
  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).pid)' "$tmp/legacy-queued/watch.sh" --agy "$reload_record")
fixture_groups="$fixture_groups $legacy_active"
check "legacy-waiter fixture: legacy active watch holds .watch.flock" eventually [ -e "$tmp/legacy-active-locked" ]
legacy_active_start=$(bash -c '. "$1/session-lib.sh" && proc_start "$2"' proc-start "$scripts" "$legacy_active")
printf '%s %s 0 %s\n' "$legacy_active" "$(agy_id "$reload_record")@$reload_agy" "$legacy_active_start" > "${reload_record%.json}.watch"
printf '%s\n' "$legacy_active" > "${reload_record%.json}.watch.agy-inbox"
legacy_waiter=$(LEGACY_LOCKED_FILE="" python3 -c 'import subprocess, sys
print(subprocess.Popen(sys.argv[1:], start_new_session=True, stdin=subprocess.DEVNULL,
  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).pid)' "$tmp/legacy-queued/watch.sh" --agy "$reload_record")
fixture_groups="$fixture_groups $legacy_waiter"
legacy_waiter_start=$(bash -c '. "$1/session-lib.sh" && proc_start "$2"' proc-start "$scripts" "$legacy_waiter")
printf '%s %s\n' "$legacy_waiter" "$legacy_waiter_start" > "${reload_record%.json}.watch.next"
in_agy "$reload_jobs" "${reload_env[@]}" ANDERTON_WATCH_TICK=0.2 -- "$scripts/claim.sh" --project reload
check "re-claim stops both active legacy watch and queued legacy waiter so replacement takes .watch.flock" \
  eventually eval '[ "$status" -eq 0 ] &&
  ! kill -0 "$legacy_active" 2>/dev/null &&
  ! kill -0 "$legacy_waiter" 2>/dev/null &&
  w=$(cut -d" " -f1 "${reload_record%.json}.watch" 2>/dev/null) &&
  [ -n "$w" ] && [ "$w" != "$legacy_active" ] && [ "$w" != "$legacy_waiter" ] && kill -0 "$w" 2>/dev/null &&
  [ "$(cat "${reload_record%.json}.watch.gen" 2>/dev/null)" = "$w" ] &&
  [ ! -e "${reload_record%.json}.watch.next" ]'

# A stale .watch PID pointing to another role's watch (wrong claim path) is never signaled AND does not block takeover.
other_role_watch=$(python3 -c 'import subprocess, sys
print(subprocess.Popen(sys.argv[1:], start_new_session=True, stdin=subprocess.DEVNULL,
  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).pid)' "$tmp/legacy-queued/watch.sh" --agy "$tmp/other-role.json")
fixture_groups="$fixture_groups $other_role_watch"
other_role_start=$(bash -c '. "$1/session-lib.sh" && proc_start "$2"' proc-start "$scripts" "$other_role_watch")
printf '%s %s 0 %s\n' "$other_role_watch" "$(agy_id "$reload_record")@$reload_agy" "$other_role_start" > "${reload_record%.json}.watch"
rm -f "${reload_record%.json}.watch.gen"
in_agy "$reload_jobs" "${reload_env[@]}" ANDERTON_WATCH_TICK=0.2 -- "$scripts/claim.sh" --project reload
check "stale .watch pointing to another role's watch is never signaled and replacement takes over cleanly" \
  eventually_slow eval '[ "$status" -eq 0 ] &&
  kill -0 "$other_role_watch" 2>/dev/null &&
  w=$(cut -d" " -f1 "${reload_record%.json}.watch" 2>/dev/null) &&
  [ -n "$w" ] && [ "$w" != "$other_role_watch" ] && kill -0 "$w" 2>/dev/null &&
  [ "$(cat "${reload_record%.json}.watch.gen" 2>/dev/null)" = "$w" ]'
kill -TERM -- "-$other_role_watch" 2>/dev/null || true

# /swarm workers share the coordinator's agy PID. Herdr may already be reporting a worker when the coordinator claims.
mkdir "$tmp/swarm-repo"
cd "$tmp/swarm-repo"
git init -q
swarm_repo=$(pwd -P)
start_agy conv-sample-coord conv-sample-worker
agent_in w9:p97 agy idle conv-sample-worker "$swarm_repo" "$agy_pid"
unverified_record=$(bash -c '. "$1/session-lib.sh" && holder_path "$2" unverified' holder "$scripts" "$swarm_repo")
for tool_conv in conv-unheld ""; do
  in_agy "$agy_jobs" "${herdr_env[@]}" HERDR_PANE_ID=w9:p97 ANDERTON_AGY_NAME=agy-unverified "ANTIGRAVITY_CONVERSATION_ID=$tool_conv" \
    -- "$scripts/claim.sh" --project unverified
  check "a multi-lock claim refuses ${tool_conv:-a missing conversation ID} without writing a claim" eval '
    [ "$status" -eq 1 ] && [ ! -e "$unverified_record" ] &&
    contains "this shell does not identify a held conversation, so no role was claimed."'
done

start_agy conv-coord conv-swarm-1
swarm_env=("${herdr_env[@]}" HERDR_PANE_ID=w9:p96 ANDERTON_AGY_NAME=agy-swarm ANTIGRAVITY_CONVERSATION_ID=conv-coord)
agent_in w9:p96 agy idle conv-swarm-1 "$swarm_repo" "$agy_pid"
in_agy "$agy_jobs" "${swarm_env[@]}" -- "$scripts/claim.sh" --probe 'echo Example coordinator notice.' --digest-every 0
swarm_record=$(bash -c '. "$1/session-lib.sh" && holder_record "$2" ""' holder "$scripts" "$swarm_repo")
check "the swarm coordinator's claim records its conversation with both locks already open" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r .agyConversation "$swarm_record")" = conv-coord ]'
in_agy "$agy_jobs" "${swarm_env[@]}" ANTIGRAVITY_CONVERSATION_ID= -- "$scripts/claim.sh"
check "a re-claim without a conversation ID preserves the live coordinator's conversation" eval '
  [ "$status" -eq 0 ] && [ "$(jq -r .agyConversation "$swarm_record")" = conv-coord ]'
swarm_pending="${swarm_record%.json}.$(agy_id "$swarm_record").pending"
check "the coordinator's watch stages a notice" eventually_slow grep -qsF "Example coordinator notice." "$swarm_pending/message"

cp "$swarm_record" "$tmp/swarm-original.json"
in_agy "$agy_jobs" "${swarm_env[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-swarm-1 -- "$scripts/claim.sh"
check "a swarm worker cannot re-claim the role while the coordinator's lock is open" eval '
  [ "$status" -eq 3 ] && contains "is held by another conversation in this agy process." &&
  [ "$(jq -r .agyConversation "$swarm_record")" = conv-coord ] && cmp -s "$tmp/swarm-original.json" "$swarm_record"'

# Claims written by an earlier version can lack the conversation even when both locks are open.
cp "$swarm_record" "$tmp/swarm-before-legacy.json"
jq '.agyConversation = null' "$swarm_record" > "$swarm_record.fixture"
mv "$swarm_record.fixture" "$swarm_record"
listener_job "$agy_jobs" "$swarm_record" "example-legacy-ack" "${swarm_env[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-swarm-1
eventually_slow [ -e "$bg_job.status" ] || stop_listeners "$swarm_record" "$bg_job"
check "an unassigned inbox with multiple open locks cannot record an ack or offer a notice" eval '
  [ -e "$bg_job.status" ] && [ "$(cat "$bg_job.status")" -eq 0 ] &&
  grep -qF "This conversation does not hold the inbox" "$bg_job.out" &&
  [ ! -e "$swarm_pending/received-example-legacy-ack" ] &&
  ! grep -qF "Example coordinator notice." "$bg_job.out"'
mv "$tmp/swarm-before-legacy.json" "$swarm_record"

listener_job "$agy_jobs" "$swarm_record" "example-empty-id-ack" "${swarm_env[@]}" ANTIGRAVITY_CONVERSATION_ID=
eventually_slow [ -e "$bg_job.status" ] || stop_listeners "$swarm_record" "$bg_job"
check "a listener without a conversation ID cannot acknowledge or offer notices with multiple locks open" eval '
  [ -e "$bg_job.status" ] && [ "$(cat "$bg_job.status")" -eq 0 ] &&
  grep -qF "This conversation does not hold the inbox" "$bg_job.out" &&
  [ "$(jq -r .agyConversation "$swarm_record")" = conv-coord ] &&
  [ ! -e "$swarm_pending/received-example-empty-id-ack" ] &&
  ! grep -qF "Example coordinator notice." "$bg_job.out"'

# An ack for a previous notice can arrive while the watch has a new notice waiting.
listener_job "$agy_jobs" "$swarm_record" "example-previous-notice" "${swarm_env[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-swarm-1
eventually_slow [ -e "$bg_job.status" ] || stop_listeners "$swarm_record" "$bg_job"
check "a swarm worker's listener cannot acknowledge or offer the coordinator's notices" eval '
  [ -e "$bg_job.status" ] && [ "$(cat "$bg_job.status")" -eq 0 ] &&
  grep -qF "This conversation does not hold the inbox" "$bg_job.out" &&
  [ ! -e "$swarm_pending/received-example-previous-notice" ] &&
  ! grep -qF "Example coordinator notice." "$bg_job.out"'

listener_job "$agy_jobs" "$swarm_record" "" "${swarm_env[@]}"
eventually_slow [ -e "$bg_job.status" ] || stop_listeners "$swarm_record" "$bg_job"
check "the coordinator's listener delivers the notice while herdr reports a worker" eval '
  [ -e "$bg_job.status" ] && [ "$(cat "$bg_job.status")" -eq 0 ] &&
  grep -qF "Example coordinator notice." "$bg_job.out" && ! grep -qF "started in an earlier conversation" "$bg_job.out"'

swarm_log="$HOME/.gemini/antigravity-cli/brain/conv-swarm-1/.system_generated/logs/transcript_full.jsonl"
mkdir -p "$(dirname "$swarm_log")"
printf '%s\n' '{"step_index":1,"type":"USER_INPUT","created_at":"2026-01-01T00:00:01Z","content":"Example request."}' \
  '{"step_index":2,"type":"SYSTEM_MESSAGE","content":"Example worker wake."}' > "$swarm_log"
printf '%s\n' '{"conversationId":"conv-swarm-1","hookEventName":"Stop","executionNum":0}' > "$tmp/swarm-stop.json"
in_agy "$agy_jobs" --stdin "$tmp/swarm-stop.json" "${swarm_env[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-swarm-1 -- "$scripts/watch.sh" --agy-stop
check "a swarm worker can end its turn without asking for a listener or locking the role's timer" eval '
  [ "$status" -eq 0 ] && [ "$out" = "{}" ] && [ ! -e "${swarm_record%.json}.oneshot-timer" ] &&
  [ "$(jq -r .agyConversation "$swarm_record")" = conv-coord ]'

for timer_args in '{"DurationSeconds":60}' '{"CronExpression":"*/5 * * * *"}'; do
  printf '{"conversationId":"conv-swarm-1","toolCall":{"name":"schedule","args":%s}}\n' "$timer_args" > "$tmp/swarm-timer.json"
  in_agy "$agy_jobs" --stdin "$tmp/swarm-timer.json" "${swarm_env[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-swarm-1 -- "$scripts/watch.sh" --agy-timer-gate
  check "the role's timer gate skips a swarm worker's $timer_args schedule" eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ]'
done

# After /clear the original lock closes. The remaining conversation is now the replacement.
printf '%s\n' close-original > "$agy_jobs/fifo"
eventually_slow [ -e "$agy_jobs/original-closed" ]
listener_job "$agy_jobs" "$swarm_record" "" "${swarm_env[@]}"
eventually_slow [ -e "$bg_job.status" ] || stop_listeners "$swarm_record" "$bg_job"
check "after /clear the original listener ends without reoffering the unacknowledged notice" eval '
  [ -e "$bg_job.status" ] && [ "$(cat "$bg_job.status")" -eq 0 ] &&
  grep -qF "started in an earlier conversation" "$bg_job.out" && ! grep -qF "Example coordinator notice." "$bg_job.out"'
in_agy "$agy_jobs" --stdin "$tmp/swarm-stop.json" "${swarm_env[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-swarm-1 -- "$scripts/watch.sh" --agy-stop
check "after /clear Stop follows the replacement and asks it to start a listener" eval '
  [ "$status" -eq 0 ] && [ "$(printf "%s" "$out" | jq -r .decision)" = continue ] &&
  contains "--agy-listen $swarm_record as a background task" && [ "$(jq -r .agyConversation "$swarm_record")" = conv-swarm-1 ]'
in_agy "$agy_jobs" --stdin "$tmp/swarm-timer.json" "${swarm_env[@]}" ANTIGRAVITY_CONVERSATION_ID=conv-swarm-1 -- "$scripts/watch.sh" --agy-timer-gate
check "after /clear the replacement is subject to the role's recurring timer gate" eval '
  [ "$status" -eq 0 ] && [ "$(printf "%s" "$out" | jq -r .decision)" = deny ]'

if [ "$failures" -gt 0 ]; then
  echo "$failures agy-anderton check(s) failed"
  exit 1
fi
echo "agy-anderton: ok"
