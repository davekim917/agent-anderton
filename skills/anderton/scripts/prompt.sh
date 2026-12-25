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
# Exit 0: the request's hook took the answer and handed it to the session. 2: bad usage. 3: refused, or nothing was
# answered. 4: the hook took the answer and did not say what became of it.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail
# A repository named by an inherited variable would decide whose session this is.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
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
  local found
  found=$(live_sessions_named "$name")
  [ -n "$found" ] || refuse "No live session is named $name."
  case $found in *$'\n'*) refuse "More than one live session is named $name." ;; esac
  reg=$found
  if ! { sid=$(jq -r '.sessionId // empty' "$reg") && spid=$(jq -r '.pid' "$reg") && cwd=$(jq -r '.cwd // empty' "$reg") &&
    started=$(jq -r '.startedAt // empty | floor' "$reg"); }; then
    refuse "Could not read $name's registry entry."
  fi
}

# The caller is the Claude Code session its process runs under, whatever its environment says. Codex and agy sessions
# can't be told apart by their process tree, so prompt.sh doesn't run under them.
caller_identity() {
  local me
  me=$(registered_ancestor) ||
    refuse "prompt.sh runs only under a Claude Code Anderton, which its process tree names. Under Codex or agy, the user answers the prompt in $name's tab."
  CLAUDE_PID=$me
  CLAUDE_CODE_SESSION_ID=$(jq -r '.sessionId // empty' "$sessions/$me.json")
  export CLAUDE_PID CLAUDE_CODE_SESSION_ID
  unset CODEX_THREAD_ID ANDERTON_AGY_SESSION
}

