#!/usr/bin/env bash
# shellcheck disable=SC2016 # check runs its eval strings later, so they must not expand here
# An Anderton's sub-agents: subagent-gate.sh refuses a named one in the background, and the watch tells the holder once
# about one still in a turn past the limit. Against a throwaway Claude Code home.
# Runs under macOS's bash 3.2 as well as Linux: bash test/subagents.test.sh
set -euo pipefail

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-subagents.XXXXXX")
work=$(cd "$work" && pwd -P)
sleepers=""
cleanup() {
  for p in $sleepers; do kill "$p" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT

export CLAUDE_CONFIG_DIR="$work/claude" ANDERTON_HANDOFF_DIR="$work/handoff" TZ=UTC
unset CLAUDE_PID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID HERDR_ENV HERDR_WORKSPACE_ID HERDR_PANE_ID HERDR_TAB_ID HERDR_SOCKET_PATH TMUX \
  ANTIGRAVITY_CONVERSATION_ID ANDERTON_AGY_SESSION ANDERTON_AGY_SANDBOXED ANDERTON_EVENT_COMMAND ANDERTON_SUBAGENT_LIMIT
export ANDERTON_CODEX_ACCOUNTS="$work/no-codex-accounts"
# No test reaches this machine's real sessions: `claude agents` lists none.
mkdir -p "$work/bin" "$CLAUDE_CONFIG_DIR/sessions"
printf '#!/bin/sh\n[ "$1" = agents ] && echo "[]"\nexit 0\n' > "$work/bin/claude"
chmod +x "$work/bin/claude"
export PATH="$work/bin:$PATH"

failures=0
check() { # check <description> <command...>
  local what=$1
  shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what"; failures=$((failures + 1)); fi
}
contains() { grep -qF -- "$1" <<EOF
$out
EOF
}
spawn() {
  sleep 3600 >/dev/null 2>&1 &
  pid=$!
  sleepers="$sleepers $pid"
}
session() { # session <pid> <id> <cwd> <name>
  printf '{"pid":%s,"startedAt":%s000,"sessionId":"%s","cwd":"%s","name":"%s","kind":"interactive"}\n' \
    "$1" "$(date +%s)" "$2" "$3" "$4" > "$CLAUDE_CONFIG_DIR/sessions/$1.json"
}
base=$(date +%s)
ago() { # ago <seconds> [format]: that long before the suite started, in UTC
  local at=$((base - $1)) format=${2:-%Y-%m-%dT%H:%M:%S.000Z}
  date -u -r "$at" "+$format" 2>/dev/null || date -u -d "@$at" "+$format"
}

repo="$work/repo"
git init -q "$repo"
spawn; p_lead=$pid; session "$p_lead" lead-1 "$repo" lead
spawn; p_other=$pid; session "$p_other" other-1 "$repo" other

# --- subagent-gate.sh -------------------------------------------------------------------------------------------------
gate() { # gate <pid|-|sid> <session id> <tool_input JSON> [cwd]: sets $out and $status. "-" leaves the session's env
  # unset, "sid" sets only its session id.
  local payload
  payload=$(jq -nc --arg sid "$2" --arg cwd "${4:-$repo}" --argjson input "$3" \
    '{session_id: $sid, cwd: $cwd, hook_event_name: "PreToolUse", tool_name: "Agent", tool_use_id: "toolu_t", tool_input: $input}')
  set +e
  if [ "$1" = - ]; then
    out=$(printf '%s' "$payload" | "$scripts/subagent-gate.sh" 2>&1)
  elif [ "$1" = sid ]; then
    out=$(printf '%s' "$payload" | env CLAUDE_CODE_SESSION_ID="$2" "$scripts/subagent-gate.sh" 2>&1)
  else
    out=$(printf '%s' "$payload" | env CLAUDE_PID="$1" CLAUDE_CODE_SESSION_ID="$2" "$scripts/subagent-gate.sh" 2>&1)
  fi
  status=$?
  set -e
}
retained='{"name":"fix-ci","subagent_type":"general-purpose","description":"d","prompt":"p"}'

gate "$p_lead" lead-1 "$retained"
check "before any claim, a named background sub-agent starts" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
(cd "$repo" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" >/dev/null)
gate "$p_lead" lead-1 "$retained"
check "once the session holds the role, the same call is refused" [ "$status" -eq 2 ]
check "naming spawn.sh by its path" contains "$scripts/spawn.sh --model <model> --effort <level> <name> <brief-file>"
check "saying quick one-shot helpers stay allowed" contains "Quick one-shot helpers stay allowed"
check "and that it overrides a plugin's advice to keep a retained sub-agent" contains "overrides any plugin's advice"
gate "$p_lead" lead-1 '{"name":"fix-ci","subagent_type":"general-purpose","prompt":"p","run_in_background":true}'
check "named and explicitly in the background: refused" [ "$status" -eq 2 ]
gate - lead-1 "$retained"
check "a hook whose environment names no Claude Code process is not judged" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
gate sid lead-1 "$retained"
check "nor one whose environment names only a session id" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
gate "$p_lead" lead-1 "$retained" "$work/removed-directory"
check "a payload directory that is gone leaves the registry's to decide" [ "$status" -eq 2 ]
gate "$p_lead" lead-1 '{"name":"fix-ci","subagent_type":"general-purpose","prompt":"p","run_in_background":false}'
check "named in the foreground: allowed" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
for input in '{"subagent_type":"general-purpose","prompt":"p","run_in_background":true}' \
  '{"name":"  ","subagent_type":"general-purpose","prompt":"p"}'; do
  gate "$p_lead" lead-1 "$input"
  check "unnamed one-shot $input: allowed" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
done
for role in Explore web-fetch claude-code-guide; do
  gate "$p_lead" lead-1 "{\"name\":\"look\",\"subagent_type\":\"$role\",\"prompt\":\"p\",\"run_in_background\":true}"
  check "named background $role: allowed" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
done
gate "$p_other" other-1 "$retained"
check "another session in the Anderton's repository is untouched" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
spawn; p_proj=$pid; session "$p_proj" proj-1 "$repo" proj
(cd "$repo" && env CLAUDE_PID="$p_proj" CLAUDE_CODE_SESSION_ID=proj-1 "$scripts/claim.sh" --project tabs >/dev/null)
gate "$p_proj" proj-1 "$retained"
check "a project's Anderton is refused too" [ "$status" -eq 2 ]
set +e
out=$(printf 'not json' | env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/subagent-gate.sh" 2>&1)
status=$?
set -e
check "input it cannot read is allowed, silently" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
mkdir -p "$work/broken"
cp "$scripts/subagent-gate.sh" "$work/broken/"
printf 'exit 2\n' > "$work/broken/session-lib.sh"
set +e
out=$(jq -nc --arg cwd "$repo" --argjson input "$retained" '{session_id: "lead-1", cwd: $cwd, tool_input: $input}' |
  env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$work/broken/subagent-gate.sh" 2>&1)
status=$?
set -e
check "a library that dies with status 2 allows the call" [ "$status" -eq 0 ]

# --- the watch: a sub-agent still in one turn past the limit ----------------------------------------------------------
transcript="$CLAUDE_CONFIG_DIR/projects/p/lead-1.jsonl"
subagents="${transcript%.jsonl}/subagents"
mkdir -p "$subagents"
: > "$transcript"
entry() { # entry <file> <user|assistant|tool|interrupt|final> <seconds ago>: appends one transcript line
  local at
  at=$(ago "$3")
  case $2 in
    user) jq -nc --arg at "$at" '{type: "user", timestamp: $at, message: {role: "user", content: "Do the task."}}' ;;
    tool) jq -nc --arg at "$at" '{type: "assistant", timestamp: $at, message: {stop_reason: "tool_use",
      content: [{type: "tool_use", id: "t", name: "Bash", input: {command: "make"}}]}}' ;;
    interrupt) jq -nc --arg at "$at" '{type: "user", timestamp: $at,
      message: {role: "user", content: [{type: "text", text: "[Request interrupted by user]"}]}}' ;;
    final) jq -nc --arg at "$at" '{type: "assistant", timestamp: $at, message: {stop_reason: "end_turn",
      content: [{type: "text", text: "Done."}]}}' ;;
    quoting) jq -nc --arg at "$at" '{type: "assistant", timestamp: $at, message: {stop_reason: "end_turn",
      content: [{type: "text", text: "It showed [Request interrupted by user] once; done now."}]}}' ;;
    meta) jq -nc --arg at "$at" '{type: "user", isMeta: true, timestamp: $at, message: {role: "user", content: "harness note"}}' ;;
    request) jq -nc --arg at "$at" '{type: "api-request", timestamp: $at}' ;;
    spaced-user) printf '{"type" : "user", "timestamp" : "%s", "message" : {"role" : "user", "content" : "Do the task."}}\n' "$at" ;;
    numeric) jq -nc --arg at "$at" '{type: "user", timestamp: 1700000000, message: {role: "user", content: "Do the task."}}' ;;
    nested) jq -nc --arg at "$at" '{type: "data-flow-records", records: [{type: "user", note: "not a message"}]}' ;;
    spaced) printf '{"type" : "assistant", "timestamp" : "%s", "message" : {"stop_reason" : "end_turn", "content" : [{"type" : "text", "text" : "Done."}]}}\n' "$at" ;;
  esac >> "$1"
}
agent() { # agent <id> <meta JSON> <kind:ago>...
  local id=$1 meta=$2 step
  shift 2
  printf '%s\n' "$meta" > "$subagents/agent-$id.meta.json"
  for step; do entry "$subagents/agent-$id.jsonl" "${step%%:*}" "${step#*:}"; done
}
agent along '{"name":"long-job","description":"Long job"}' user:1200 tool:1100
# A JSON escape for an unpaired surrogate (backslash, u, d800), which UTF-8 cannot encode.
agent a0surrogate "$(printf '{"name":"\\%s-bad"}' ud800)" user:1200 tool:1100
agent ashort '{"name":"short-job"}' user:120 tool:60
agent adone '{"name":"done-job"}' user:1200 tool:1100 final:900
agent afinished '{"name":"finished-job","finished":true}' user:1200 tool:1100
agent ahalted '{"name":"halted-job"}' user:1200 tool:1100 interrupt:900
agent aagain '{"name":"again-job"}' user:3600 final:3000 user:180 tool:120
agent astale '{"name":"stale-job"}' user:9000 tool:8000
agent aquote '{"name":"quoting-job"}' user:1200 tool:1100 quoting:900
agent aismeta '{"name":"meta-note-job"}' user:1200 final:1100 meta:1000
# Sorts last, so an earlier agent's reading never depends on getting past this one.
agent azznull 'null' user:1200 tool:1100
# An earlier turn, then more harness rows than a reader keeping a window of lines would hold, then the current turn.
agent ametaturn '{"name":"meta-turn-job"}' user:3000 final:2900 meta:2800 user:1250 tool:1200
agent aspaced '{"name":"spaced-job"}' user:1200 tool:1100 spaced:900
agent aspacedopen '{"name":"spaced-open-job"}' user:3000 final:2900 spaced-user:1220 tool:1100
agent aaabadtime '{"name":"bad-time-job"}' numeric:1200 tool:1100
agent anested '{"name":"nested-job"}' user:3000 final:2900 nested:2850 user:1240 tool:1100
agent arows '{"name":"rows-job"}' user:3000 final:2900
for _ in $(seq 1 80); do entry "$subagents/agent-arows.jsonl" request 2800; done
entry "$subagents/agent-arows.jsonl" user 1300
entry "$subagents/agent-arows.jsonl" tool 1250
touch -t "$(ago 7200 %Y%m%d%H%M)" "$subagents/agent-astale.jsonl" 2>/dev/null ||
  touch -d "@$(($(date +%s) - 7200))" "$subagents/agent-astale.jsonl"
