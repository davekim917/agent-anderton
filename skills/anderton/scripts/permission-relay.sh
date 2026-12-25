#!/usr/bin/env bash
# PermissionRequest hook. Hands a permission request a session raises, its own or a sub-agent's, to the Anderton that
# answers for that session (request_owner), and returns the decision that Anderton writes for that exact request: a file
# keyed by the request's id whose fingerprint is the sha256 of the request file, which holds the full tool input. Its
# decision names no permission change, so an allow covers this one call. With no such decision before the wait ends, once
# the session's registry shows its prompt answered in its tab, or in a session no live Anderton answers for, it returns
# none and the session's own prompt stands.
# It waits up to 24 hours (ANDERTON_REQUEST_WAIT, in seconds) while the registry shows the session blocked on this
# prompt. Two cases wait 10 minutes (ANDERTON_SHORT_WAIT). A background sub-agent's prompt never shows as a block, and
# Claude Code keeps it out of the tab until this hook ends, so a longer wait would hide it there. And once a second
# request waits in the same session, the registry can't tell which of the two the tab answered.
# Same Unix user throughout: this prevents mistakes, not an attacker.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail
# A repository named by an inherited variable would decide whose session this is.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

payload=$(cat)
command -v jq >/dev/null 2>&1 || exit 0
sid=$(jq -r '.session_id // empty' <<< "$payload" 2>/dev/null) || exit 0
[ -n "$sid" ] || exit 0
pid=$(registered_ancestor) || exit 0
reg="$sessions/$pid.json"
[ "$(jq -r '.sessionId // empty' "$reg" 2>/dev/null)" = "$sid" ] || exit 0
cwd=$(jq -r '.cwd // empty' "$reg")
name=$(jq -r '.name // empty' "$reg")
# prompt.sh finds a session by name, and only a live owner can answer: otherwise the prompt is the tab's alone.
[ -n "$name" ] || exit 0
[ "$(live_sessions_named "$name" | wc -l | tr -d ' ')" = 1 ] || exit 0
owner=$(request_owner "$reg")
# Only a Claude Code Anderton answers here: its process tree names it. A Codex or agy one can't be told apart that way.
[ -n "$owner" ] && [ "$(record_provider "$owner")" = claude ] && [ "$(claim_state "$owner")" = live ] || exit 0
agent=$(jq -r '.agent_id // empty' <<< "$payload" 2>/dev/null) || agent=""
status_now() { jq -r '"\(.status // "") \(.waitingFor // "") \(.statusUpdatedAt // "")"' "$reg" 2>/dev/null; }
first=$(status_now) || first=""
start=$(proc_start "$pid")
root=$(project_root "$cwd")

dir="$holders/requests"
mkdir -p "$dir"
chmod 700 "$dir" 2>/dev/null || true
id=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
[ -n "$id" ] || exit 0
request="$dir/$id.json"
# Removes the request, and notes for prompt.sh, unless the answer was handed over, when and why this hook stopped waiting.
left=""
# shellcheck disable=SC2329 # the EXIT trap runs it.
finish() {
  rm -f "$request" "$request.tmp"
  [ -n "$left" ] || return 0
  if printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$start" "$left" > "$dir/$pid.left.$$"; then mv "$dir/$pid.left.$$" "$dir/$pid.left"; fi
}
trap finish EXIT
# The payload goes in on stdin: a large tool input passed as an argument would overflow the argument list.
jq --arg id "$id" --arg sid "$sid" --argjson pid "$pid" --arg start "$start" --arg name "$name" \
  --arg cwd "$cwd" --arg root "$root" --argjson hook "$$" --arg hookStart "$(proc_start "$$")" \
  --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
  {id: $id, sessionId: $sid, pid: $pid, procStart: $start, name: $name, cwd: $cwd, root: $root,
   agentId: (.agent_id // null), agentType: (.agent_type // null),
   toolName: .tool_name, toolInput: .tool_input, hookPid: $hook, hookStart: $hookStart, createdAt: $at}' \
  <<< "$payload" > "$request.tmp" || exit 0
chmod 600 "$request.tmp" 2>/dev/null || true
mv "$request.tmp" "$request"
left="it ended before it could hand an answer over"
print=$(sha256_stdin < "$request")

# True when the session's registry shows the prompt answered: it showed the session blocked on a permission prompt and
# no longer does, or shows a later block, as when the next prompt comes up between two looks; or, for the main
# conversation's request, its status has moved on since the hook began without showing the block now. A background
# sub-agent's request waits while the registry never shows a block, and then only the short wait ends it, or Claude Code,
# which stops this hook with the sub-agent. The registry is session-wide, so another prompt answered in the tab can end
# this wait too, leaving this one to the tab.
seen=""
case $first in "waiting permission prompt "*) seen=$first ;; esac
answered_elsewhere() {
  local now
  now=$(status_now) && [ -n "$now" ] || return 1 # an empty read is a file being written
  case $now in "waiting permission prompt "*)
    [ -z "$seen" ] || [ "$now" = "$seen" ] || return 0
    seen=$now
    return 1 ;;
  esac
  [ -z "$seen" ] || return 0
  # The hook's first read gave nothing: this one is what later looks are held against.
  if [ -z "$first" ]; then first=$now; return 1; fi
  [ -z "$agent" ] && [ "${now##* }" != "${first##* }" ]
}

