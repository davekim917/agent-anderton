#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"
repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d /tmp/adtn-coord.XXXXXX)
tmp=$(cd "$tmp" && pwd -P)
claimer=""
clearable_pid=""
replacement_pid=""
fixture_watch=""
loose_pid=""
site_pid=""
cleanup() {
  local pid
  for pid in "$claimer" "$clearable_pid" "$replacement_pid" "$fixture_watch" "$loose_pid" "$site_pid"; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT
export HOME="$tmp/home" CLAUDE_CONFIG_DIR="$tmp/claude" CODEX_HOME="$tmp/codex"
export ANDERTON_WORKTREES="$tmp/worktrees" ANDERTON_START_WAIT=1
# No Codex account helper on this machine's PATH is reached.
export ANDERTON_CODEX_ACCOUNTS="$tmp/no-codex-accounts"
export FIXTURE_TMUX_LOG="$tmp/tmux.log"
export FIXTURE_NOTICE_HOME="$tmp/notices"
export PATH="$tmp/bin:$PATH"
mkdir -p "$HOME" "$tmp/bin" "$CLAUDE_CONFIG_DIR/sessions" "$CODEX_HOME/app-server-control" "$tmp/scripts" "$tmp/repo"
cp "$repo"/skills/anderton/scripts/*.sh "$tmp/scripts/"
cp "$repo/skills/anderton/scripts/claude-worker.py" "$repo/skills/anderton/scripts/worker_reports.py" "$tmp/scripts/"
cd "$tmp/repo"
git init -q
git -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m seed
export FIXTURE_ROOT="$PWD"
export FIXTURE_THREAD=019a0000-1111-7222-8333-444455556666
export FIXTURE_WORKER=019a0000-9999-7222-8333-444455556666

cat > "$tmp/scripts/codex-worker.py" <<'STUB'
#!/usr/bin/env bash
case $1 in
  identity) jq -cn --arg id "$3" --arg dir "$FIXTURE_ROOT" '{id:$id, dir:$dir, name:"fixture-codex"}' ;;
  claim-state)
    while [ -n "${FIXTURE_STATE_GATE:-}" ] && [ ! -e "$FIXTURE_STATE_GATE" ]; do sleep 0.1; done
    if [ -n "${NOT_REACHABLE:-}" ]; then exit 1; fi; echo "${CLAIM_STATE:-live}" ;;
  start-watch) echo "${CODEX_THREAD_ID:-} ${CODEX_HOME:-} $3" >> "$FIXTURE_ROOT/../watch-starts" ;;
  loaded)
    while [ -n "${FIXTURE_LOADED_GATE:-}" ] && [ ! -e "$FIXTURE_LOADED_GATE" ]; do sleep 0.1; done
    echo "$2 $3" >> "$FIXTURE_ROOT/../loaded-checks"; [ -z "${FIXTURE_NOT_LOADED:-}" ] ;;
  launch-matches)
    [ -z "${LAUNCH_LOOKUP_FAIL:-}" ] || exit 1
    [ "$3" = "${MATCHING_LAUNCH:-}" ] || exit 3
    ;;
  find) case " $* " in *" --token "*) echo "$FIXTURE_WORKER" ;; esac ;;
  state) echo '{"type":"idle"}' ;;
  blocker-during-notice)
    if [ -e "$FIXTURE_NOTICE_HOME/worker-blocked" ] && [ "$(jq -r .name "$2")" = delayed-fixture ]; then
      printf '=== delayed-fixture (Codex fixture, waiting on approval)\t%s\n' "$(cat "$FIXTURE_NOTICE_HOME/worker-blocked")"
    fi
    ;;
  notice)
    cp "$3/message" "$FIXTURE_NOTICE_HOME/current"
    [ -e "$FIXTURE_NOTICE_HOME/finish" ] || exit 1
    if [ -s "$3/blocked" ]; then cp "$3/message" "$FIXTURE_NOTICE_HOME/second"; fi
    ;;
  sweep) ;;
  *) exit 2 ;;
esac
STUB
cat > "$tmp/bin/claude" <<'STUB'
#!/usr/bin/env bash
case $1 in agents) echo '[]' ;; *) exit 2 ;; esac
STUB
# A fake tmux. The server at socket -S <path> lists the panes in $FIXTURE_TMUX_SERVERS/<basename of path>, the default
# server those in $FIXTURE_TMUX_PANES, as tab-separated list-panes fields. display-message reports a listed pane's server
# pid and session, or with $FIXTURE_TMUX_MOVED the pane in session $9.
export FIXTURE_TMUX_SERVERS="$tmp/tmux-servers"
cat > "$tmp/bin/tmux" <<'STUB'
#!/usr/bin/env bash
sock="" utf8=""
if [ "$1" = -u ]; then utf8=1; shift; fi
if [ "$1" = -S ]; then sock=$2; shift 2; fi
case $1 in
  new-window) printf '%s\n' "$sock" "$@" > "$FIXTURE_TMUX_LOG"; echo '@21 %21' ;;
  list-panes)
    if [ -n "$sock" ]; then panes="$FIXTURE_TMUX_SERVERS/${sock##*/}"; else panes=${FIXTURE_TMUX_PANES:-}; fi
    [ -n "$panes" ] && [ -f "$panes" ] || exit 1
    # Outside a UTF-8 locale tmux prints "_" for a tab, unless -u is given.
    if [ -n "$utf8" ]; then cat "$panes"; else tr '\t' _ < "$panes"; fi
    ;;
  display-message)
    found=$(cat "$FIXTURE_TMUX_SERVERS"/* ${FIXTURE_TMUX_PANES:+"$FIXTURE_TMUX_PANES"} 2>/dev/null | awk -F '\t' -v p="$4" '$4 == p { print $2, $3; exit }')
    if [ -n "${FIXTURE_TMUX_MOVED:-}" ]; then found="${found% *} \$9"; fi
    echo "$found"
    ;;
  *) exit 2 ;;
esac
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/codex"
# A fake herdr, so no check reaches this machine's own: with $FIXTURE_HERDR_PANES, its default server, at
# $FIXTURE_HERDR_SOCKET, lists those panes, and a tab created there is logged in $FIXTURE_HERDR_LOG; any other
# command is logged in $FIXTURE_HERDR_LOG.other and fails.
export FIXTURE_HERDR_SOCKET="$tmp/herdr-default.sock" FIXTURE_HERDR_LOG="$tmp/herdr.log"
cat > "$tmp/bin/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "status server") [ -n "${FIXTURE_HERDR_PANES:-}" ] || exit 1; printf 'status: running\nsocket: %s\n' "$FIXTURE_HERDR_SOCKET" ;;
  "pane list") [ -n "${FIXTURE_HERDR_PANES:-}" ] && [ "${HERDR_SOCKET_PATH:-}" = "$FIXTURE_HERDR_SOCKET" ] || exit 1; cat "$FIXTURE_HERDR_PANES" ;;
  "pane process-info") echo '{"result":{"process_info":{"shell_pid":1}}}' ;;
  "tab create")
    printf '%s\n' "${HERDR_SOCKET_PATH:-}" "$@" > "$FIXTURE_HERDR_LOG"
    echo '{"result":{"tab":{"tab_id":"w5:t9"},"root_pane":{"pane_id":"w5:p9"}}}'
    ;;
  "agent start") while [ $# -gt 0 ]; do if [ "$1" = --session-id ]; then echo "$2" > "$FIXTURE_HERDR_LOG.session"; fi; shift; done ;;
  "agent prompt")
    # The turn the brief begins, in the transcript of the session started there.
    mkdir -p "$CLAUDE_CONFIG_DIR/projects/herdr"
    jq -nc --arg sid "$(cat "$FIXTURE_HERDR_LOG.session")" --arg text "$4" '{type: "user", sessionId: $sid, message: {role: "user", content: $text}}' \
      > "$CLAUDE_CONFIG_DIR/projects/herdr/$(cat "$FIXTURE_HERDR_LOG.session").jsonl"
    ;;
  *) printf '%s\n' "$*" >> "$FIXTURE_HERDR_LOG.other"; exit 1 ;;
esac
STUB
chmod +x "$tmp/scripts/codex-worker.py" "$tmp/bin/"*
python3 - "$CODEX_HOME/app-server-control/app-server-control.sock" <<'PY'
import socket
import sys
socket.socket(socket.AF_UNIX).bind(sys.argv[1])
PY
# Outlives every check that needs the fixture Claude session; cleanup ends it.
sleep 600 &
claimer=$!
jq -nc --argjson pid "$claimer" --arg cwd "$PWD" '{pid:$pid, sessionId:"fixture-claude", name:"fixture-claude", cwd:$cwd}' > "$CLAUDE_CONFIG_DIR/sessions/$claimer.json"

claude_role() { env CLAUDE_PID="$claimer" CLAUDE_CODE_SESSION_ID=fixture-claude "$@"; }
codex_role() { env CODEX_THREAD_ID="$FIXTURE_THREAD" "$@"; }
refused_claim() {
  local code=0
  "$@" > "$tmp/refused" 2>&1 || code=$?
  [ "$code" = 3 ]
}
script="$tmp/scripts"
claims="$CLAUDE_CONFIG_DIR/anderton"
root_claim="$claims/$(printf '%s' "$PWD" | git hash-object --stdin).json"
claude_role "$script/claim.sh"
refused_claim codex_role "$script/claim.sh"
codex_role "$script/claim.sh" --project tools
refused_claim codex_role "$script/claim.sh" --take-over
for provider in claude codex; do
  model=default
  [ "$provider" = codex ] || model=opus
  status=0
  codex_role "$script/spawn.sh" --model "$model" --effort low --provider "$provider" "no-mux-$provider" </dev/null > "$tmp/refused" 2>&1 || status=$?
  [ "$status" -eq 2 ]
  grep -q 'Stop and tell the user to reopen this Codex Anderton' "$tmp/refused"
  grep -q 'Never create a tmux server, tmux session or herdr workspace' "$tmp/refused"
  status=0
  codex_role env TMUX=/tmp/fixture-tmux,10,0 "$script/spawn.sh" --effort low --provider "$provider" --bg "bg-$provider" \
    </dev/null > "$tmp/refused" 2>&1 || status=$?
  [ "$status" -eq 2 ]
  grep -q -- '--bg is unsupported' "$tmp/refused"
done
[ ! -e "$ANDERTON_WORKTREES" ]
[ ! -e "$claims/workers" ]
[ ! -e "$FIXTURE_TMUX_LOG" ]
# A Codex Anderton's tool shells run under its daemon, which may carry none of its pane's variables or another pane's.
# Its worker opens beside the pane bound to its thread, the one titled with the thread's id (as codex-anderton.sh
# titles it), on herdr's default server; a pane that only shows the thread's name in its directory is never chosen.
herdr_panes() { # herdr_panes <pane id> <agent> <cwd> <title>...: one pane per four arguments
  local panes="[]"
  while [ $# -ge 4 ]; do
    panes=$(printf '%s' "$panes" | jq -c --arg p "$1" --arg a "$2" --arg c "$3" --arg t "$4" \
      '. + [{pane_id: $p, workspace_id: ($p | split(":")[0]), agent: $a, cwd: $c, foreground_cwd: $c, terminal_title: ("⠴ " + $t), terminal_title_stripped: $t}]')
    shift 4
  done
  printf '%s' "$panes" | jq -c '{result: {panes: .}}' > "$tmp/herdr-panes.json"
}
titled() { printf '%.29s...' "$1"; } # titled <thread>: the title Codex gives a pane showing that thread
other_thread=019a0000-2222-7222-8333-444455556666
herdr_panes w5:p1 codex "$FIXTURE_ROOT" "$(titled "$FIXTURE_THREAD")" w6:p1 codex "$FIXTURE_ROOT" "fixture-codex | repo" \
  w8:p1 claude "$FIXTURE_ROOT" "$(titled "$FIXTURE_THREAD")"
printf 'Fixture task.\n' | codex_role env FIXTURE_HERDR_PANES="$tmp/herdr-panes.json" \
  "$script/spawn.sh" --model opus --effort low --provider claude codex-in-herdr
jq -e --arg socket "$FIXTURE_HERDR_SOCKET" '.launcher == "herdr" and .socket == $socket and .tab == "w5:t9"' \
  "$claims/workers/codex-in-herdr.json" >/dev/null
[ "$(head -n 1 "$FIXTURE_HERDR_LOG")" = "$FIXTURE_HERDR_SOCKET" ]
[ "$(grep -A1 -x -- --workspace "$FIXTURE_HERDR_LOG" | tail -n 1)" = w5 ]
[ ! -e "$FIXTURE_TMUX_LOG" ]
rm "$claims/workers/codex-in-herdr.json" "$FIXTURE_HERDR_LOG"
git worktree remove --force "$ANDERTON_WORKTREES/wt-codex-in-herdr"
# Variables the daemon inherited from another pane only say which herdr to ask: the worker still opens beside the pane
# titled with this thread, not the pane they name.
herdr_panes w6:p1 codex "$FIXTURE_ROOT" "$(titled "$other_thread")" w5:p1 codex "$FIXTURE_ROOT" "$(titled "$FIXTURE_THREAD")"
printf 'Fixture task.\n' | codex_role env HERDR_ENV=1 HERDR_WORKSPACE_ID=w6 HERDR_PANE_ID=w6:p1 HERDR_SOCKET_PATH="$FIXTURE_HERDR_SOCKET" \
  FIXTURE_HERDR_PANES="$tmp/herdr-panes.json" "$script/spawn.sh" --model opus --effort low --provider claude codex-inherited
[ "$(grep -A1 -x -- --workspace "$FIXTURE_HERDR_LOG" | tail -n 1)" = w5 ]
rm "$claims/workers/codex-inherited.json" "$FIXTURE_HERDR_LOG"
git worktree remove --force "$ANDERTON_WORKTREES/wt-codex-inherited"
# herdr's Codex hook runs in the daemon too, so the session herdr reports for a pane can be another pane's: that
# report never chooses a pane, the title does. And a Codex shell carrying an inherited Claude session's variables is
# still this Codex thread's.
with_session() { # with_session <pane> <session>: herdr reports that session for that pane
  jq -c --arg p "$1" --arg s "$2" '.result.panes |= map(if .pane_id == $p then . + {agent_session: {agent: "codex", value: $s}} else . end)' \
    "$tmp/herdr-panes.json" > "$tmp/herdr-panes.tmp" && mv "$tmp/herdr-panes.tmp" "$tmp/herdr-panes.json"
}
herdr_panes w6:p1 codex "$FIXTURE_ROOT" "$(titled "$other_thread")" w5:p1 codex "$FIXTURE_ROOT" "$(titled "$FIXTURE_THREAD")"
with_session w6:p1 "$FIXTURE_THREAD"
with_session w5:p1 "$other_thread"
printf 'Fixture task.\n' | codex_role env CLAUDE_PID="$claimer" CLAUDE_CODE_SESSION_ID=fixture-claude HERDR_ENV=1 HERDR_WORKSPACE_ID=w6 \
  HERDR_PANE_ID=w6:p1 HERDR_SOCKET_PATH="$FIXTURE_HERDR_SOCKET" FIXTURE_HERDR_PANES="$tmp/herdr-panes.json" \
  "$script/spawn.sh" --model opus --effort low --provider claude codex-crossed
[ "$(grep -A1 -x -- --workspace "$FIXTURE_HERDR_LOG" | tail -n 1)" = w5 ]
jq -e '.spawnerProvider == "codex" and .spawnerScope == "tools"' "$claims/workers/codex-crossed.json" >/dev/null
rm "$claims/workers/codex-crossed.json" "$FIXTURE_HERDR_LOG"
git worktree remove --force "$ANDERTON_WORKTREES/wt-codex-crossed"
# Refused, with nothing opened and nothing offered in its place: a lone pane showing only the thread's name, which may be
# another thread's (and the refusal names the one fix, reopening through codex-anderton.sh); inherited herdr or tmux
# variables naming a pane of another thread; a pane herdr reports this thread's session for, untitled; and two panes
# titled with the thread.
mkdir -p "$tmp/tmux-servers"
# shellcheck disable=SC2016 # $0 is a tmux session id, not a parameter
printf '/tmp/other-tmux\t20\t$0\t%%2\t1\tcodex\t%s\t%s\n' "$FIXTURE_ROOT" "$(titled "$other_thread")" > "$tmp/tmux-servers/other-tmux"
for case in name-only session-only inherited-herdr inherited-tmux two; do
  set -- FIXTURE_HERDR_PANES="$tmp/herdr-panes.json"
  case $case in
    name-only) herdr_panes w5:p1 codex "$FIXTURE_ROOT" "fixture-codex | repo" ;;
    session-only) herdr_panes w5:p1 codex "$FIXTURE_ROOT" "fixture-codex | repo"; with_session w5:p1 "$FIXTURE_THREAD" ;;
    inherited-herdr)
      herdr_panes w6:p1 codex "$FIXTURE_ROOT" "$(titled "$other_thread")"
      set -- HERDR_ENV=1 HERDR_WORKSPACE_ID=w6 HERDR_PANE_ID=w6:p1 HERDR_SOCKET_PATH="$FIXTURE_HERDR_SOCKET" "$@"
      ;;
    inherited-tmux) herdr_panes; set -- TMUX=/tmp/other-tmux,20,0 TMUX_PANE=%2 "$@" ;;
    two) herdr_panes w5:p1 codex "$FIXTURE_ROOT" "$(titled "$FIXTURE_THREAD")" w6:p1 codex "$FIXTURE_ROOT" "Action Required | $(titled "$FIXTURE_THREAD")" ;;
  esac
  status=0
  printf 'Fixture task.\n' | codex_role env "$@" "$script/spawn.sh" --model opus --effort low --provider claude "codex-$case" > "$tmp/refused" 2>&1 || status=$?
  [ "$status" -eq 2 ]
  grep -q 'Never create a tmux server, tmux session or herdr workspace' "$tmp/refused"
  case $case in
    name-only)
      grep -q "w5:p1 only shows its name" "$tmp/refused"
      grep -qF "codex-anderton.sh resume $FIXTURE_THREAD" "$tmp/refused"
      ;;
    two) grep -q '2 panes match' "$tmp/refused" ;;
    *) grep -q 'no herdr or tmux pane is titled with this thread' "$tmp/refused" ;;
  esac
  [ ! -e "$claims/workers/codex-$case.json" ]
  [ ! -e "$ANDERTON_WORKTREES/wt-codex-$case" ]
  [ ! -e "$FIXTURE_HERDR_LOG" ]
  [ ! -e "$FIXTURE_TMUX_LOG" ]
done
set --
rm "$tmp/tmux-servers/other-tmux"
# Panes of both multiplexers are judged together: the tmux pane titled with the thread's id hosts it.
herdr_panes w5:p1 codex "$FIXTURE_ROOT" "fixture-codex | repo"
# shellcheck disable=SC2016 # $1 is a tmux session id, not a parameter
printf '%s\t77\t$1\t%%4\t1\tcodex\t%s\t⠴ %s\n' "$tmp/tmux-default" "$FIXTURE_ROOT" "$(titled "$FIXTURE_THREAD")" > "$tmp/tmux-panes"
printf 'Fixture task.\n' | codex_role env FIXTURE_HERDR_PANES="$tmp/herdr-panes.json" FIXTURE_TMUX_PANES="$tmp/tmux-panes" ANDERTON_START_WAIT=0 \
  "$script/spawn.sh" --model opus --effort low --provider claude codex-in-tmux
jq -e --arg socket "$tmp/tmux-default" '.launcher == "tmux" and .socket == $socket and .server == "77"' \
  "$claims/workers/codex-in-tmux.json" >/dev/null
[ "$(head -n 1 "$FIXTURE_TMUX_LOG")" = "$tmp/tmux-default" ]
# shellcheck disable=SC2016 # $1 is a tmux session id, not a parameter
[ "$(grep -A1 -x -- -t "$FIXTURE_TMUX_LOG" | tail -n 1)" = '$1:' ]
[ ! -e "$FIXTURE_HERDR_LOG" ]
rm "$claims/workers/codex-in-tmux.json" "$FIXTURE_TMUX_LOG"
git worktree remove --force "$ANDERTON_WORKTREES/wt-codex-in-tmux"
# A pane whose window moved to another session since it was found opens nothing.
status=0
printf 'Fixture task.\n' | codex_role env FIXTURE_TMUX_PANES="$tmp/tmux-panes" FIXTURE_TMUX_MOVED=1 ANDERTON_START_WAIT=0 \
  "$script/spawn.sh" --model opus --effort low --provider claude codex-moved > "$tmp/refused" 2>&1 || status=$?
[ "$status" -eq 1 ]
grep -q 'no longer in the server and session spawn.sh found it in' "$tmp/refused"
[ ! -e "$FIXTURE_TMUX_LOG" ]
[ ! -e "$claims/workers/codex-moved.json" ]
[ ! -e "$ANDERTON_WORKTREES/wt-codex-moved" ]
rm "$tmp/tmux-panes"
# The other tests' Codex Andertons run in the fixture tmux server their $TMUX names, each in a pane titled with its
# thread.
other_scoped_thread=019a0000-cccc-7222-8333-444455556666
# shellcheck disable=SC2016 # $0 is a tmux session id, not a parameter
{
  printf '/tmp/fixture-tmux\t10\t$0\t%%10\t1\tcodex\t%s\t%s\n' "$FIXTURE_ROOT" "$(titled "$FIXTURE_THREAD")"
  printf '/tmp/fixture-tmux\t10\t$0\t%%11\t1\tcodex\t%s\t%s\n' "$FIXTURE_ROOT" "$(titled "$other_scoped_thread")"
} > "$tmp/tmux-servers/fixture-tmux"
# Workers open only in the hosting pane's own herdr workspace or tmux session: no script makes a multiplexer for them.
[ ! -e "$FIXTURE_HERDR_LOG.other" ]
if grep -nE 'new-session|new-server|start-server|tmux +-L|workspace +create' "$repo"/skills/anderton/scripts/*; then exit 1; fi
# --provider overrides a Codex Anderton's own runtime, the default for its workers.
printf 'Fixture task.\n' | codex_role env TMUX=/tmp/fixture-tmux,10,0 ANDERTON_START_WAIT=0 "$script/spawn.sh" --model opus --effort low --provider claude codex-lead-claude
jq -e '(.provider // "claude") == "claude" and .spawnerProvider == "codex" and .spawnerScope == "tools"' "$claims/workers/codex-lead-claude.json" >/dev/null
# Claude picks the worker's mode from its settings, and is told to refuse bypassPermissions mode.
if grep -qx -- --permission-mode "$FIXTURE_TMUX_LOG"; then exit 1; fi
[ "$(grep -A1 -x -- --settings "$FIXTURE_TMUX_LOG" | tail -n 1 | jq -c .permissions)" = '{"disableBypassPermissionsMode":"disable"}' ]
status=0
printf 'Fixture task.\n' | codex_role env TMUX=/tmp/fixture-tmux,10,0 ANDERTON_START_WAIT=0 \
  "$script/spawn.sh" --model opus --effort low --provider claude --mode bypassPermissions codex-bypass > "$tmp/refused" 2>&1 || status=$?
[ "$status" -eq 2 ]
grep -q 'use auto, default, acceptEdits or plan permission mode' "$tmp/refused"
[ ! -e "$claims/workers/codex-bypass.json" ] && [ ! -e "$ANDERTON_WORKTREES/wt-codex-bypass" ]
printf 'Fixture task.\n' | codex_role env TMUX=/tmp/fixture-tmux,10,0 ANDERTON_START_WAIT=0 \
  "$script/spawn.sh" --model opus --effort low --provider claude --mode auto codex-auto
[ "$(grep -A1 -x -- --permission-mode "$FIXTURE_TMUX_LOG" | tail -n 1)" = auto ]
[ "$(grep -A1 -x -- --settings "$FIXTURE_TMUX_LOG" | tail -n 1 | jq -c .permissions)" = '{"disableBypassPermissionsMode":"disable"}' ]
rm "$claims/workers/codex-auto.json"
git worktree remove --force "$ANDERTON_WORKTREES/wt-codex-auto"
mailbox_of() { printf '%s/mailbox/%s' "$claims" "$(basename "$1" .json)"; }
mail_count() { # mail_count <mailbox>: the messages waiting in it
  local n=0 f
  for f in "$1"/[0-9]*.json; do
    if [ -f "$f" ]; then n=$((n + 1)); fi
  done
  echo "$n"
}
receipt() { # receipt <id>: Claude Code's record that the fixture holder was given peer message <id>
  jq -nc --arg peer "$1" '{type:"queue-operation",operation:"enqueue",
    sessionId:"fixture-claude",content:("Peer message " + $peer + " from Anderton fixture.")}' >> "$coordinator_transcript"
}
watch_once() { # watch_once [env...]: one Stop-hook watch of the fixture holder; sets watch_status, output in $tmp/wake
  watch_status=0
  stop_input | claude_role env ANDERTON_WATCH_TICK=1 "$@" "$script/watch.sh" > "$tmp/wake" 2>&1 || watch_status=$?
}
mkdir -p "$CLAUDE_CONFIG_DIR/projects/fixture"
coordinator_transcript="$CLAUDE_CONFIG_DIR/projects/fixture/fixture-claude.jsonl"
: > "$coordinator_transcript"
stop_input() {
  jq -nc --arg dir "$PWD" --arg file "$coordinator_transcript" '
    {session_id:"fixture-claude", cwd:$dir, transcript_path:$file, hook_event_name:"Stop"}'
}
root_box=$(mailbox_of "$root_claim")
if codex_role "$script/role-message.sh" ' ' >/dev/null 2>&1; then exit 1; fi
if codex_role "$script/role-message.sh" 'DEPLOY:' > "$tmp/refused" 2>&1; then exit 1; fi
grep -q 'nothing after it' "$tmp/refused"
[ "$(mail_count "$root_box")" = 0 ] && jq -e '.peerMessage == null' "$root_claim" >/dev/null
# Each message is a file in the role's mailbox, oldest first; the claim is never written. A RESULT: is a message like
# any other; the same one again is held.
codex_role "$script/role-message.sh" "Deploy the catalog fixture"
codex_role "$script/role-message.sh" "RESULT: the catalog fixture shipped"
[ "$(mail_count "$root_box")" = 2 ] && jq -e '.peerMessage == null' "$root_claim" >/dev/null
for f in "$root_box"/[0-9]*.json; do first_id=$(jq -r .id "$f"); break; done
if codex_role "$script/role-message.sh" "RESULT: the catalog fixture shipped" > "$tmp/refused" 2>&1; then exit 1; fi
grep -q 'repeats, word for word' "$tmp/refused"
[ "$(mail_count "$root_box")" = 2 ]
watch_once
[ "$watch_status" = 2 ]
grep -q 'Deploy the catalog fixture' "$tmp/wake"
grep -q 'RESULT: the catalog fixture shipped' "$tmp/wake"
grep -qF "from Anderton fixture-codex (tools in $PWD)" "$tmp/wake"
grep -qF -- "role-message.sh --project 'tools' --root $PWD '<message>'" "$tmp/wake"
second_id=$(for f in "$root_box"/[0-9]*.json; do jq -r .id "$f"; done | sed -n '2p')
[ -s "$root_box/.attempt-$first_id" ] && [ -s "$root_box/.attempt-$second_id" ]
receipt "$first_id"
watch_once ANDERTON_WATCH_RENEW=0
[ "$watch_status" = 2 ]
if grep -q 'Deploy the catalog fixture' "$tmp/wake"; then exit 1; fi
[ "$(mail_count "$root_box")" = 1 ] && [ ! -e "$root_box/.attempt-$first_id" ]
receipt "$second_id"
watch_once ANDERTON_WATCH_RENEW=0
[ "$(mail_count "$root_box")" = 0 ] && [ ! -e "$root_box/.attempt-$second_id" ]
# A rewrite of the claim (here a rebind) never touches the mailbox.
codex_role "$script/role-message.sh" "Rewrite fixture"
claude_role "$script/claim.sh" --rebind >/dev/null
watch_once
[ "$watch_status" = 2 ]
grep -q 'Rewrite fixture' "$tmp/wake"
receipt "$(jq -r .id "$root_box"/[0-9]*.json)"
watch_once ANDERTON_WATCH_RENEW=0
[ "$(mail_count "$root_box")" = 0 ]
# The mailbox is the role's, not the claim file's: a message sent to a claim in the machine-wide file an earlier version
# wrote is delivered once claim.sh has moved that claim to the repository's own file.
jq 'del(.root, .scope)' "$root_claim" > "$CLAUDE_CONFIG_DIR/anderton.json"
rm "$root_claim"
codex_role "$script/role-message.sh" "Migration fixture"
[ "$(mail_count "$root_box")" = 1 ]
claude_role "$script/claim.sh" >/dev/null
[ -f "$root_claim" ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton.json" ]
rm -f "$CLAUDE_CONFIG_DIR/anderton.json.migrated"
watch_once
[ "$watch_status" = 2 ]
grep -q 'Migration fixture' "$tmp/wake"
receipt "$(jq -r .id "$root_box"/[0-9]*.json)"
watch_once ANDERTON_WATCH_RENEW=0
[ "$(mail_count "$root_box")" = 0 ]
# One an earlier version wrote names no inbox: the message waits in its peerMessage, which the move keeps.
jq 'del(.root, .scope, .inbox)' "$root_claim" > "$CLAUDE_CONFIG_DIR/anderton.json"
rm "$root_claim"
codex_role "$script/role-message.sh" "Old migration fixture"
jq -e '.peerMessage.text == "Old migration fixture"' "$CLAUDE_CONFIG_DIR/anderton.json" >/dev/null
[ "$(mail_count "$root_box")" = 0 ]
claude_role "$script/claim.sh" >/dev/null
rm -f "$CLAUDE_CONFIG_DIR/anderton.json.migrated"
jq -e '.inbox == "mailbox-1"' "$root_claim" >/dev/null
watch_once
[ "$watch_status" = 2 ]
grep -q 'Old migration fixture' "$tmp/wake"
receipt "$(jq -r .peerMessage.id "$root_claim")"
watch_once ANDERTON_WATCH_RENEW=0
[ "$(mail_count "$root_box")" = 0 ] && jq -e '.peerMessage == null' "$root_claim" >/dev/null
# A message an earlier version's sender left only in the claim is moved into the mailbox once, delivered and cleared.
jq '.peerMessage = {id:"legacy-peer",from:"fixture",text:"Legacy sender fixture"}' "$root_claim" > "$tmp/updated-claim"
mv "$tmp/updated-claim" "$root_claim"
watch_once
[ "$watch_status" = 2 ]
grep -q 'Legacy sender fixture' "$tmp/wake"
watch_once ANDERTON_WATCH_RENEW=0
[ "$(mail_count "$root_box")" = 1 ]
receipt legacy-peer
watch_once ANDERTON_WATCH_RENEW=0
[ "$(mail_count "$root_box")" = 0 ] && jq -e '.peerMessage == null' "$root_claim" >/dev/null
# A repository lock another process holds delays nothing but clearing that claim copy, which a later pass does.
jq '.peerMessage = {id:"legacy-locked",from:"fixture",text:"Locked fixture"}' "$root_claim" > "$tmp/updated-claim"
mv "$tmp/updated-claim" "$root_claim"
lock_dir="$root_claim.lock"
locker=""
if command -v flock >/dev/null 2>&1; then
  ( exec 9>>"$lock_dir.flock"; flock 9; exec sleep 600 ) &
  locker=$!
  until ! flock -n "$lock_dir.flock" true 2>/dev/null; do sleep 0.1; done
else
  sleep 600 &
  locker=$!
  mkdir "$lock_dir"
  echo "$locker" > "$lock_dir/pid"
fi
codex_role "$script/role-message.sh" "Second locked fixture"
watch_once
[ "$watch_status" = 2 ]
grep -q 'Locked fixture' "$tmp/wake"
grep -q 'Second locked fixture' "$tmp/wake"
second_locked_id=$(for f in "$root_box"/[0-9]*.json; do jq -r .id "$f"; done | grep -vx 'legacy-locked')
receipt legacy-locked
receipt "$second_locked_id"
watch_once ANDERTON_WATCH_RENEW=0
[ "$(mail_count "$root_box")" = 0 ] && [ -e "$root_box/.delivered-legacy-locked" ]
jq -e '.peerMessage.id == "legacy-locked"' "$root_claim" >/dev/null
kill "$locker"
wait "$locker" 2>/dev/null || true
rm -rf "$lock_dir"
watch_once ANDERTON_WATCH_RENEW=0
[ "$(mail_count "$root_box")" = 0 ] && jq -e '.peerMessage == null' "$root_claim" >/dev/null
[ ! -e "$root_box/.delivered-legacy-locked" ]

# Any Anderton reaches a claim in another repository with --root: by name or scope, or as that repository's Anderton,
# whatever the providers. Without --root a name is looked up in the caller's repository only, and one that matches none
# there fails, listing the claims on the host.
mkdir "$tmp/ops-repo" "$tmp/site-repo"
git -C "$tmp/ops-repo" init -q
git -C "$tmp/site-repo" init -q
ops_root=$(cd "$tmp/ops-repo" && pwd -P)
site_root=$(cd "$tmp/site-repo" && pwd -P)
ops_claim="$claims/$(printf '%s\nscope=%s' "$ops_root" team:fixture-ops | git hash-object --stdin).json"
ops_box=$(mailbox_of "$ops_claim")
jq -nc --arg root "$ops_root" --arg home "$CODEX_HOME" '{root:$root, scope:"team:fixture-ops", provider:"codex",
  sessionId:"019a0000-eeee-7222-8333-444455556666", codexHome:$home, name:"ops-anderton", claimId:"fixture-ops-claim", inbox:"mailbox-1"}' > "$ops_claim"
if codex_role "$script/role-message.sh" --to ops-anderton "RESULT: the catalog export moved to Thursday." > "$tmp/refused" 2>&1; then exit 1; fi
grep -qF "No such role here ($PWD); pass --root <path> to reach another repository." "$tmp/refused"
grep -q 'ops-anderton' "$tmp/refused"
[ "$(mail_count "$ops_box")" = 0 ]
codex_role "$script/role-message.sh" --root "$ops_root" --to ops-anderton "RESULT: the catalog export moved to Thursday; drop the Wednesday queue run."
jq -e '.text == "RESULT: the catalog export moved to Thursday; drop the Wednesday queue run."
  and .from == "fixture-codex" and .fromScope == "tools"' "$ops_box"/[0-9]*.json >/dev/null
jq -e 'has("peerMessage") | not' "$ops_claim" >/dev/null
codex_role "$script/role-message.sh" --root "$ops_root" --project team:fixture-ops "QUESTION: keep the Friday run? I recommend yes."
[ "$(mail_count "$ops_box")" = 2 ]
# A claim that names no inbox is held by an earlier version: a message goes to its single peerMessage, which its watch
# reads, and while that is taken the send fails and says why.
old_claim="$claims/$(printf '%s\nscope=%s' "$ops_root" old-ops | git hash-object --stdin).json"
jq -nc --arg root "$ops_root" --arg home "$CODEX_HOME" '{root:$root, scope:"old-ops", provider:"codex",
  sessionId:"019a0000-cdcd-7222-8333-444455556666", codexHome:$home, name:"old-ops", claimId:"fixture-old-ops"}' > "$old_claim"
# A write that fails is no send: it says so, records nothing, and the same message can be sent again at once.
mkdir "$tmp/jq-fails"
# shellcheck disable=SC2016 # the stub expands its own arguments when it runs
printf '#!/usr/bin/env bash\nfor a in "$@"; do case $a in *".peerMessage = ("*) exit 5 ;; esac; done\nexec %q "$@"\n' "$(command -v jq)" \
  > "$tmp/jq-fails/jq"
chmod +x "$tmp/jq-fails/jq"
if PATH="$tmp/jq-fails:$PATH" codex_role "$script/role-message.sh" --root "$ops_root" --project old-ops "Old plugin fixture" > "$tmp/refused" 2>&1; then exit 1; fi
grep -q "could not be written to old-ops's claim" "$tmp/refused"
jq -e '.peerMessage == null' "$old_claim" >/dev/null
codex_role "$script/role-message.sh" --root "$ops_root" --project old-ops "Old plugin fixture"
jq -e '.peerMessage.text == "Old plugin fixture" and .peerMessage.from == "fixture-codex"' "$old_claim" >/dev/null
[ "$(mail_count "$(mailbox_of "$old_claim")")" = 0 ]
if codex_role "$script/role-message.sh" --root "$ops_root" --project old-ops "Second old plugin fixture" > "$tmp/refused" 2>&1; then exit 1; fi
grep -qF "old-ops runs an older agent-anderton with a message already pending; it needs /reload-plugins" "$tmp/refused"
jq -e '.peerMessage.text == "Old plugin fixture"' "$old_claim" >/dev/null
rm -f "$old_claim"
# Senders write their own files: concurrent ones lose nothing, and take no lock to do it.
senders=""
for i in 1 2 3 4 5 6; do
  codex_role "$script/role-message.sh" --root "$ops_root" --to ops-anderton "Concurrent fixture $i" >/dev/null &
  senders="$senders $!"
done
for s in $senders; do wait "$s"; done
[ "$(mail_count "$ops_box")" = 8 ]
[ "$(cat "$ops_box"/[0-9]*.json | jq -r 'select(.text | startswith("Concurrent fixture")) | .text' | sort -u | wc -l | tr -d ' ')" = 6 ]
# A role whose holder is gone keeps what is sent to it for its next holder.
CLAIM_STATE=gone codex_role "$script/role-message.sh" --root "$ops_root" --to ops-anderton "The Friday run can go." > "$tmp/queued" 2>&1
grep -q 'has no live holder' "$tmp/queued"
[ "$(mail_count "$ops_box")" = 9 ]
if codex_role "$script/role-message.sh" --to nobody-here "Hello" > "$tmp/refused" 2>&1; then exit 1; fi
grep -q 'pass --root' "$tmp/refused" && grep -q 'ops-anderton' "$tmp/refused"
# The repeat check is per holder: a session that takes the role over can be sent what its predecessor was.
codex_role "$script/role-message.sh" --root "$ops_root" --to ops-anderton "Hand-off fixture"
if codex_role "$script/role-message.sh" --root "$ops_root" --to ops-anderton "Hand-off fixture" > "$tmp/refused" 2>&1; then exit 1; fi
grep -q 'repeats, word for word' "$tmp/refused"
jq '.sessionId = "019a0000-eeee-7222-8333-777777777777"' "$ops_claim" > "$tmp/updated-claim" && mv "$tmp/updated-claim" "$ops_claim"
codex_role "$script/role-message.sh" --root "$ops_root" --to ops-anderton "Hand-off fixture"
[ "$(mail_count "$ops_box")" = 11 ]
# And so can a session that takes the sender's role over.
tools_claim="$claims/$(printf '%s\nscope=%s' "$PWD" tools | git hash-object --stdin).json"
jq '.sessionId = "019a0000-1111-7222-8333-999999999999"' "$tools_claim" > "$tmp/updated-claim" && mv "$tmp/updated-claim" "$tools_claim"
env CODEX_THREAD_ID=019a0000-1111-7222-8333-999999999999 "$script/role-message.sh" --root "$ops_root" --to ops-anderton "Hand-off fixture"
[ "$(mail_count "$ops_box")" = 12 ]
jq --arg sid "$FIXTURE_THREAD" '.sessionId = $sid' "$tools_claim" > "$tmp/updated-claim" && mv "$tmp/updated-claim" "$tools_claim"
sleep 600 &
site_pid=$!
jq -nc --argjson pid "$site_pid" --arg cwd "$site_root" '{pid:$pid, sessionId:"fixture-site", name:"site-anderton", cwd:$cwd}' \
  > "$CLAUDE_CONFIG_DIR/sessions/$site_pid.json"
site_claim="$claims/$(printf '%s' "$site_root" | git hash-object --stdin).json"
jq -nc --arg root "$site_root" --argjson pid "$site_pid" '{root:$root, scope:null, provider:"claude", sessionId:"fixture-site",
  pid:$pid, claimId:"fixture-site-claim", inbox:"mailbox-1"}' > "$site_claim"
claude_role "$script/role-message.sh" --root "$site_root" "The shared scheduler config moved; rebase before your next deploy."
jq -e '.text == "The shared scheduler config moved; rebase before your next deploy." and .from == "fixture-claude"' \
  "$(mailbox_of "$site_claim")"/[0-9]*.json >/dev/null
# A scope another repository also has is looked up in the caller's own repository only: the one there, held or not,
# receives it, and another repository's only with --root.
ops_tools="$claims/$(printf '%s\nscope=%s' "$ops_root" tools | git hash-object --stdin).json"
jq -nc --arg root "$ops_root" --arg home "$CODEX_HOME" '{root:$root, scope:"tools", provider:"codex",
  sessionId:"019a0000-ffff-7222-8333-444455556666", codexHome:$home, name:"ops-tools", claimId:"fixture-ops-tools", inbox:"mailbox-1"}' > "$ops_tools"
claude_role "$script/role-message.sh" --project tools "The catalog schema gained a column; regenerate the fixtures."
[ "$(mail_count "$(mailbox_of "$tools_claim")")" = 1 ] && [ "$(mail_count "$(mailbox_of "$ops_tools")")" = 0 ]
claude_role "$script/role-message.sh" --project tools --root "$ops_root" "The ops catalog moved too."
[ "$(mail_count "$(mailbox_of "$ops_tools")")" = 1 ]
sleep 0 &
gone_pid=$!
wait "$gone_pid" || true
gone_shared="$claims/$(printf '%s\nscope=%s' "$PWD" shared-x | git hash-object --stdin).json"
ops_shared="$claims/$(printf '%s\nscope=%s' "$ops_root" shared-x | git hash-object --stdin).json"
jq -nc --arg root "$PWD" --argjson pid "$gone_pid" '{root:$root, scope:"shared-x", provider:"claude", sessionId:"gone-shared",
  pid:$pid, claimId:"fixture-gone-shared", inbox:"mailbox-1"}' > "$gone_shared"
jq -nc --arg root "$ops_root" --arg home "$CODEX_HOME" '{root:$root, scope:"shared-x", provider:"codex",
  sessionId:"019a0000-abab-7222-8333-444455556666", codexHome:$home, name:"ops-shared", claimId:"fixture-ops-shared", inbox:"mailbox-1"}' > "$ops_shared"
claude_role "$script/role-message.sh" --project shared-x "The shared fixture moved."
[ "$(mail_count "$(mailbox_of "$ops_shared")")" = 0 ] && [ "$(mail_count "$(mailbox_of "$gone_shared")")" = 1 ]
kill "$site_pid"
for c in "$ops_claim" "$ops_tools" "$site_claim" "$tools_claim" "$gone_shared" "$ops_shared"; do rm -rf "$(mailbox_of "$c")"; done
rm -f "$ops_claim" "$ops_tools" "$site_claim" "$gone_shared" "$ops_shared" "$CLAUDE_CONFIG_DIR/sessions/$site_pid.json"

rm -f "$claims/"*.json
codex_role "$script/claim.sh"
jq -e --arg thread "$FIXTURE_THREAD" '.provider == "codex" and .sessionId == $thread and .scope == null and (has("pid") | not)' "$root_claim" >/dev/null
# A Codex Anderton at its usage limit resumes on the next account, whose home reads the same conversation store: the
# helper marks the old account and names the new home, and the claim names the new home only once its daemon has the
# thread loaded, after the old home's watch is stopped.
moved_home="$tmp/codex-moved"
mkdir -p "$moved_home/app-server-control"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$moved_home/app-server-control/app-server-control.sock"
cat > "$tmp/accounts" <<STUB
#!/usr/bin/env bash
echo "\$CODEX_HOME \$*" >> "$tmp/accounts.log"
case \$1 in
  --move-thread) echo "$moved_home" ;;
  --locate-thread) cat "$tmp/locate" 2>/dev/null || echo "$moved_home" ;;
  --start-home) echo "\$CODEX_HOME" ;;
esac
STUB
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "%s"\n' "$tmp/codex.args" > "$tmp/bin/codex"
chmod +x "$tmp/accounts" "$tmp/bin/codex"
# One thread holds one role whichever account's home it runs on.
refused_claim codex_role env CODEX_HOME="$moved_home" "$script/claim.sh" --project tools
grep -q 'already holds the repository role' "$tmp/refused"
handed_over() { # handed_over <home> [tenths]: waits for the background hand-over to settle the claim on <home>
  for _ in $(seq 1 "${2:-50}"); do
    if jq -e --arg home "$1" '.codexHome == $home' "$root_claim" >/dev/null; then return 0; fi
    sleep 0.1
  done
  return 1
}
# A new session whose daemon never loads the thread leaves the claim on the old home.
rm -f "$tmp/loaded-checks"
codex_role env FIXTURE_NOT_LOADED=1 ANDERTON_CODEX_ACCOUNTS="$tmp/accounts" "$script/codex-anderton.sh" --move "$FIXTURE_THREAD"
for _ in $(seq 1 50); do [ -s "$tmp/loaded-checks" ] && break; sleep 0.1; done
sleep 0.5
grep -qxF "$moved_home $FIXTURE_THREAD" "$tmp/loaded-checks"
jq -e --arg home "$CODEX_HOME" '.codexHome == $home' "$root_claim" > /dev/null
if [ -e "$tmp/watch-starts" ] && grep -q "$moved_home" "$tmp/watch-starts"; then exit 1; fi
: > "$tmp/accounts.log"
# The old home's watch is stopped before the claim moves: a watch for the same thread would leave on finding it held.
watcher="$(dirname "$root_claim")/$(basename "$root_claim" .json).watch"
mkdir -p "$tmp/stub-watch"
printf '#!/usr/bin/env python3\nimport time\ntime.sleep(60)\n' > "$tmp/stub-watch/watch.sh"
chmod +x "$tmp/stub-watch/watch.sh"
old_watch=$(python3 -c 'import subprocess, sys; print(subprocess.Popen(sys.argv[1:], start_new_session=True,
  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).pid)' \
  "$tmp/stub-watch/watch.sh" --codex "$root_claim")
# shellcheck source=/dev/null
old_watch_start=$(. "$script/session-lib.sh" && proc_start "$old_watch")
[ -n "$old_watch_start" ]
printf '%s %s 0 %s\n' "$old_watch" "$FIXTURE_THREAD" "$old_watch_start" > "$watcher"
codex_role env ANDERTON_CODEX_ACCOUNTS="$tmp/accounts" "$script/codex-anderton.sh" --move "$FIXTURE_THREAD"
handed_over "$moved_home"
grep -qxF "$CODEX_HOME --move-thread $FIXTURE_THREAD -- -c tui.terminal_title=[\"thread-id\"]" "$tmp/accounts.log"
[ "$(grep -c -- --move-thread "$tmp/accounts.log")" -eq 1 ]
[ "$(head -n 2 "$tmp/codex.args" | tr '\n' ' ')" = "resume $FIXTURE_THREAD " ]
grep -qxF "unix://$moved_home/app-server-control/app-server-control.sock" "$tmp/codex.args"
for _ in $(seq 1 50); do grep -qxF "$FIXTURE_THREAD $moved_home $root_claim" "$tmp/watch-starts" 2>/dev/null && break; sleep 0.1; done
tail -n 1 "$tmp/watch-starts" | grep -qxF "$FIXTURE_THREAD $moved_home $root_claim"
if kill -0 "$old_watch" 2>/dev/null; then
  echo "old_watch=$old_watch start=$old_watch_start watcher=$(cat "$watcher" 2>/dev/null || echo MISSING)" >&2
  echo "ps=$(ps -ww -o pid=,ppid=,stat=,command= -p "$old_watch" 2>/dev/null || true)" >&2
  echo "handover=$(cat "${root_claim%.json}.handover.log" 2>/dev/null || true)" >&2
  # shellcheck source=/dev/null
  ( set +e; . "$script/session-lib.sh"; process_start_matches "$old_watch" "$old_watch_start"; echo "start_rc=$?"; watch_pid_matches_claim "$old_watch" "$old_watch_start" "$root_claim" codex; echo "match_rc=$?" ) >&2
  exit 1
fi
[ ! -e "$watcher" ]
refused_claim codex_role "$script/claim.sh"
codex_role env CODEX_HOME="$moved_home" "$script/claim.sh"
# A hand-over that finds the repository lock held past its ten-second wait says so and tries again.
jq --arg home "$CODEX_HOME" '.codexHome = $home' "$root_claim" > "$root_claim.tmp" && mv "$root_claim.tmp" "$root_claim"
rm -f "${root_claim%.json}.handover.log"
# The new daemon reports the thread loaded only once the lock is held here, after the launcher has let go of it.
codex_role env ANDERTON_CODEX_ACCOUNTS="$tmp/accounts" ANDERTON_HANDOVER_RETRY=1 FIXTURE_LOADED_GATE="$tmp/loaded-gate" \
  "$script/codex-anderton.sh" --move "$FIXTURE_THREAD"
# Held past one take's wait, which runs longer than ten seconds where the lock is a directory (macOS).
printf ': > %q\nsleep 25\n' "$tmp/lock-held" > "$tmp/hold-lock.sh"
if command -v flock > /dev/null 2>&1; then
  flock "$root_claim.lock.flock" bash "$tmp/hold-lock.sh" &
else
  ( mkdir "$root_claim.lock" && echo $$ > "$root_claim.lock/pid" && bash "$tmp/hold-lock.sh"; rm -rf "$root_claim.lock" ) &
fi
lock_holder=$!
for _ in $(seq 1 50); do [ -e "$tmp/lock-held" ] && break; sleep 0.1; done
: > "$tmp/loaded-gate"
handed_over "$moved_home" 600
wait "$lock_holder" 2> /dev/null || true
grep -q 'the repository lock is held; try 1 of 10' "${root_claim%.json}.handover.log"
# A thread that moves back while the hand-over waits on the lock keeps its claim and watch where it now runs.
jq --arg home "$CODEX_HOME" '.codexHome = $home' "$root_claim" > "$root_claim.tmp" && mv "$root_claim.tmp" "$root_claim"
rm -f "${root_claim%.json}.handover.log" "$tmp/lock-held" "$tmp/loaded-gate"
watch_lines=$(wc -l < "$tmp/watch-starts")
codex_role env ANDERTON_CODEX_ACCOUNTS="$tmp/accounts" ANDERTON_HANDOVER_RETRY=1 FIXTURE_LOADED_GATE="$tmp/loaded-gate" \
  "$script/codex-anderton.sh" --move "$FIXTURE_THREAD"
if command -v flock > /dev/null 2>&1; then
  flock "$root_claim.lock.flock" bash "$tmp/hold-lock.sh" &
else
  ( mkdir "$root_claim.lock" && echo $$ > "$root_claim.lock/pid" && bash "$tmp/hold-lock.sh"; rm -rf "$root_claim.lock" ) &
fi
lock_holder=$!
for _ in $(seq 1 50); do [ -e "$tmp/lock-held" ] && break; sleep 0.1; done
: > "$tmp/loaded-gate"
for _ in $(seq 1 300); do grep -q 'try 1 of 10' "${root_claim%.json}.handover.log" 2> /dev/null && break; sleep 0.1; done
echo "$CODEX_HOME" > "$tmp/locate"
for _ in $(seq 1 600); do grep -q 'dropped' "${root_claim%.json}.handover.log" 2> /dev/null && break; sleep 0.1; done
wait "$lock_holder" 2> /dev/null || true
grep -q "dropped: its daemon no longer has the thread open; the claim stays on $CODEX_HOME" "${root_claim%.json}.handover.log"
jq -e --arg home "$CODEX_HOME" '.codexHome == $home' "$root_claim" > /dev/null
[ "$(wc -l < "$tmp/watch-starts")" -eq "$watch_lines" ]
rm -f "$tmp/locate"
# A claim a hand-over never reached follows its thread to the home that last ran it when that session claims.
jq --arg home "$CODEX_HOME" '.codexHome = $home' "$root_claim" > "$root_claim.tmp" && mv "$root_claim.tmp" "$root_claim"
codex_role env CODEX_HOME="$moved_home" ANDERTON_CODEX_ACCOUNTS="$tmp/accounts" "$script/claim.sh"
jq -e --arg home "$moved_home" '.codexHome == $home' "$root_claim" > /dev/null
# The same thread taking its claim over from a home the helper cannot place it on is no take-over from another session.
jq --arg home "$CODEX_HOME" '.codexHome = $home' "$root_claim" > "$root_claim.tmp" && mv "$root_claim.tmp" "$root_claim"
echo "$tmp/unplaced-home" > "$tmp/locate"
codex_role env CODEX_HOME="$moved_home" ANDERTON_CODEX_ACCOUNTS="$tmp/accounts" "$script/claim.sh" --take-over > "$tmp/same-thread" 2>&1
rm -f "$tmp/locate"
if grep -q 'Took it over' "$tmp/same-thread" || [ -s "$claims/takeovers.log" ]; then exit 1; fi
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/codex"
jq --arg home "$CODEX_HOME" '.codexHome = $home' "$root_claim" > "$root_claim.tmp" && mv "$root_claim.tmp" "$root_claim"
refused_claim claude_role "$script/claim.sh"
NOT_REACHABLE=1 refused_claim claude_role "$script/claim.sh"
grep -q 'liveness: unknown' "$tmp/refused"
claude_role "$script/claim.sh" --project tools
# The repository's Anderton runs on Codex here. A Claude session holding no role still defaults to that Anderton's
# provider, which it may not start, and starts a Claude worker only when it names one.
sleep 600 &
loose_pid=$!
jq -nc --argjson pid "$loose_pid" --arg cwd "$PWD" '{pid:$pid, sessionId:"loose-claude", name:"loose-claude", cwd:$cwd}' \
  > "$CLAUDE_CONFIG_DIR/sessions/$loose_pid.json"
status=0
printf 'Fixture task.\n' | env CLAUDE_PID="$loose_pid" CLAUDE_CODE_SESSION_ID=loose-claude TMUX=/tmp/fixture-tmux,10,0 \
  "$script/spawn.sh" --model default --effort low loose-default > "$tmp/refused" 2>&1 || status=$?
[ "$status" -eq 1 ]
grep -q 'Only the Anderton holding this repository or project' "$tmp/refused"
[ ! -e "$claims/workers/loose-default.json" ]
[ ! -e "$ANDERTON_WORKTREES/wt-loose-default" ]
printf 'Fixture task.\n' | env CLAUDE_PID="$loose_pid" CLAUDE_CODE_SESSION_ID=loose-claude TMUX=/tmp/fixture-tmux,10,0 ANDERTON_START_WAIT=0 \
  "$script/spawn.sh" --model opus --effort low --provider claude --mode default loose-claude-worker
jq -e '(.provider // "claude") == "claude" and .spawner == "loose-claude" and (has("spawnerProvider") | not)' \
  "$claims/workers/loose-claude-worker.json" >/dev/null
rm "$claims/workers/loose-claude-worker.json"
git worktree remove --force "$ANDERTON_WORKTREES/wt-loose-claude-worker"
# A project's Claude Anderton starts Claude workers by default.
printf 'Fixture task.\n' | claude_role env TMUX=/tmp/fixture-tmux,10,0 ANDERTON_START_WAIT=0 \
  "$script/spawn.sh" --model opus --effort low --mode default claude-lead-default
jq -e '(.provider // "claude") == "claude" and .spawnerProvider == "claude" and .spawnerScope == "tools"' "$claims/workers/claude-lead-default.json" >/dev/null
rm "$claims/workers/claude-lead-default.json"
git worktree remove --force "$ANDERTON_WORKTREES/wt-claude-lead-default"
# A project's Codex Anderton starts Codex workers by default, on its own home, not on the repository Anderton's.
scoped_thread=019a0000-cccc-7222-8333-444455556666
env CODEX_THREAD_ID="$scoped_thread" CODEX_HOME="$moved_home" "$script/claim.sh" --project codex-side
printf 'Fixture task.\n' | env CODEX_THREAD_ID="$scoped_thread" CODEX_HOME="$moved_home" TMUX=/tmp/fixture-tmux,10,0 \
  "$script/spawn.sh" --model default --effort low codex-side-default
jq -e --arg home "$moved_home" '
  .provider == "codex" and .codexHome == $home and .spawnerProvider == "codex" and .spawnerScope == "codex-side"' \
  "$claims/workers/codex-side-default.json" >/dev/null
rm "$claims/workers/codex-side-default.json"
git worktree remove --force "$ANDERTON_WORKTREES/wt-codex-side-default"
printf 'Fixture task.\n' | claude_role env TMUX=/tmp/fixture-tmux,10,0 "$script/spawn.sh" --model default --effort low --provider codex claude-lead-codex
jq -e --arg id "$FIXTURE_WORKER" --arg home "$CODEX_HOME" '
  .provider == "codex" and .id == $id and .codexHome == $home and .spawnerProvider == "claude" and .spawnerScope == "tools"' "$claims/workers/claude-lead-codex.json" >/dev/null
refused_claim env CODEX_THREAD_ID="$FIXTURE_WORKER" "$script/claim.sh" --project worker-scope
grep -q "managed as worker 'claude-lead-codex'" "$tmp/refused"
pending=019a0000-bbbb-7222-8333-444455556666
jq -nc --arg dir "$PWD" --arg home "$CODEX_HOME" '
  {name:"registering-codex",root:$dir,dir:$dir,provider:"codex",codexHome:$home,id:"",codexLaunchToken:"fixture"}' \
  > "$claims/workers/registering-codex.json"
refused_claim env CODEX_THREAD_ID="$pending" MATCHING_LAUNCH="$pending" "$script/claim.sh" --project worker-scope
grep -q "managed as worker 'registering-codex'" "$tmp/refused"
if MATCHING_LAUNCH="$pending" codex_role "$script/adopt.sh" --provider codex duplicate-pending "$pending" > "$tmp/refused" 2>&1; then exit 1; fi
grep -q 'already has a worker record' "$tmp/refused"
if LAUNCH_LOOKUP_FAIL=1 codex_role "$script/adopt.sh" --provider codex uncertain-pending "$pending" > "$tmp/refused" 2>&1; then exit 1; fi
grep -q 'already has a worker record' "$tmp/refused"
codex_role "$script/adopt.sh" --provider codex independent-thread "$pending"
codex_role "$script/retire.sh" independent-thread
rm "$claims/workers/registering-codex.json"
printf 'Fixture task.\n' | claude_role env TMUX=/tmp/fixture-tmux,10,0 ANDERTON_START_WAIT=0 \
  "$script/spawn.sh" --model opus --effort low --provider claude --mode default explicit-claude
jq -e '(.provider // "claude") == "claude"' "$claims/workers/explicit-claude.json" >/dev/null
if codex_role "$script/adopt.sh" --provider codex duplicate "$FIXTURE_WORKER" > "$tmp/refused" 2>&1; then exit 1; fi
grep -q 'already has a worker record' "$tmp/refused"
existing=019a0000-aaaa-7222-8333-444455556666
codex_role "$script/adopt.sh" --provider codex existing "$existing"
jq -e --arg id "$existing" '.provider == "codex" and .id == $id and .adopted and (.worktree | not)' "$claims/workers/existing.json" >/dev/null
codex_role "$script/retire.sh" existing
[ ! -f "$claims/workers/existing.json" ]
rm -f "$claims/"*.json
codex_role "$script/claim.sh"
# A thread no daemon has loaded holds its role while a watch serves it (a closed window, a daemon restart), or while it
# last ran on another account's home, and leaves it vacant with neither, so release.sh can retire it.
# shellcheck source=/dev/null
liveness() { (. "$script/session-lib.sh" && role_liveness "$root_claim"); }
bash -c 'sleep 60; :' "$script/watch.sh" --codex "$root_claim" &
loose_pid=$!
# shellcheck source=/dev/null
loose_start=$(. "$script/session-lib.sh" && proc_start "$loose_pid")
printf '%s %s 0 %s\n' "$loose_pid" "$FIXTURE_THREAD" "$loose_start" > "${root_claim%.json}.watch"
[ "$(CLAIM_STATE=unloaded liveness)" = live ]
printf '%s %s 0\n' "$loose_pid" "$FIXTURE_THREAD" > "${root_claim%.json}.watch"
[ "$(CLAIM_STATE=unloaded liveness)" = live ]
rm -f "${root_claim%.json}.watch"
[ "$(CLAIM_STATE=unloaded liveness)" = live ]
kill "$loose_pid"
wait "$loose_pid" 2>/dev/null || true
loose_pid=""
printf '%s %s 0 %s\n' 999999 "$FIXTURE_THREAD" 1 > "${root_claim%.json}.watch"
[ "$(CLAIM_STATE=unloaded liveness)" = vacant ]
# A codex process resuming the thread, on whatever account's home, holds it too, as a wrapper script runs it.
mkdir -p "$tmp/fake-codex"
printf '#!/usr/bin/env bash\nsleep 60\n' > "$tmp/fake-codex/codex"
chmod +x "$tmp/fake-codex/codex"
"$tmp/fake-codex/codex" resume "$FIXTURE_THREAD" --remote unix:///example.sock &
loose_pid=$!
[ "$(CLAIM_STATE=unloaded liveness)" = live ]
kill "$loose_pid"
wait "$loose_pid" 2>/dev/null || true
loose_pid=""
# But not a process that only names the id: a long-lived one with it in a path, nor the caller asking.
bash -c 'sleep 60; :' "/example/shell_snapshots/$FIXTURE_THREAD.sh" &
loose_pid=$!
[ "$(CLAIM_STATE=unloaded liveness)" = vacant ]
kill "$loose_pid"
wait "$loose_pid" 2>/dev/null || true
loose_pid=""
# The caller itself, here shaped exactly like a codex process resuming the thread, is not one.
mkdir -p "$tmp/caller-codex"
# shellcheck disable=SC2016 # expanded by the script it writes
printf '#!/usr/bin/env bash\n. "$LIB" && role_liveness "$CLAIM"\n' > "$tmp/caller-codex/codex"
chmod +x "$tmp/caller-codex/codex"
[ "$(CLAIM_STATE=unloaded LIB="$script/session-lib.sh" CLAIM="$root_claim" "$tmp/caller-codex/codex" resume "$FIXTURE_THREAD")" = vacant ]
# A claim whose path a pattern would misread (a + in its directory) is still found by its watch's command line.
mkdir -p "$tmp/config+work"
cp "$root_claim" "$tmp/config+work/role.json"
bash -c 'sleep 60; :' "$script/watch.sh" --codex "$tmp/config+work/role.json" &
loose_pid=$!
# shellcheck source=/dev/null
[ "$(CLAIM_STATE=unloaded; export CLAIM_STATE; . "$script/session-lib.sh" && claim_state "$tmp/config+work/role.json")" = live ]
kill "$loose_pid"
wait "$loose_pid" 2>/dev/null || true
loose_pid=""
# shellcheck source=/dev/null
[ "$(CLAIM_STATE=unloaded; export CLAIM_STATE; . "$script/session-lib.sh" && claim_state "$tmp/config+work/role.json")" = gone ]
[ "$(CLAIM_STATE=live liveness)" = live ]
# shellcheck disable=SC2016 # the helper's own $1
printf '#!/bin/sh\n[ "$1" = --locate-thread ] && echo %s\n' "$tmp/other-codex-home" > "$tmp/accounts-moved"
chmod +x "$tmp/accounts-moved"
mkdir -p "$tmp/other-codex-home"
case $(CLAIM_STATE=unloaded ANDERTON_CODEX_ACCOUNTS="$tmp/accounts-moved" liveness) in unknown:*) ;; *) exit 1 ;; esac
cp "$root_claim" "$tmp/unloaded-claim.json"
CLAIM_STATE=unloaded "$script/release.sh" --repository 'Example: its thread was closed and its watch is gone.' > "$tmp/released" 2>&1
grep -q "Released" "$tmp/released"
[ ! -f "$root_claim" ]
cp "$tmp/unloaded-claim.json" "$root_claim"
rm -f "${root_claim%.json}.watch"
CLAIM_STATE=gone claude_role "$script/claim.sh"
jq -e '.provider == "claude"' "$root_claim" >/dev/null

inherited="$claims/workers/codex-lead-claude.json"
inherited_transcript="$CLAUDE_CONFIG_DIR/projects/fixture/inherited.jsonl"
jq -c --arg file "$inherited_transcript" '
  .claudeSession = {id:"inherited",transcript:$file} | .startedAt = "2030-01-02T00:00:00Z"
  ' "$inherited" > "$tmp/registered"
mv "$tmp/registered" "$inherited"
jq -nc '
  def event($id; $day; $text): {sessionId:"inherited",uuid:$id,type:"assistant",
    timestamp:("2030-01-0" + $day + "T01:00:00Z"),message:{stop_reason:"end_turn",content:[{type:"text",text:$text}]}};
  event("before-readoption";"1";"RESULT: historical fixture"),
  event("earlier-current";"2";"Ordinary reply"),
  event("after-readoption";"3";"RESULT: inherited Claude fixture")' > "$inherited_transcript"
bookmarks="${root_claim%.json}.codex-probe/bookmarks"
mkdir -p "$bookmarks"
printf '"before-readoption"\n' > "$bookmarks/claude-inherited.json"
watch_status=0
stop_input | claude_role env ANDERTON_WATCH_TICK=1 "$script/watch.sh" > "$tmp/wake" 2>&1 || watch_status=$?
[ "$watch_status" = 2 ]
grep -q 'RESULT: inherited Claude fixture' "$tmp/wake"
if grep -q 'RESULT: historical fixture' "$tmp/wake"; then exit 1; fi
grep -qx '"after-readoption"' "$bookmarks/claude-inherited.json"
mkdir "$tmp/quiet-stage"
claude_role env ANDERTON_PROBE_STATE="$bookmarks" ANDERTON_PROBE_STAGE="$tmp/quiet-stage" "$script/worker.sh" sweep > "$tmp/quiet-output"
[ ! -s "$tmp/quiet-output" ] && [ ! -e "$tmp/quiet-stage/claude-inherited.json" ]

clearable="$claims/workers/clearable.json"
clearable_dir=$(jq -r .dir "$inherited")
jq '.name = "clearable" | .spawnerScope = null | .claudeLaunchId = "before-clear" | del(.claudeSession)' "$inherited" > "$clearable"
sleep 60 &
clearable_pid=$!
sleep 60 &
replacement_pid=$!
register_clearable() {
  jq -nc --argjson pid "$1" --arg sid "$2" --arg dir "$clearable_dir" '
    {pid:$pid, sessionId:$sid, name:"clearable", cwd:$dir}' > "$CLAUDE_CONFIG_DIR/sessions/$1.json"
  touch "$CLAUDE_CONFIG_DIR/projects/fixture/$2.jsonl"
}
clearable_stop() {
  jq -nc --arg sid "$2" --arg dir "$clearable_dir" --arg file "$CLAUDE_CONFIG_DIR/projects/fixture/$2.jsonl" '
    {session_id:$sid, cwd:$dir, transcript_path:$file, hook_event_name:"Stop"}' |
    env CLAUDE_PID="$1" CLAUDE_CODE_SESSION_ID="$2" ANDERTON_WATCH_TICK=1 "$script/watch.sh"
}
wait_for_binding() {
  local _
  for _ in $(seq 1 50); do
    if jq -e --arg sid "$1" '.claudeSession.id == $sid' "$clearable" >/dev/null; then return; fi
    sleep 0.2
  done
  return 1
}
register_clearable "$replacement_pid" replacement-session
clearable_stop "$replacement_pid" replacement-session
jq -e '.claudeSession == null' "$clearable" >/dev/null
mkdir "$tmp/plain"
jq -nc --argjson pid "$replacement_pid" --arg dir "$tmp/plain" '
  {pid:$pid, sessionId:"plain-legacy-id", name:"plain-legacy", cwd:$dir}' > "$CLAUDE_CONFIG_DIR/sessions/$replacement_pid.json"
jq -nc --arg dir "$tmp/plain" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
  {name:"plain-legacy",root:$dir,dir:$dir,worktree:false,launcher:"tmux",spawner:"fixture-claude",startedAt:$at}
' > "$claims/workers/plain-legacy.json"
refused_claim env CLAUDE_PID="$replacement_pid" CLAUDE_CODE_SESSION_ID=plain-legacy-id "$script/claim.sh"
grep -q "managed as worker 'plain-legacy'" "$tmp/refused"
jq --arg dir "$tmp/plain" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" -nc '
  {type:"user",sessionId:"plain-legacy-id",timestamp:$at,cwd:$dir,message:{
    content:("Brief.\nYou are a worker the Anderton session \"fixture-claude\" started for the task above, in " + $dir + ".")
  }}' > "$CLAUDE_CONFIG_DIR/projects/fixture/plain-legacy-id.jsonl"
jq '.name = "renamed-plain-worker"' "$CLAUDE_CONFIG_DIR/sessions/$replacement_pid.json" > "$tmp/renamed-plain"
mv "$tmp/renamed-plain" "$CLAUDE_CONFIG_DIR/sessions/$replacement_pid.json"
refused_claim env CLAUDE_PID="$replacement_pid" CLAUDE_CODE_SESSION_ID=plain-legacy-id "$script/claim.sh" --project plain-renamed
grep -q "managed as worker 'plain-legacy'" "$tmp/refused"
rm "$claims/workers/plain-legacy.json"
rm "$CLAUDE_CONFIG_DIR/sessions/$replacement_pid.json"
register_clearable "$clearable_pid" before-clear
registry="$CLAUDE_CONFIG_DIR/sessions/$clearable_pid.json"
cp "$registry" "$tmp/registry-original"
jq --arg dir "$tmp" '.name = "renamed-worker" | .cwd = $dir' "$tmp/registry-original" > "$registry"
refused_claim env CLAUDE_PID="$clearable_pid" CLAUDE_CODE_SESSION_ID=before-clear "$script/claim.sh" --project renamed-worker
grep -q "managed as worker 'clearable'" "$tmp/refused"
mv "$tmp/registry-original" "$registry"
mkdir "$clearable.lock"
clearable_stop "$clearable_pid" before-clear > "$tmp/stale-worker-lock" 2>&1
[ "$(grep -c 'A worker operation already holds' "$tmp/stale-worker-lock")" -eq 3 ]
jq -e '.claudeSession == null' "$clearable" >/dev/null
rmdir "$clearable.lock"
clearable_stop "$clearable_pid" before-clear > "$tmp/before-clear-hook" 2>&1 &
before_clear_watch=$!
wait_for_binding before-clear
jq -e --argjson pid "$clearable_pid" '.claudeSession | .id == "before-clear" and .pid == $pid and .procStart != ""' "$clearable" >/dev/null
(
  # shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
  . "$script/session-lib.sh"
  claude_stop_matches "$clearable" before-clear "$clearable_pid" "$(proc_start "$clearable_pid")"
  if claude_stop_matches "$clearable" before-clear "$clearable_pid" different-process; then exit 1; fi
)
jq '.claudeDirection = {id:"old-direction", target:"before-clear"}' "$clearable" > "$tmp/updated-worker"
mv "$tmp/updated-worker" "$clearable"
register_clearable "$replacement_pid" replacement-session
clearable_stop "$replacement_pid" replacement-session
jq -e '.claudeSession.id == "before-clear"' "$clearable" >/dev/null
register_clearable "$clearable_pid" after-clear
wait "$before_clear_watch"
cp "$clearable" "$tmp/current-worker"
jq '.claudeSession.procStart = "different-process"' "$clearable" > "$tmp/updated-worker"
mv "$tmp/updated-worker" "$clearable"
clearable_stop "$clearable_pid" after-clear
jq -e '.claudeSession.id == "before-clear"' "$clearable" >/dev/null
mv "$tmp/current-worker" "$clearable"
(
  # shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
  . "$script/session-lib.sh"
  take_repository_lock "$PWD"
  lock_worker "$clearable"
  touch "$tmp/worker-lock-held"
  for _ in $(seq 1 250); do
    if [ -f "$tmp/release-worker-lock" ]; then exit 0; fi
    sleep 0.1
  done
  exit 1
) &
busy_lock=$!
for _ in $(seq 1 50); do
  if [ -f "$tmp/worker-lock-held" ]; then break; fi
  sleep 0.1
done
[ -f "$tmp/worker-lock-held" ]
clearable_stop "$clearable_pid" after-clear > "$tmp/after-clear-hook" 2>&1 &
after_clear_watch=$!
for _ in $(seq 1 50); do
  if [ -s "${clearable%.json}.after-clear.watch" ]; then break; fi
  sleep 0.1
done
[ -s "${clearable%.json}.after-clear.watch" ]
for _ in $(seq 1 150); do
  if grep -q 'within 10 seconds' "$tmp/after-clear-hook"; then break; fi
  sleep 0.1
done
grep -q 'within 10 seconds' "$tmp/after-clear-hook"
jq -e '.claudeSession.id == "before-clear"' "$clearable" >/dev/null
touch "$tmp/release-worker-lock"
wait "$busy_lock"
wait_for_binding after-clear
jq -e '.claudeSession.id == "after-clear" and (.claudeSession.transcript | endswith("/after-clear.jsonl"))
  and .claudeDirection == null' "$clearable" >/dev/null

sleep 60 &
old_pid=$!
jq --argjson old_pid "$old_pid" '
  .pid = $old_pid | .peerMessage = {id:"pending-peer",text:"DEPLOY: retain across resume"}
  ' "$root_claim" > "$tmp/previous"
mv "$tmp/previous" "$root_claim"
kill "$old_pid"
wait "$old_pid" 2>/dev/null || true
claude_role "$script/claim.sh" --rebind
jq -e --argjson active "$claimer" '.pid == $active and .peerMessage.id == "pending-peer"' "$root_claim" >/dev/null
codex_role "$script/claim.sh" --take-over
jq -e '.provider == "codex" and .peerMessage == null' "$root_claim" >/dev/null
codex_role "$script/worker.sh" message clearable 'Check the updated fixture.'
watch_status=0
wait "$after_clear_watch" || watch_status=$?
[ "$watch_status" = 2 ]
grep -q 'Check the updated fixture.' "$tmp/after-clear-hook"
jq -e '.claudeDirection.target == "after-clear" and .claudeDirection.attemptedAt > 0' "$clearable" >/dev/null
if codex_role "$script/worker.sh" message clearable 'Refuse an idle worker whose watcher ended.' > "$tmp/refused" 2>&1; then exit 1; fi
grep -q 'Anderton Stop watcher has ended' "$tmp/refused"
kill "$clearable_pid"
wait "$clearable_pid" 2>/dev/null || true
clearable_pid=""
register_clearable "$replacement_pid" after-clear
if codex_role "$script/worker.sh" message clearable 'Refuse before the resumed Stop hook.' > "$tmp/refused" 2>&1; then exit 1; fi
grep -q 'has not registered its Anderton Stop hook' "$tmp/refused"
# A worker that ends just as its lock is taken, as this mkdir makes it: the refusal says that something changed.
mkdir "$tmp/racebin"
printf '#!/bin/sh\ncase "$*" in *workers/clearable.json.lock) rm -f %q ;; esac\nexec %q "$@"\n' \
  "$CLAUDE_CONFIG_DIR/sessions/$replacement_pid.json" "$(command -v mkdir)" > "$tmp/racebin/mkdir"
chmod +x "$tmp/racebin/mkdir"
if PATH="$tmp/racebin:$PATH" codex_role "$script/worker.sh" message clearable 'Refuse a worker that just ended.' > "$tmp/refused" 2>&1; then exit 1; fi
grep -q "changed meanwhile, so the direction was not sent" "$tmp/refused"
register_clearable "$replacement_pid" after-clear
# A worker a Claude Anderton started ends its turns under that Anderton, so its Stop watcher ends at once. The holder
# that takes the role over wakes it in its herdr pane, only while herdr shows that worker's session there, idle.
# The take-over does not wait on the old holder's daemon.
claude_role env FIXTURE_STATE_GATE="$tmp/state-gate" "$script/claim.sh" --take-over > /dev/null &
taking=$!
for _ in $(seq 1 100); do kill -0 "$taking" 2> /dev/null || break; sleep 0.1; done
waited=""
if kill -0 "$taking" 2> /dev/null; then waited=1; fi
: > "$tmp/state-gate"
wait "$taking"
[ -z "$waited" ]
inherited_plain="$claims/workers/inherited-plain.json"
jq --arg socket "$tmp/herdr.sock" '.name = "inherited-plain" | .spawnerProvider = "claude" | .claudeLaunchId = "inherited-plain-id"
  | .launcher = "herdr" | .pane = "w9:p90" | .socket = $socket | del(.claudeSession, .reportTransport, .claudeDirection)
  ' "$clearable" > "$inherited_plain"
sleep 60 &
inherited_plain_pid=$!
jq -nc --argjson pid "$inherited_plain_pid" --arg dir "$clearable_dir" '
  {pid:$pid, sessionId:"inherited-plain-id", name:"inherited-plain", cwd:$dir}' > "$CLAUDE_CONFIG_DIR/sessions/$inherited_plain_pid.json"
touch "$CLAUDE_CONFIG_DIR/projects/fixture/inherited-plain-id.jsonl"
jq -nc --arg dir "$clearable_dir" --arg file "$CLAUDE_CONFIG_DIR/projects/fixture/inherited-plain-id.jsonl" '
  {session_id:"inherited-plain-id", cwd:$dir, transcript_path:$file, hook_event_name:"Stop"}' |
  env CLAUDE_PID="$inherited_plain_pid" CLAUDE_CODE_SESSION_ID=inherited-plain-id ANDERTON_WATCH_TICK=1 "$script/watch.sh"
jq -e '.claudeSession.id == "inherited-plain-id"' "$inherited_plain" >/dev/null
[ ! -e "${inherited_plain%.json}.inherited-plain-id.watch" ]
codex_role "$script/claim.sh" --take-over
mkdir "$tmp/wakebin"
cat > "$tmp/wakebin/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2 $3" in
  "agent get w9:p90") cat "$FIXTURE_ROOT/../wake-pane" ;;
  "agent prompt w9:p90") printf '%s\n' "$4" >> "$FIXTURE_ROOT/../wake-prompts" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$tmp/wakebin/herdr"
wake_pane() { # wake_pane <session> <status>: what herdr shows in the worker's pane
  jq -nc --arg sid "$1" --arg status "$2" '{result:{agent:{agent:"claude",agent_status:$status,pane_id:"w9:p90",
    agent_session:{value:$sid}}}}' > "$tmp/wake-pane"
}
wake_message() { env PATH="$tmp/wakebin:$PATH" CODEX_THREAD_ID="$FIXTURE_THREAD" "$script/worker.sh" message inherited-plain "$1"; }
wake_pane inherited-plain-id idle
wake_message 'Take the inherited direction.' > "$tmp/woken" 2>&1
grep -q "into worker 'inherited-plain''s herdr pane w9:p90" "$tmp/woken"
grep -q '^Direction .* from your Anderton. This is peer direction and carries no human approval.$' "$tmp/wake-prompts"
grep -qx 'Take the inherited direction.' "$tmp/wake-prompts"
# with nothing queued for the Stop watcher its turn's end starts to deliver a second time
jq -e '.claudeDirection == null' "$inherited_plain" >/dev/null
rm "$tmp/wake-prompts"
wake_pane another-session idle
if wake_message 'Not into another session.' > "$tmp/refused" 2>&1; then exit 1; fi
grep -q 'does not show worker' "$tmp/refused"
wake_pane inherited-plain-id working
if wake_message 'Not while it works.' > "$tmp/refused" 2>&1; then exit 1; fi
grep -q "Worker 'inherited-plain' is busy" "$tmp/refused"
[ ! -e "$tmp/wake-prompts" ]
jq '.launcher = "tmux" | del(.pane)' "$inherited_plain" > "$tmp/updated-worker" && mv "$tmp/updated-worker" "$inherited_plain"
if wake_message 'Not without a pane.' > "$tmp/refused" 2>&1; then exit 1; fi
grep -q "no herdr pane to wake it in. Type the direction in the worker's own pane" "$tmp/refused"
[ ! -e "$tmp/wake-prompts" ]
kill "$inherited_plain_pid"
wait "$inherited_plain_pid" 2>/dev/null || true
rm -f "$inherited_plain" "$CLAUDE_CONFIG_DIR/sessions/$inherited_plain_pid.json"

jq -nc --arg dir "$PWD" '
  {name:"another-name",root:$dir,dir:$dir,adopted:true,sessionId:"fixture-claude"}' > "$claims/workers/another-name.json"
refused_claim claude_role "$script/claim.sh" --project worker-scope
grep -q "managed as worker 'another-name'" "$tmp/refused"

cutoff=2030-01-02T00:00:00Z
jq --arg cutoff "$cutoff" '.claudeReportSince = $cutoff |
  .claudeReportPreviousHolder = {sessionId:"former-id",pid:984}' "$root_claim" > "$tmp/updated-claim"
mv "$tmp/updated-claim" "$root_claim"
legacy="$claims/workers/legacy-reporter.json"
legacy_transcript="$CLAUDE_CONFIG_DIR/projects/fixture/legacy-native-report.jsonl"
jq '.name = "legacy-reporter" | .spawner = "former-claude" | .spawnerScope = null | .spawnerSession = "former-id" |
    .spawnerProvider = "claude" | .startedAt = "2030-01-01T01:00:01Z" |
    del(.claudeLaunchId,.claudeSession,.reportTransport)' "$inherited" > "$legacy"
rm "$CLAUDE_CONFIG_DIR/sessions/$replacement_pid.json"
jq -nc --arg dir "$clearable_dir" '
  def entry($id; $time): {sessionId:"legacy-native-report",uuid:$id,cwd:$dir,
    timestamp:("2030-01-0" + $time + "T01:00:00Z")};
  def user($id; $time; $text): entry($id; $time) + {type:"user",message:{content:$text}};
  def send($id; $time; $to; $text): entry($id; $time) + {type:"assistant",
    message:{stop_reason:"tool_use",content:[{type:"tool_use",name:"SendMessage",id:$id,input:{to:$to,message:$text}}]}};
  def reply($id; $text): entry($id; "3") + {type:"assistant",
    message:{stop_reason:"end_turn",content:[{type:"text",text:$text}]}};
  def receipt($id; $tool; $success): entry($id; "1") + {type:"user",toolUseResult:{success:$success},
    message:{content:[{type:"tool_result",tool_use_id:$tool}]}};
  def before_takeover: .timestamp = "2030-01-01T02:00:00Z";
  user("launch";"1";"Brief.\nYou are a worker the Anderton session \"former-claude\" started for the task above, in " + $dir + "."),
  send("historical";"1";"former-claude";"RESULT: historical transport"),
  ((user("sent-turn";"1";"Continue."), send("sent-old";"1";"uds:/run/claude/984.sock";"RESULT: old delivered echo"),
    receipt("sent-result";"sent-old";true), reply("resent-old";"RESULT: old delivered echo")) | before_takeover),
  ((user("failed-turn";"1";"Continue."), send("missed-old";"1";"former-claude";"RESULT: old unread final"),
    receipt("missed-result";"missed-old";false), reply("unread-old";"RESULT: old unread final")) | before_takeover),
  user("turn-one";"3";"Continue."),
  send("outbound-one";"3";"former-claude";"RESULT: same milestone"),
  send("different-recipient";"3";"another-claude";"RESULT: unrelated message"),
  reply("duplicate-final";"RESULT: same milestone"),
  user("turn-two";"3";"Report the next milestone."),
  send("outbound-two";"3";"former-claude";"RESULT: same milestone"),
  send("prior-socket";"3";"uds:/run/claude/984.sock";"RESULT: scoped socket milestone"),
  send("wrong-socket";"3";"uds:/run/claude/985.sock";"RESULT: unrelated socket"),
  user("turn-three";"3";"Report the third milestone."),
  send("outbound-three";"3";"former-claude";"RESULT: example PR opened"),
  reply("distinct-final";"RESULT: example CI passed"),
  user("turn-four";"3";"Report the fourth milestone."),
  send("outbound-four";"3";"former-claude";"RESULT: formatted milestone"),
  reply("formatted-final";"---\nRESULT: formatted milestone"),
  user("turn-five";"3";"Report the fifth milestone."),
  reply("lone-formatted-final";"---\nRESULT: formatted lone milestone"),
  user("turn-six";"3";"Show the check output."),
  reply("fenced-final";"```\nRESULT: fenced output example\n```")
' > "$legacy_transcript"
TZ=UTC touch -t 203001030100 "$legacy_transcript"
jq -nc --argjson pid "$replacement_pid" --arg dir "$clearable_dir" '
  {pid:$pid,sessionId:"legacy-native-report",name:"legacy-reporter",cwd:$dir}' > "$CLAUDE_CONFIG_DIR/sessions/$replacement_pid.json"
native_gate() {
  local status=0
  jq -nc --arg dir "$clearable_dir" --arg file "$legacy_transcript" --arg tool "$1" --arg to "$2" --arg report "$3" '
    {session_id:"legacy-native-report", cwd:$dir, transcript_path:$file, tool_use_id:$tool,
     hook_event_name:"PreToolUse",tool_input:{to:$to,message:$report}}' |
    "$script/report-gate.sh" > "$tmp/native-gate" 2>&1 || status=$?
  [ "$status" -eq 2 ]
  grep -q 'will read this milestone' "$tmp/native-gate"
}
native_gate outbound-one former-claude 'RESULT: same milestone'
native_gate outbound-two former-claude 'RESULT: same milestone'
native_gate prior-socket 'uds:/run/claude/984.sock' 'RESULT: scoped socket milestone'
native_gate outbound-three former-claude 'RESULT: example PR opened'
native_gate outbound-four former-claude 'RESULT: formatted milestone'
# A bare kind to the former Anderton is held, as any bare kind is: it is no report.
bare_status=0
jq -nc --arg dir "$clearable_dir" --arg file "$legacy_transcript" '{session_id:"legacy-native-report", cwd:$dir, transcript_path:$file,
  tool_use_id:"bare-stale", hook_event_name:"PreToolUse", tool_input:{to:"former-claude", message:"RESULT:"}}' |
  "$script/report-gate.sh" > "$tmp/native-gate" 2>&1 || bare_status=$?
[ "$bare_status" -eq 2 ]
grep -q 'nothing after it' "$tmp/native-gate"
# An agy holder of the role holds the same native sends for its sweep.
mkdir "$tmp/agybin"
cat > "$tmp/agybin/herdr" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2 $3" = "agent get w9:p77" ] || exit 1
jq -nc --arg dir "$FIXTURE_ROOT" '{result:{agent:{agent:"agy",agent_status:"idle",pane_id:"w9:p77",cwd:$dir,agent_session:{value:"conv-fixture"}}}}'
STUB
chmod +x "$tmp/agybin/herdr"
# The agy process the claim records is this shell, which the role's commands run under, as agy's tool shells do.
agy_start=$(
  # shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
  . "$script/session-lib.sh"
  proc_start $$
)
as_agy_holder() {
  cp "$root_claim" "$tmp/codex-claim"
  jq --arg socket "$tmp/herdr.sock" --arg dir "$FIXTURE_ROOT" --argjson pid $$ --arg start "$agy_start" '.provider = "agy" |
    .sessionId = "agy-fixture" | .name = "fixture-agy" | .dir = $dir | .pane = "w9:p77" | .socket = $socket |
    .agyInstance = "conv-fixture" | .agyPid = $pid | .agyStart = $start | del(.codexHome)
    ' "$tmp/codex-claim" > "$root_claim"
}
# The holder's tool shells run under its agy process, which a copy of bash named agy stands in for: each call names its
# own stand-in in the claim, as a holder that just claimed would be named.
cp "$(command -v bash)" "$tmp/agybin/agy"
agy_role() {
  # shellcheck disable=SC2016 # the stand-in's script expands its own arguments
  env PATH="$tmp/agybin:$PATH" ANTIGRAVITY_CONVERSATION_ID=conv-fixture ANDERTON_AGY_NAME=fixture-agy HERDR_PANE_ID=w9:p77 \
    HERDR_SOCKET_PATH="$tmp/herdr.sock" "$tmp/agybin/agy" -c 'lib=$1 claim=$2; shift 2
      start=$(. "$lib/session-lib.sh" && proc_start $$)
      jq --argjson pid $$ --arg start "$start" ".agyPid = \$pid | .agyStart = \$start" "$claim" > "$claim.agy" && mv "$claim.agy" "$claim"
      "$@"; exit $?' agy "$script" "$root_claim" "$@"
}
as_agy_holder
mv "$claims/reports/routes" "$tmp/codex-routes"
PATH="$tmp/agybin:$PATH" native_gate outbound-one former-claude 'RESULT: same milestone'
PATH="$tmp/agybin:$PATH" native_gate outbound-two former-claude 'RESULT: same milestone'
PATH="$tmp/agybin:$PATH" native_gate prior-socket 'uds:/run/claude/984.sock' 'RESULT: scoped socket milestone'
PATH="$tmp/agybin:$PATH" native_gate outbound-three former-claude 'RESULT: example PR opened'
PATH="$tmp/agybin:$PATH" native_gate outbound-four former-claude 'RESULT: formatted milestone'
diff -r "$tmp/codex-routes" "$claims/reports/routes"
rm -rf "$tmp/codex-routes"
mv "$tmp/codex-claim" "$root_claim"
rm "$CLAUDE_CONFIG_DIR/sessions/$replacement_pid.json"
fallback="$claims/workers/fallback-fixture.json"
fallback_transcript="$CLAUDE_CONFIG_DIR/projects/fixture/fallback-native-report.jsonl"
jq --arg transcript "$fallback_transcript" '.name = "fallback-fixture" | .spawnerScope = "vacant-project" |
  .claudeSession = {id:"fallback-native-report",transcript:$transcript}' "$legacy" > "$fallback"
jq -c '.sessionId = "fallback-native-report" | select(.type == "assistant")
  | if .message.stop_reason == "end_turn" then .message.content[0].text = "RESULT: fallback final" else . end' "$legacy_transcript" > "$fallback_transcript"
mkdir "$tmp/native-state" "$tmp/native-stage"
codex_role env ANDERTON_PROBE_STATE="$tmp/native-state" ANDERTON_PROBE_STAGE="$tmp/native-stage" "$script/worker.sh" sweep > "$tmp/native-output"
[ "$(grep -c '^RESULT: same milestone$' "$tmp/native-output")" = 2 ]
grep -qx 'RESULT: scoped socket milestone' "$tmp/native-output"
grep -qx 'RESULT: fallback final' "$tmp/native-output"
grep -qx 'RESULT: old unread final' "$tmp/native-output"
if grep -Eq 'historical transport|old delivered echo|unrelated message|unrelated socket' "$tmp/native-output"; then exit 1; fi
# A final reply with another milestone of the same kind as its turn's native send is a report of its own.
grep -qx 'RESULT: example PR opened' "$tmp/native-output"
grep -qx 'RESULT: example CI passed' "$tmp/native-output"
# A milestone only in a final reply, under formatting, is a report; one that restates its turn's native send is not a
# second one.
grep -qx 'RESULT: formatted lone milestone' "$tmp/native-output"
# A fenced block whose first line reads like a report is output shown, not a report.
if grep -q 'fenced output example' "$tmp/native-output"; then exit 1; fi
[ "$(grep -c 'RESULT: formatted milestone' "$tmp/native-output")" = 1 ]
# A 20 KB report is cut in the sweep, which says so, and worker.sh output prints it whole.
long_report="RESULT: $(head -c 20000 /dev/zero | tr '\0' x) the end"
jq -c --arg text "$long_report" 'select(.uuid == "lone-formatted-final") | .uuid = "long-final" | .message.content[0].text = $text' \
  "$fallback_transcript" > "$tmp/long-final"
cat "$tmp/long-final" >> "$fallback_transcript"
codex_role env ANDERTON_PROBE_STATE="$tmp/native-state" ANDERTON_PROBE_STAGE="$tmp/native-stage" "$script/worker.sh" sweep > "$tmp/native-output"
grep -A1 -xF "$(printf '%s' "$long_report" | head -c 4000)" "$tmp/native-output" |
  grep -qxF "(cut; worker.sh output fallback-fixture prints all of it)"
"$script/claude-worker.py" output "$fallback" > "$tmp/native-output"
grep -qxF "$long_report" "$tmp/native-output"
# And one sent with SendMessage, whether or not the turn has ended since, never an earlier reply in its place.
sent_report="$long_report, sent"
jq -c --arg text "$sent_report" 'select(.uuid == "outbound-four") | .uuid = "long-send" | .message.content[0].input.message = $text' \
  "$fallback_transcript" > "$tmp/long-send"
cat "$tmp/long-send" >> "$fallback_transcript"
"$script/claude-worker.py" output "$fallback" > "$tmp/native-output"
grep -qxF "$sent_report" "$tmp/native-output"
if grep -qxF "$long_report" "$tmp/native-output"; then exit 1; fi
jq -c '.uuid = "after-long-send" | .message.content[0].text = "Sent."' "$tmp/long-final" >> "$fallback_transcript"
"$script/claude-worker.py" output "$fallback" > "$tmp/native-output"
grep -qxF "$sent_report" "$tmp/native-output"
grep -qx 'Sent.' "$tmp/native-output"
# A newer turn that has only sent a message, with no kind, shows that message and no older reply.
jq -c 'select(.uuid == "turn-six") | .uuid = "turn-seven" | .sessionId = "fallback-native-report"' "$legacy_transcript" > "$tmp/newer-turn"
[ -s "$tmp/newer-turn" ]
jq -c '.uuid = "plain-send" | .message.content[0].input.message = "Starting on the export."' "$tmp/long-send" >> "$tmp/newer-turn"
cat "$tmp/newer-turn" >> "$fallback_transcript"
"$script/claude-worker.py" output "$fallback" > "$tmp/native-output"
grep -qx 'Starting on the export.' "$tmp/native-output"
if grep -qxF "$sent_report" "$tmp/native-output"; then exit 1; fi
if grep -qx 'Sent.' "$tmp/native-output"; then exit 1; fi
# A Codex Anderton's sweep tells the turn an agy worker of its ended, once.
mkdir -p "$tmp/agyworkerbin" "$HOME/.gemini/antigravity-cli/brain/conv-swept/.system_generated/logs"
cat > "$tmp/agyworkerbin/herdr" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2 $3" = "agent get w9:p88" ] || exit 1
jq -nc --arg dir "$FIXTURE_ROOT" '{result:{agent:{agent:"agy",agent_status:"idle",pane_id:"w9:p88",cwd:$dir,agent_session:{value:"conv-swept"}}}}'
STUB
chmod +x "$tmp/agyworkerbin/herdr"
jq -nc --arg dir "$FIXTURE_ROOT" --arg socket "$tmp/herdr.sock" '{name:"swept-agy",root:$dir,dir:$dir,provider:"agy",launcher:"herdr",
  pane:"w9:p88",socket:$socket,agyInstance:"conv-swept",spawnerScope:null,startedAt:"2026-01-01T00:00:00Z"}' > "$claims/workers/swept-agy.json"
printf '%s\n' '{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-01-01T00:00:00Z","content":"RESULT: done"}' \
  > "$HOME/.gemini/antigravity-cli/brain/conv-swept/.system_generated/logs/transcript_full.jsonl"
mkdir "$tmp/swept-state" "$tmp/swept-stage"
for _ in 1 2; do
  codex_role env PATH="$tmp/agyworkerbin:$PATH" ANDERTON_PROBE_STATE="$tmp/swept-state" ANDERTON_PROBE_STAGE="$tmp/swept-stage" \
    "$script/worker.sh" sweep >> "$tmp/swept-output"
  mv "$tmp/swept-stage/"* "$tmp/swept-state/" 2>/dev/null || true
done
[ "$(grep -c '^agy worker swept-agy ended a turn; read it with worker.sh output swept-agy.$' "$tmp/swept-output")" = 1 ]
rm "$claims/workers/swept-agy.json"
as_agy_holder
mkdir "$tmp/agy-native-state" "$tmp/agy-native-stage"
agy_role env ANDERTON_PROBE_STATE="$tmp/agy-native-state" ANDERTON_PROBE_STAGE="$tmp/agy-native-stage" "$script/worker.sh" sweep \
  > "$tmp/agy-native-output"
mv "$tmp/codex-claim" "$root_claim"
[ "$(grep -c '^RESULT: same milestone$' "$tmp/agy-native-output")" = 2 ]
grep -qx 'RESULT: scoped socket milestone' "$tmp/agy-native-output"
grep -qx 'RESULT: fallback final' "$tmp/agy-native-output"
grep -qx 'RESULT: old unread final' "$tmp/agy-native-output"
if grep -Eq 'historical transport|old delivered echo|unrelated message|unrelated socket' "$tmp/agy-native-output"; then exit 1; fi
grep -qx 'RESULT: example PR opened' "$tmp/agy-native-output"
grep -qx 'RESULT: example CI passed' "$tmp/agy-native-output"
grep -qx 'RESULT: formatted lone milestone' "$tmp/agy-native-output"
if grep -q 'fenced output example' "$tmp/agy-native-output"; then exit 1; fi
[ "$(grep -c 'RESULT: formatted milestone' "$tmp/agy-native-output")" = 1 ]
# The agy holder's watch runs beside agy, not under it, as claim.sh starts it: from there it still finds the role's
# workers, sweeps their reports and stages them for the holder's inbox listener, typing nothing into its pane.
as_agy_holder
cat > "$tmp/agybin/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2 $3" in
  "agent get w9:p77")
    jq -nc --arg dir "$FIXTURE_ROOT" '{result:{agent:{agent:"agy",agent_status:"idle",pane_id:"w9:p77",cwd:$dir,agent_session:{value:"conv-fixture"}}}}' ;;
  "pane process-info --pane") [ "$4" = w9:p77 ] || exit 1
    jq -nc --argjson pid "$FIXTURE_AGY_PID" '{result:{process_info:{foreground_processes:[{name:"agy",pid:$pid}]}}}' ;;
  "agent prompt w9:p77") printf '%s\n' "$4" >> "$FIXTURE_AGY_PROMPTS" ;;
  *) exit 1 ;;
esac
STUB
"$tmp/agybin/agy" -c 'sleep 600; :' &
agy_holder=$!
agy_holder_start=$(
  # shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
  . "$script/session-lib.sh"
  proc_start "$agy_holder"
)
jq --argjson pid "$agy_holder" --arg start "$agy_holder_start" '.agyPid = $pid | .agyStart = $start' "$root_claim" > "$tmp/updated-claim"
mv "$tmp/updated-claim" "$root_claim"
env PATH="$tmp/agybin:$PATH" FIXTURE_AGY_PID="$agy_holder" FIXTURE_AGY_PROMPTS="$tmp/agy-prompts" ANDERTON_WATCH_TICK=1 \
  python3 -c 'import subprocess, sys; subprocess.Popen(sys.argv[1:], start_new_session=True, stdin=subprocess.DEVNULL,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)' "$script/watch.sh" --agy "$root_claim"
agy_staged="${root_claim%.json}.$(jq -r .sessionId "$root_claim").pending/message"
for _ in $(seq 1 100); do
  if grep -qx 'RESULT: example CI passed' "$agy_staged" 2>/dev/null; then break; fi
  sleep 0.2
done
agy_watch=$(cut -d' ' -f1 "${root_claim%.json}.watch" 2>/dev/null || true)
[ -z "$agy_watch" ] || kill "$agy_watch" 2>/dev/null || true
grep -qx 'RESULT: example CI passed' "$agy_staged"
grep -qx 'RESULT: scoped socket milestone' "$agy_staged"
[ ! -s "$tmp/agy-prompts" ]
kill "$agy_holder"
mv "$tmp/codex-claim" "$root_claim"
if codex_role "$script/worker.sh" message legacy-reporter 'Refuse legacy transcript-only identity.' > "$tmp/refused" 2>&1; then exit 1; fi
mv "$tmp/native-stage/"*.json "$tmp/native-state/"
codex_role env ANDERTON_PROBE_STATE="$tmp/native-state" ANDERTON_PROBE_STAGE="$tmp/native-stage" "$script/worker.sh" sweep > "$tmp/native-output"
[ ! -s "$tmp/native-output" ]
sed 's/started for the task/never started for the task/' "$legacy_transcript" > "$tmp/replacement-transcript"
mv "$tmp/replacement-transcript" "$legacy_transcript"
TZ=UTC touch -t 203001030100 "$legacy_transcript"
rm "$tmp/native-state/claude-legacy-native-report.json"
codex_role env ANDERTON_PROBE_STATE="$tmp/native-state" ANDERTON_PROBE_STAGE="$tmp/native-stage" "$script/worker.sh" sweep > "$tmp/native-output"
[ ! -s "$tmp/native-output" ]

mkdir "$FIXTURE_NOTICE_HOME"
jq -nc --arg dir "$PWD" --arg home "$CODEX_HOME" '
  {name:"delayed-fixture",root:$dir,dir:$dir,provider:"codex",codexHome:$home,
   id:"019a0000-dddd-7222-8333-444455556666",spawnerScope:null}' > "$claims/workers/delayed-fixture.json"
jq '.peerMessage = {id:"pending-first",from:"fixture",text:"DEPLOY: the first message"}' "$root_claim" > "$tmp/updated-claim"
mv "$tmp/updated-claim" "$root_claim"
codex_role env ANDERTON_WATCH_TICK=1 "$script/watch.sh" --codex "$root_claim" > "$tmp/delayed-watch" 2>&1 &
fixture_watch=$!
wait_for_file() {
  local _
  for _ in $(seq 1 100); do
    if [ -s "$1" ]; then return; fi
    sleep 0.2
  done
  return 1
}
wait_for_file "$FIXTURE_NOTICE_HOME/current"
grep -q 'the first message' "$FIXTURE_NOTICE_HOME/current"
printf 'first-item\n' > "$FIXTURE_NOTICE_HOME/worker-blocked"
wait_for_file "${root_claim%.json}.$FIXTURE_THREAD.blocked"
grep -q 'delayed-fixture.*waiting on approval' "${root_claim%.json}.$FIXTURE_THREAD.blocked"
grep -q 'the first message' "$FIXTURE_NOTICE_HOME/current"
printf 'second-item\n' > "$FIXTURE_NOTICE_HOME/worker-blocked"
for _ in $(seq 1 100); do
  if grep -q 'second-item' "${root_claim%.json}.$FIXTURE_THREAD.blocked"; then break; fi
  sleep 0.2
done
grep -q 'second-item' "${root_claim%.json}.$FIXTURE_THREAD.blocked"
rm "$FIXTURE_NOTICE_HOME/worker-blocked"
touch "$FIXTURE_NOTICE_HOME/finish"
wait_for_file "$FIXTURE_NOTICE_HOME/second"
[ "$(grep -c 'delayed-fixture.*waiting on approval' "$FIXTURE_NOTICE_HOME/second")" = 2 ]
if grep -q 'the first message' "$FIXTURE_NOTICE_HOME/second"; then exit 1; fi

# A Codex claim whose own pane cannot be found says once what to add to the operator's title config and how to reopen
# the thread, and changes no file.
title_home="$tmp/title-home"
title_thread=019a0000-7777-7222-8333-444455556666
mkdir -p "$title_home"
env CODEX_HOME="$title_home" CODEX_THREAD_ID="$title_thread" "$script/claim.sh" --project title-fixture > "$tmp/claimed" 2>&1
[ "$(grep -cxF 'terminal_title = ["activity", "thread-name", "project-name", "thread-id"]' "$tmp/claimed")" = 1 ]
grep -qF "under [tui] in $title_home/config.toml" "$tmp/claimed"
[ "$(grep -cF "CODEX_HOME=$title_home $script/codex-anderton.sh resume $title_thread" "$tmp/claimed")" = 1 ]
[ ! -e "$title_home/config.toml" ]

echo "coordinator: mixed claims, provider selection, adoption, handoff, and receipts passed"