# A current turn longer than one read chunk, after an earlier turn that ended an hour ago.
agent abig '{"description":"Big job"}' user:4000 final:3600 user:1500
big_start=$(ago 1500)
pad=$(head -c 2000 /dev/zero | tr '\0' x)
jq -nc --arg at "$(ago 1400)" --arg pad "$pad" '{type: "assistant", timestamp: $at,
  message: {stop_reason: "tool_use", content: [{type: "text", text: $pad}, {type: "tool_use", id: "t", name: "Bash", input: {}}]}}' > "$work/line"
for _ in $(seq 1 700); do cat "$work/line"; done >> "$subagents/agent-abig.jsonl"

probe_dir="$CLAUDE_CONFIG_DIR/anderton/$(printf '%s' "$repo" | git hash-object --stdin).subagent-probe"
watch_once() { # watch_once [env...]: the holder's Stop hook, with the check due, for at most 10 seconds; sets $out and $status
  local w log gone i
  rm -f "$probe_dir/last"
  log=$(mktemp "$work/watch.out.XXXXXX")
  # Its own process group, and SIGPIPE at its default as Claude Code starts a hook (GitHub's runner ignores it): a watch
  # ended below must leave no child that writes after it, into its output or the probe's files.
  jq -nc --arg cwd "$repo" --arg t "$transcript" '{session_id: "lead-1", cwd: $cwd, transcript_path: $t, hook_event_name: "Stop"}' |
    env CLAUDE_PID="$p_lead" ANDERTON_WATCH_TICK=0.2 "$@" python3 -c 'import os, signal, sys
signal.signal(signal.SIGPIPE, signal.SIG_DFL)
os.setpgid(0, 0)
os.execvp(sys.argv[1], sys.argv[1:])' "$scripts/watch.sh" > "$log" 2>&1 &
  w=$!
  sleepers="$sleepers $w"
  for _ in $(seq 1 100); do
    kill -0 "$w" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$w" 2>/dev/null; then
    kill "$w" 2>/dev/null || true
    wait "$w" 2>/dev/null || true
    status=running
  else
    set +e; wait "$w"; status=$?; set -e
  fi
  # The watch's group, then the supervisor of any probe it started, which ends its probe's group before it ends: none may
  # write after this, into its output or the probe's files.
  gone=""
  for i in $(seq 1 50); do
    if ! kill -0 -- "-$w" 2>/dev/null && ! pgrep -f "WEXITSTATUS\\(status\\)\\)[[:space:]]+$w " >/dev/null 2>&1; then gone=1; break; fi
    if [ "$i" -eq 30 ]; then kill -KILL -- "-$w" 2>/dev/null || true; fi
    sleep 0.1
  done
  if [ -z "$gone" ]; then echo "watch_once: watch $w or its probe is still running" >&2; exit 1; fi
  out=$(cat "$log")
}
mkdir -p "$work/limit"
jq -nc --arg at "$(date -u -r $(($(date +%s) - 650)) +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$(($(date +%s) - 650))" +%Y-%m-%dT%H:%M:%SZ)" \
  '{type: "user", timestamp: $at, message: {role: "user", content: "Do the task."}}' > "$work/limit/agent-alimit.jsonl"
