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
owner=$(request_owner "$reg")
[ -n "$owner" ] || exit 0
cwd=$(jq -r '.cwd // empty' "$reg")
name=$(jq -r '.name // empty' "$reg")

dir="$holders/requests"
mkdir -p "$dir"
chmod 700 "$dir" 2>/dev/null || true
id=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
[ -n "$id" ] || exit 0
request="$dir/$id.json"
trap 'rm -f "$request" "$request.tmp"' EXIT
# The payload goes in on stdin: a large tool input passed as an argument would overflow the argument list.
jq --arg id "$id" --arg sid "$sid" --argjson pid "$pid" --arg start "$(proc_start "$pid")" --arg name "$name" \
  --arg cwd "$cwd" --arg root "$(project_root "$cwd")" --argjson hook "$$" --arg hookStart "$(proc_start "$$")" \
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

end=$(( $(date +%s) + ${ANDERTON_REQUEST_WAIT:-590} ))
while [ "$(date +%s)" -lt "$end" ]; do
  [ -n "$(proc_age "$pid")" ] || exit 0
  # The rename is the one atomic step that hands a decision to this hook: prompt.sh withdraws it the same way.
  if mv "$dir/$id.decision" "$dir/$id.taken.$$" 2>/dev/null; then
    answer="" fingerprint="" nonce=""
    read -r answer fingerprint nonce < "$dir/$id.taken.$$" || true
    rm -f "$dir/$id.taken.$$"
    case $nonce in '' | *[!0-9a-f]*) continue ;; esac
    if [ "$fingerprint" != "$print" ] || { [ "$answer" != allow ] && [ "$answer" != deny ]; }; then
      receipt "$nonce" refused
    elif answered_elsewhere; then
      receipt "$nonce" late
      exit 0
    else
      receipt "$nonce" applied
      if [ "$answer" = allow ]; then
        echo '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}'
      else
        echo '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"The user declined this through their Anderton."}}}'
      fi
      exit 0
    fi
  fi
  if answered_elsewhere; then exit 0; fi
  sleep 1
done
exit 0