# Drops what a hook that ended without cleaning up left behind: a request whose hook is gone, wherever it came from, and
# any decision, receipt or withdrawn answer with no request, ten minutes after it was written. A session's note on why its
# hook left a prompt to the tab goes with the session.
reap_requests() {
  local f
  [ -d "$holders/requests" ] || return 0
  for f in "$holders"/requests/*.json; do
    [ -f "$f" ] || continue
    process_start_matches "$(jq -r '.hookPid // empty' "$f" 2>/dev/null)" "$(jq -r '.hookStart // empty' "$f" 2>/dev/null)" ||
      rm -f "$f"
  done
  for f in "$holders"/requests/*.left; do
    [ -f "$f" ] || continue
    process_start_matches "$(basename "$f" .left)" "$(sed -n 2p "$f" 2>/dev/null)" || rm -f "$f"
  done
  find "$holders/requests" -type f ! -name '*.json' ! -name '*.left' -mmin +10 2>/dev/null | while IFS= read -r f; do
    [ -f "$holders/requests/$(basename "$f" | cut -d. -f1).json" ] || rm -f "$f"
  done
}

# The requests the session's hook is waiting on, in this repository, one file path a line, oldest first.
pending_requests() {
  local f
  for f in "$holders"/requests/*.json; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    jq -e --arg sid "$sid" --argjson pid "$spid" --arg root "$root" '.sessionId == $sid and .pid == $pid and .root == $root' \
      "$f" >/dev/null 2>&1 || continue
    printf '%s %s\n' "$(jq -r '.createdAt // ""' "$f")" "$f"
  done | sort | cut -d' ' -f2-
}

# Why the hook of the prompt the session is blocked on now left it to the tab, or nothing. A background sub-agent's
# prompt comes up in the tab only once its hook has ended, so the block can start a moment after the note.
left_to_tab() {
  local left="$holders/requests/$spid.left" at start why since
  [ -f "$left" ] || return 0
  { IFS= read -r at && IFS= read -r start && IFS= read -r why; } < "$left" || return 0
  since=$(jq -r '(.statusUpdatedAt // 0) / 1000 | floor' "$reg" 2>/dev/null) || return 0
  if process_start_matches "$spid" "$start" && [ "$since" -le "$((at + 10))" ]; then printf '%s\n' "$why"; fi
}

load_session
caller_identity
root=$(invoking_root)
[ -n "$(caller_claim "$root")" ] ||
  refuse "Only a session holding an Anderton role in this project may read its sessions' requests."
[ "$(project_root "${cwd:-/}")" = "$root" ] || refuse "$name is in another project."
if [ "$CLAUDE_PID" = "$spid" ] || has_ancestor "$$" "$spid"; then
  refuse "prompt.sh runs inside $name itself, and a session never answers its own request."
fi
owner=""
mine=$(caller_claim "$root")
# An answer is checked against the claim's recorded start time, so a holder exec'd since it claimed records its new one
# first, as its next turn's end would.
if [ -n "$mine" ] && claim_restarted "$mine"; then
  rebind_scope=$(jq -r '.scope // empty' "$mine")
  "$anderton_scripts/claim.sh" --rebind ${rebind_scope:+--project "$rebind_scope"} >/dev/null 2>&1 || true
  mine=$(caller_claim "$root")
fi
mine_binding=$(claim_binding "$mine") || mine_binding=""
if [ -n "$mine" ] && [ "$(request_owner "$reg")" = "$mine" ]; then owner=1; fi
# An Anderton may read any session in its project; answering needs one it answers for.
if [ -z "$owner" ] && [ -n "$answer" ]; then
  refuse "This Anderton does not answer for $name: only the Anderton that started or adopted it, or the repository's Anderton when none did, may answer its requests."
fi
reap_requests
requests=$(pending_requests)
if [ -z "$requests" ]; then
  if [ "$(jq -r '"\(.status // "") \(.waitingFor // "")"' "$reg" 2>/dev/null)" = "waiting permission prompt" ]; then
    why=$(left_to_tab)
    [ -z "$why" ] || refuse "$name's hook no longer holds the prompt it is blocked on, because $why: open its tab."
    refuse "$name is blocked on a prompt its hook never handed over (the session started before the hook was installed and gets it once it restarts, no Anderton answered for it then, or this kind of prompt has no hook): open its tab."
  fi
  refuse "$name has no permission request waiting."
fi

if [ -z "$answer" ]; then
  printf 'Session: %s\nDirectory: %s\n' "$name" "$cwd"
  # Each request is read from a copy: its hook can remove it at any moment.
  snap=$(mktemp "${TMPDIR:-/tmp}/anderton-request.XXXXXX")
  trap 'rm -f "$snap"' EXIT
  while IFS= read -r f; do
    cp "$f" "$snap" 2>/dev/null || continue
    f=$snap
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
  if [ "$(sha256_stdin < "$f" 2>/dev/null)" = "$expected" ]; then request=$f; fi
done <<EOF
$requests
EOF
[ -n "$request" ] || refuse "No request $name is waiting on has that fingerprint: it was answered, changed or left to its tab. Read it again and show the user the one waiting."
id=$(jq -r '.id' "$request" 2>/dev/null) || refuse "$name's request was answered or withdrawn meanwhile."
dir="$holders/requests"
case $answer in yes) decision=allow ;; *) decision=deny ;; esac
nonce=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
offer="$dir/$id.decision.$nonce"
receipt="$dir/$id.receipt.$nonce"
# Each answer is its own file, published whole by a rename: the hook takes one at a time, and this one is withdrawn by
# name, so no answer can ever stand in for another. It names the claim it was given under, which the hook checks again.
# The claim is the one this caller held when it was checked: a take-over since then leaves nothing to answer with.
[ -n "$mine_binding" ] && [ "$(caller_claim "$root")" = "$mine" ] && [ "$(claim_binding "$mine")" = "$mine_binding" ] ||
  refuse "This Anderton's claim changed while it answered."
printf '%s %s %s %s %s\n' "$decision" "$expected" "$nonce" "$mine_binding" "$mine" > "$offer.tmp"
mv "$offer.tmp" "$offer"
verdict=""
for _ in $(seq 1 "${ANDERTON_ANSWER_WAIT:-15}"); do
  if [ -f "$receipt" ] && [ ! -L "$receipt" ]; then verdict=$(cat "$receipt"); break; fi
  sleep 1
done
if [ -z "$verdict" ]; then
  # Withdrawn by the same atomic rename the hook takes it by: exactly one of the two gets it.
  if mv "$offer" "$offer.withdrawn" 2>/dev/null; then
    rm -f "$offer.withdrawn"
    refuse "$name's hook did not take the answer in time, and it was withdrawn: open its tab."
  fi
  for _ in 1 2 3 4 5; do
    if [ -f "$receipt" ] && [ ! -L "$receipt" ]; then verdict=$(cat "$receipt"); break; fi
    sleep 1
  done
fi
rm -f "$receipt"
case $verdict in
  handed) echo "Handed $answer to $name's hook for that request. It takes effect unless the user already answered the prompt in $name's tab." ;;
  late) refuse "$name's prompt was answered in its tab first." ;;
  expired) refuse "$name's hook ran out of time before it could answer: open its tab." ;;
  refused) refuse "$name's hook refused the answer." ;;
  notyours) refuse "Who answers for $name, or this Anderton's claim (a restart, a rebind, a take-over), changed before its hook took the answer." ;;
  *)
    echo "prompt.sh: $name's hook took the answer and did not say what became of it: open its tab." >&2
    exit 4
    ;;
esac