out=$("$scripts/claude-worker.py" long-subagents "$work/limit" 620)
check "the limit is compared in seconds, not whole minutes" contains '"agent-alimit" has run 10 minutes'
mkdir -p "$work/many" "$work/many-stage"
long_name=$(head -c 120 /dev/zero | tr '\0' n)
for i in $(seq 10 49); do
  printf '{"name":"%s-%s"}\n' "$long_name" "$i" > "$work/many/agent-a$i.meta.json"
  jq -nc --arg at "$(ago 1200)" '{type: "user", timestamp: $at, message: {role: "user", content: "Do the task."}}' > "$work/many/agent-a$i.jsonl"
done
out=$(ANDERTON_PROBE_STAGE="$work/many-stage" "$scripts/claude-worker.py" long-subagents "$work/many" 600)
# shellcheck disable=SC2034 # read by the check's eval
told=$(printf '%s\n' "$out" | grep -c '^Sub-agent ')
check "one run tells only what fits the watch's 6,000-byte wake, and stages only those" \
  eval '[ "$(printf "%s\n" "$out" | wc -c)" -le 5000 ] && [ "$told" -gt 0 ] && [ "$told" -lt 40 ] && [ "$(ls "$work/many-stage" | wc -l | tr -d " ")" = "$told" ]'
