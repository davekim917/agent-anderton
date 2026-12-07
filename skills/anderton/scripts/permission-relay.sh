#!/usr/bin/env bash
# PermissionRequest hook. Hands a permission request a session raises, its own or a sub-agent's, to the Anderton that
# answers for that session, and returns the decision that Anderton writes for that exact request: a file keyed by the
# request's id whose fingerprint is the sha256 of the request file, which holds the full tool input. Its decision names
# no permission change, so an allow covers this one call. With no such decision before the wait ends
# (ANDERTON_REQUEST_WAIT seconds, 590 by default, inside the hook's 600), once the session's prompt is answered in its
# tab, or in a session no Anderton answers for, it returns no decision and the session's own prompt stands.
# Same Unix user throughout: this prevents mistakes, not an attacker.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

payload=$(cat)
command -v jq >/dev/null 2>&1 || exit 0
sid=$(jq -r '.session_id // empty' <<< "$payload" 2>/dev/null) || exit 0
[ -n "$sid" ] || exit 0
pid=$(registered_ancestor) || exit 0
reg="$sessions/$pid.json"
[ "$(jq -r '.sessionId // empty' "$reg" 2>/dev/null)" = "$sid" ] || exit 0
cwd=$(jq -r '.cwd // empty' "$reg" 2>/dev/null)
name=$(jq -r '.name // empty' "$reg" 2>/dev/null)
[ -n "$cwd" ] && [ -n "$name" ] || exit 0
root=$(project_root "$cwd")
records=$(project_holders "$root")
[ -n "$records" ] || exit 0
# An Anderton's own prompts are the user's to answer in its tab.
while IFS= read -r r; do
  if [ -n "$r" ] && { is_holder "$reg" "$r" || holds_process "$reg" "$r"; }; then exit 0; fi
done <<EOF
$records
EOF

dir="$holders/requests"
mkdir -p "$dir"
chmod 700 "$dir" 2>/dev/null || true
id=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
[ -n "$id" ] || exit 0
request="$dir/$id.json"
trap 'rm -f "$request" "$dir/$id.decision"' EXIT
jq -n --arg id "$id" --arg sid "$sid" --argjson pid "$pid" --arg start "$(proc_start "$pid")" --arg name "$name" \
  --arg cwd "$cwd" --arg root "$root" --argjson hook "$$" --arg hookStart "$(proc_start "$$")" \
  --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson p "$payload" '
  {id: $id, sessionId: $sid, pid: $pid, procStart: $start, name: $name, cwd: $cwd, root: $root,
   agentId: ($p.agent_id // null), agentType: ($p.agent_type // null),
   toolName: $p.tool_name, toolInput: $p.tool_input, hookPid: $hook, hookStart: $hookStart, createdAt: $at}' \
  > "$request.tmp" || exit 0
chmod 600 "$request.tmp" 2>/dev/null || true
mv "$request.tmp" "$request"
print=$(sha256_stdin < "$request")

# True when the session's registry shows the prompt answered: it showed the session blocked on a permission prompt and
# no longer does. A sub-agent's request can wait while the registry never shows a block, and then only the wait ends it.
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

end=$(( $(date +%s) + ${ANDERTON_REQUEST_WAIT:-590} ))
while [ "$(date +%s)" -lt "$end" ]; do
  [ -n "$(proc_age "$pid")" ] || exit 0
  # The rename is the one atomic step that hands this decision to this hook: prompt.sh withdraws it the same way.
  if mv "$dir/$id.decision" "$dir/$id.taken" 2>/dev/null; then
    read -r answer fingerprint < "$dir/$id.taken" || answer=""
    if [ "${fingerprint:-}" != "$print" ] || { [ "$answer" != allow ] && [ "$answer" != deny ]; }; then
      echo refused >> "$dir/$id.taken"
    elif answered_elsewhere; then
      echo late >> "$dir/$id.taken"
      exit 0
    else
      echo applied >> "$dir/$id.taken"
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
