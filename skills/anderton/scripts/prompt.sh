#!/usr/bin/env bash
# Show the permission requests a Claude Code session is waiting on, its own and its sub-agents', and answer one on the
# user's word. permission-relay.sh, the session's PermissionRequest hook, records each request with its full tool input
# and takes the decision this writes for that exact request. Nothing reads the screen or presses a key. An Anderton
# reads the requests of any session in its repository; only the Anderton that answers for the session answers: the one
# that started or adopted it, else the repository's Anderton for a session no Anderton answers for. The caller is the
# Claude Code session its process runs under, taken from the process tree, so a session can't answer its own request.
# Same Unix user throughout: this prevents mistakes, not an attacker.
# usage: prompt.sh <name>                         prints each pending request, with its fingerprint when this Anderton
#                                                 may answer it
#        prompt.sh <name> yes|no <fingerprint>    answers that exact request: yes allows this one call, no refuses it
# Exit 0: done. 2: bad usage. 3: refused, or nothing was answered.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

usage="usage: prompt.sh <name> [yes|no <fingerprint>]"
name="${1:-}" answer="${2:-}" expected="${3:-}"
if [ -z "$name" ] || [ $# -gt 3 ]; then
  echo "$usage" >&2
  exit 2
fi
case $answer in
  '') [ -z "$expected" ] || { echo "$usage" >&2; exit 2; } ;;
  yes | no) [ -n "$expected" ] || { echo "$usage" >&2; exit 2; } ;;
  *) echo "$usage" >&2; exit 2 ;;
esac
require_tools prompt.sh

refuse() {
  echo "prompt.sh: $* Nothing was answered." >&2
  exit 3
}

