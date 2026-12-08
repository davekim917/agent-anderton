#!/usr/bin/env bash
# PermissionRequest hook. Hands a permission request a session raises, its own or a sub-agent's, to the Anderton that
# answers for that session (request_owner), and returns the decision that Anderton writes for that exact request: a file
# keyed by the request's id whose fingerprint is the sha256 of the request file, which holds the full tool input. Its
# decision names no permission change, so an allow covers this one call. With no such decision before the wait ends
# (ANDERTON_REQUEST_WAIT seconds, 590 by default, inside the hook's 600), once the session's registry shows its prompt
# answered in its tab, or in a session no live Anderton answers for, it returns none and the session's own prompt stands.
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
[ -n "$owner" ] && [ "$(claim_state "$owner")" = live ] || exit 0
root=$(project_root "$cwd")

dir="$holders/requests"
mkdir -p "$dir"
chmod 700 "$dir" 2>/dev/null || true
id=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
[ -n "$id" ] || exit 0
request="$dir/$id.json"
trap 'rm -f "$request" "$request.tmp"' EXIT
# The payload goes in on stdin: a large tool input passed as an argument would overflow the argument list.
jq --arg id "$id" --arg sid "$sid" --argjson pid "$pid" --arg start "$(proc_start "$pid")" --arg name "$name" \
  --arg cwd "$cwd" --arg root "$root" --argjson hook "$$" --arg hookStart "$(proc_start "$$")" \
  --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
  {id: $id, sessionId: $sid, pid: $pid, procStart: $start, name: $name, cwd: $cwd, root: $root,
   agentId: (.agent_id // null), agentType: (.agent_type // null),
   toolName: .tool_name, toolInput: .tool_input, hookPid: $hook, hookStart: $hookStart, createdAt: $at}' \
  <<< "$payload" > "$request.tmp" || exit 0
chmod 600 "$request.tmp" 2>/dev/null || true
mv "$request.tmp" "$request"
print=$(sha256_stdin < "$request")

# True when the session's registry shows the prompt answered: it showed the session blocked on a permission prompt and
# no longer does. A sub-agent's request can wait while the registry never shows a block, and then only the wait ends it.
# The registry is session-wide, so another prompt answered in the tab can end this wait too, leaving this one to the tab.
seen=""
answered_elsewhere() {
  local now
  now=$(jq -r '"\(.status // "") \(.waitingFor // "")"' "$reg" 2>/dev/null) || return 1
  if [ "$now" = "waiting permission prompt" ]; then
    seen=1
    return 1
  fi
  [ -n "$seen" ]
}

# receipt <nonce> <verdict>: tells the prompt.sh that offered the decision what became of it.
receipt() {
  printf '%s\n' "$2" > "$dir/$id.receipt.$1.tmp" && mv "$dir/$id.receipt.$1.tmp" "$dir/$id.receipt.$1"
}

# take <decision file>: hands one offered decision to this hook and acts on it. Returns when the hook goes on waiting.
take() {
  local answer="" fingerprint="" nonce="" claim_id="" claim="" now_owner
  mv "$1" "$dir/$id.taken.$$" 2>/dev/null || return 0
  read -r answer fingerprint nonce claim_id claim < "$dir/$id.taken.$$" || true
  rm -f "$dir/$id.taken.$$"
  case $nonce in '' | *[!0-9a-f]*) return 0 ;; esac
  if [ "$fingerprint" != "$print" ] || { [ "$answer" != allow ] && [ "$answer" != deny ]; }; then
    receipt "$nonce" refused
    return 0
  fi
  if answered_elsewhere; then
    receipt "$nonce" late
    exit 0
  fi
  # Who answers for the session is decided again now, under the lock adopt.sh and claim.sh take, so an adoption or a
  # take-over since the answer was offered wins.
  take_repository_lock "$root"
  trap 'release_repository_lock; rm -f "$request" "$request.tmp"' EXIT
  # The lock can take seconds: the tab may have answered, or the wait run out, meanwhile.
  if answered_elsewhere; then
    receipt "$nonce" late
    exit 0
  fi
  if [ "$(date +%s)" -ge "$end" ]; then
    receipt "$nonce" expired
    exit 0
  fi
  now_owner=$(request_owner "$reg")
  if [ "$now_owner" != "$claim" ] || [ "$(jq -r '.claimId // "-"' "$claim" 2>/dev/null)" != "$claim_id" ]; then
    release_repository_lock
    trap 'rm -f "$request" "$request.tmp"' EXIT
    receipt "$nonce" notyours
    return 0
  fi
  if [ "$answer" = allow ]; then
    echo '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}'
  else
    echo '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"The user declined this through their Anderton."}}}'
  fi
  receipt "$nonce" applied
  exit 0
}

end=$(( $(date +%s) + ${ANDERTON_REQUEST_WAIT:-590} ))
while [ "$(date +%s)" -lt "$end" ]; do
  [ -n "$(proc_age "$pid")" ] || exit 0
  # Each answer is offered in a file of its own, and the rename is the one atomic step that hands it to this hook:
  # prompt.sh withdraws its own the same way.
  for f in "$dir/$id".decision.*; do
    # Only a published offer, named by its nonce alone: never one still being written or being withdrawn.
    case ${f##*.decision.} in '' | *[!0-9a-f]*) continue ;; esac
    [ -f "$f" ] || continue
    take "$f"
  done
  if answered_elsewhere; then exit 0; fi
  sleep 1
done
exit 0