spawn; p_dup=$pid; session "$p_dup" lead-1 "$repo" lead
watch_once CLAUDE_PID="$p_dup"
check "another process sharing the holder's session id does not read the sub-agents" \
  eval '[ "$status" = running ] && [ -z "$out" ] && [ ! -e "$probe_dir/last" ]'
watch_once CLAUDE_PID=
check "nor does a Stop hook whose environment names no process" \
  eval '[ "$status" = running ] && [ -z "$out" ] && [ ! -e "$probe_dir/last" ]'
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_dup.json"
watch_once ANDERTON_SUBAGENT_LIMIT=1800
check "no sub-agent past a 30-minute limit: the check runs to its end, and the watch keeps running and says nothing" \
  eval '[ -s "$probe_dir/last" ] && ! ls -d "$probe_dir"/run.* >/dev/null 2>&1 && [ ! -e "$probe_dir/failures" ] && [ "$status" = running ] && [ -z "$out" ]'
watch_once
check "past the default 10 minutes, the watch wakes the holder" [ "$status" = 2 ]
check "a sidecar name UTF-8 cannot encode is told with a replacement, and the scan goes on" contains '"?-bad" has run'
check "naming the sub-agent and how long it has run" eval 'contains "Sub-agent \"long-job\" has run 2" && contains " minutes in this session, since $(ago 1200)."'
check "telling it to let the sub-agent finish its change and send the rest to a spawn.sh worker" \
  contains "Let it finish its current change, then send the rest of its work to a spawn.sh worker."