load_session() {
  local f found=""
  for f in "$sessions"/*.json; do
    [ -f "$f" ] || continue
    [ "$(jq -r '.name // empty' "$f" 2>/dev/null)" = "$name" ] || continue
    registered_alive "$(jq -r '.pid // empty' "$f")" "$(jq -r '.startedAt // empty | floor' "$f")" "$(jq -r '.procStart // empty' "$f" 2>/dev/null)" || continue
    [ -z "$found" ] || refuse "More than one live session is named $name."
    found=$f
  done
  [ -n "$found" ] || refuse "No live session is named $name."
  reg=$found
  if ! { sid=$(jq -r '.sessionId // empty' "$reg") && spid=$(jq -r '.pid' "$reg") && cwd=$(jq -r '.cwd // empty' "$reg") &&
    started=$(jq -r '.startedAt // empty | floor' "$reg"); }; then
    refuse "Could not read $name's registry entry."
  fi
}

# The caller is the Claude Code session its process runs under, whatever its environment says. A process under no
# Claude Code session is a Codex or agy Anderton's, identified by the claim check alone.
caller_identity() {
  local me
  if me=$(registered_ancestor); then
    CLAUDE_PID=$me
    CLAUDE_CODE_SESSION_ID=$(jq -r '.sessionId // empty' "$sessions/$me.json")
    export CLAUDE_PID CLAUDE_CODE_SESSION_ID
    unset CODEX_THREAD_ID ANDERTON_AGY_SESSION
  elif [ "$(invoking_provider)" = claude ]; then
    refuse "This process runs under no live Claude Code session, so its caller can't be told."
  fi
}

# True when the caller's role answers for the session: one it started or adopted, as waiting.sh decides, or, for the
# repository's Anderton, one no Anderton answers for. Never an Anderton's own session, and never a worker whose
# Anderton's process is still alive while its claim reads as gone, as after /restart: that one stays its Anderton's.
answers_for_session() {
  local mine main worker="" named r scope owner
  mine=$(caller_claim "$root")
  [ -n "$mine" ] || return 1
  main=$(holder_record "$root")
  while IFS= read -r r; do
    if [ -n "$r" ] && { is_holder "$reg" "$r" || holds_process "$reg" "$r"; }; then return 1; fi
  done <<EOF
$(project_holders "$root")
EOF
  worker=$(worker_record "$name" "$cwd" "$sid" "$spid" "$started")
  named="$holders/workers/$name.json"
  case $name in -* | *[!a-z0-9-]*) ;; *)
    if [ -z "$worker" ] && [ -f "$named" ] && [ "$(live_claude_worker "$named")" = "$reg" ]; then worker=$named; fi ;;
  esac
  if [ -z "$worker" ]; then
    [ "$mine" = "$main" ]
    return
  fi
  owner=$(answering_claim "$worker" "$root")
  if [ "$owner" = "$main" ] && [ "$mine" = "$main" ]; then
    scope=$(jq -r '.spawnerScope // empty' "$worker" 2>/dev/null)
    if [ -n "$scope" ]; then
      r=$(holder_record "$root" "$scope")
      if [ -n "$r" ] && [ "$(record_provider "$r")" = claude ] && [ -n "$(proc_age "$(jq -r '.pid // empty' "$r")")" ]; then
        return 1
      fi
    fi
  fi
  worker_belongs "$worker" "$root" "$mine"
}

# The requests the session's hook is waiting on, one file path a line, oldest first. A request whose hook is gone is
# stale and dropped.
pending_requests() {
  local f
  for f in "$holders"/requests/*.json; do
    [ -f "$f" ] || continue
    jq -e --arg sid "$sid" --argjson pid "$spid" '.sessionId == $sid and .pid == $pid' "$f" >/dev/null 2>&1 || continue
    if ! process_start_matches "$(jq -r '.hookPid' "$f")" "$(jq -r '.hookStart // empty' "$f")"; then
      rm -f "$f"
      continue
    fi
    printf '%s %s\n' "$(jq -r '.createdAt // ""' "$f")" "$f"
  done | sort | cut -d' ' -f2-
}

load_session
caller_identity
root=$(invoking_root)
[ -n "$(caller_claim "$root")" ] ||
  refuse "Only a session holding an Anderton role in this project may read its sessions' requests."
[ "$(project_root "${cwd:-/}")" = "$root" ] || refuse "$name is in another project."
if [ -n "${CLAUDE_PID:-}" ] && { [ "$CLAUDE_PID" = "$spid" ] || has_ancestor "$$" "$spid"; }; then
  refuse "prompt.sh runs inside $name itself, and a session never answers its own request."
fi
owner=""
if answers_for_session; then owner=1; fi
# A Claude Code Anderton may read any session in its project; answering, and reading from any other runtime, needs one
# it answers for.
if [ -z "$owner" ] && { [ -n "$answer" ] || [ "$(invoking_provider)" != claude ]; }; then
  refuse "This Anderton does not answer for $name: only the Anderton that started or adopted it, or the repository's Anderton when none did, may answer its requests."
fi
requests=$(pending_requests)
if [ -z "$requests" ]; then
  if [ "$(jq -r '"\(.status // "") \(.waitingFor // "")"' "$reg" 2>/dev/null)" = "waiting permission prompt" ]; then
    refuse "$name is blocked on a prompt its hook did not hand over (a session started before answering was installed gets it once it restarts): open its tab."
  fi
  refuse "$name has no permission request waiting."
fi

if [ -z "$answer" ]; then
  printf 'Session: %s\nDirectory: %s\n' "$name" "$cwd"
  while IFS= read -r f; do
    printf '\n'
    jq -r '"From: " + (if .agentId then "its sub-agent \(.agentType // "agent") (\(.agentId))" else "its main conversation" end),
      "Tool: \(.toolName)",
      (if (.toolInput | type) == "object" and (.toolInput.command | type) == "string" then
         (if .toolInput.description then "Description: \(.toolInput.description)" else empty end), "Command:", .toolInput.command,
         (.toolInput | del(.command, .description) | if length > 0 then "Other input: \(tojson)" else empty end)
       else "Input: \(.toolInput | tojson)" end)' "$f"
    if [ -n "$owner" ]; then printf 'Fingerprint: %s\n' "$(sha256_stdin < "$f")"; fi
  done <<EOF
$requests
EOF
  if [ -z "$owner" ]; then printf '\nThis Anderton does not answer for %s, so it can read these requests but not answer them.\n' "$name"; fi
  exit 0
fi

request=""
while IFS= read -r f; do
  if [ "$(sha256_stdin < "$f")" = "$expected" ]; then request=$f; fi
done <<EOF
$requests
EOF
[ -n "$request" ] || refuse "No request $name is waiting on has that fingerprint: it was answered, or changed. Read it again and show the user the one waiting."
id=$(jq -r '.id' "$request")
dir="$holders/requests"
case $answer in yes) decision=allow ;; *) decision=deny ;; esac
printf '%s %s\n' "$decision" "$expected" > "$dir/$id.offer"
# A link fails when a decision is already there, so only one answer can ever be handed to this request.
if ! ln "$dir/$id.offer" "$dir/$id.decision" 2>/dev/null; then
  rm -f "$dir/$id.offer"
  refuse "Another answer to this request is already on its way."
fi
rm -f "$dir/$id.offer"
for _ in $(seq 1 "${ANDERTON_ANSWER_WAIT:-10}"); do
  if [ -f "$dir/$id.taken" ]; then
    # The hook writes its verdict after the decision it took; wait for it.
    for _ in 1 2 3 4 5; do
      verdict=$(sed -n 2p "$dir/$id.taken" 2>/dev/null)
      [ -z "$verdict" ] || break
      sleep 1
    done
    rm -f "$dir/$id.taken"
    case $verdict in
      applied) echo "Answered $answer: $name's request has its decision."; exit 0 ;;
      late) refuse "$name's prompt was answered in its tab first." ;;
      *) refuse "$name's hook did not take the answer." ;;
    esac
  fi
  sleep 1
done
# Withdrawn by the same atomic rename the hook takes it by: exactly one of the two gets it.
if mv "$dir/$id.decision" "$dir/$id.withdrawn" 2>/dev/null; then
  rm -f "$dir/$id.withdrawn"
  refuse "$name's hook did not take the answer in time, and it was withdrawn: open its tab."
fi
refuse "$name's request ended before its hook confirmed the answer: open its tab."