# True when another request of this session waits in a hook that still runs.
other_waiting() {
  local h_pid h_start
  set -- "$dir"/*.json
  [ $# -gt 1 ] || return 1
  # shellcheck disable=SC2016 # jq expands the filter variables.
  while IFS=$'\t' read -r h_pid h_start; do
    if [ -n "$h_pid" ] && process_start_matches "$h_pid" "$h_start"; then return 0; fi
  done <<EOF
$(jq_files -r --argjson pid "$pid" --arg id "$id" \
  'select(.pid == $pid and .id != $id) | "\(.hookPid)\t\(.hookStart)"' -- "$@")
EOF
  return 1
}

too_old() {
  local waited="$((SECONDS / 60)) minutes"
  [ "$SECONDS" -lt 7200 ] || waited="$((SECONDS / 3600)) hours"
  left="its request was too old (it waited $waited for an answer)"
  exit 0
}
tab_answered() {
  left="a prompt in this session was answered, its own or another one"
  exit 0
}

# receipt <nonce> <verdict>: tells the prompt.sh that offered the decision what became of it.
receipt() {
  printf '%s\n' "$2" > "$dir/$id.receipt.$1.tmp" && mv "$dir/$id.receipt.$1.tmp" "$dir/$id.receipt.$1"
}

# take <decision file>: hands one offered decision to this hook and acts on it. Returns when the hook goes on waiting.
take() {
  local answer="" fingerprint="" nonce="" b1="" b2="" b3="" b4="" claim="" now_owner
  mv "$1" "$dir/$id.taken.$$" 2>/dev/null || return 0
  if [ -L "$dir/$id.taken.$$" ]; then
    rm -f "$dir/$id.taken.$$"
    return 0
  fi
  read -r answer fingerprint nonce b1 b2 b3 b4 claim < "$dir/$id.taken.$$" || true
  rm -f "$dir/$id.taken.$$"
  case $nonce in '' | *[!0-9a-f]*) return 0 ;; esac
  if [ "$fingerprint" != "$print" ] || { [ "$answer" != allow ] && [ "$answer" != deny ]; }; then
    receipt "$nonce" refused
    return 0
  fi
  if answered_elsewhere; then
    receipt "$nonce" late
    tab_answered
  fi
  # Who answers for the session is decided again now, under the lock adopt.sh and claim.sh take, so an adoption or a
  # take-over since the answer was offered wins.
  take_repository_lock "$root"
  trap 'release_repository_lock; finish' EXIT
  # The lock can take seconds: the tab may have answered meanwhile.
  if answered_elsewhere; then
    receipt "$nonce" late
    tab_answered
  fi
  # The answer stands only while the claim it was given under is live and unchanged: a restart, a rebind or a take-over
  # since then drops it.
  now_owner=$(request_owner "$reg")
  if [ -z "$claim" ] || [ "$now_owner" != "$claim" ] || [ "$(record_provider "$claim")" != claude ]; then
    release_repository_lock
    trap finish EXIT
    receipt "$nonce" notyours
    return 0
  fi
  # In one read: the claim, its registry entry and its process are still those the answer was given under.
  if ! claim_stands "$claim" "$b1 $b2 $b3 $b4"; then
    release_repository_lock
    trap finish EXIT
    receipt "$nonce" notyours
    return 0
  fi
  # Last before the decision goes out, after every read that can be slow: the wait has not ended.
  if [ "$SECONDS" -ge "$end" ]; then
    receipt "$nonce" expired
    too_old
  fi
  if [ "$answer" = allow ]; then
    echo '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}'
  else
    echo '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"The user declined this through their Anderton."}}}'
  fi
  # Claude Code acts on this unless the tab answered first, which a hook can't see after the fact: handed, not applied.
  receipt "$nonce" handed
  left=""
  exit 0
}

long=${ANDERTON_REQUEST_WAIT:-86400} short=${ANDERTON_SHORT_WAIT:-600}
[ "$short" -le "$long" ] || short=$long
take_margin=${ANDERTON_TAKE_MARGIN:-15}
end=$short shared="" beside=""
SECONDS=0
while [ "$SECONDS" -lt "$end" ]; do
  process_start_matches "$pid" "$start" || { left=""; exit 0; }
  # Each answer is offered in a file of its own, and the rename is the one atomic step that hands it to this hook:
  # prompt.sh withdraws its own the same way.
  # An offer is taken only while there is time to wait for the lock and decide ownership before the wait ends.
  if [ "$((SECONDS + take_margin))" -lt "$end" ]; then
    for f in "$dir/$id".decision.*; do
      # Only a published offer, named by its nonce alone, and a file of its own: never one still being written, one
      # being withdrawn, or a link to either.
      case ${f##*.decision.} in '' | *[!0-9a-f]*) continue ;; esac
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      take "$f"
    done
  fi
  if answered_elsewhere; then tab_answered; fi
  if [ -z "$shared" ]; then
    if [ -n "$seen" ]; then end=$long; fi
    # A request the tab has just answered can still be there until its hook looks again, 5 seconds at most.
    if ! other_waiting; then beside=""
    elif [ -z "$beside" ]; then beside=$SECONDS
    elif [ "$((SECONDS - beside))" -gt 10 ]; then
      shared=1
      [ "$((SECONDS + short))" -ge "$end" ] || end=$((SECONDS + short))
    fi
  fi
  if [ "$SECONDS" -lt 60 ]; then sleep 1; else sleep 5; fi
done
too_old