check "timing a turn longer than one read chunk from that turn's start" contains " minutes in this session, since $big_start."
check "reading its turn's start past more harness rows than a window of lines" contains "\"rows-job\" has run 2"
check "from that turn's start" contains "minutes in this session, since $(ago 1300)."
check "and one whose sidecar is not an object, by its transcript's name" contains '"agent-azznull" has run'
check "and one whose turn opened after a harness note, from the turn's prompt" contains "minutes in this session, since $(ago 1250)."
check "and one whose prompt is written with spaces around its colons" contains "minutes in this session, since $(ago 1220)."
check "and one with a non-message row naming a user type before its prompt" contains "minutes in this session, since $(ago 1240)."
check "and one whose prompt has no readable timestamp, from its first entry that has one" contains "minutes in this session, since $(ago 1100)."
for quiet in short-job done-job finished-job halted-job again-job stale-job quoting-job meta-note-job spaced-job; do
  check "and not $quiet" eval '! contains "\"$quiet\""'
done
watch_once
check "a turn already told is not told again" \
  eval '! ls -d "$probe_dir"/run.* >/dev/null 2>&1 && [ ! -e "$probe_dir/failures" ] && [ "$status" = running ] && [ -z "$out" ]'
entry "$subagents/agent-along.jsonl" final 30
entry "$subagents/agent-along.jsonl" user 900
watch_once
check "the same sub-agent's next long turn is told" eval '[ -s "$probe_dir/last" ] && [ "$status" = 2 ] && contains "since $(ago 900)."'

if [ "$failures" -gt 0 ]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "subagents: ok"
