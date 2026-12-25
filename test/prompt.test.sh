#!/usr/bin/env bash
# shellcheck disable=SC2016 # check runs its eval strings later, so they must not expand here
# prompt.sh and permission-relay.sh: an Anderton answers a session's permission request only through that session's
# PermissionRequest hook, only with a decision bound to that exact request, and only for a session it answers for.
# Every session here is a real process, and each command runs as its child, so identity comes from the process tree as
# it does in Claude Code.
# Bash 3.2 and BSD userland, like the scripts it drives.
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

here="$(cd "$(dirname "$0")" && pwd)"
scripts="$here/../skills/anderton/scripts"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-prompt.XXXXXX")
work=$(cd "$work" && pwd -P)
hosts=""
cleanup() {
  local p
  for p in $hosts; do kill "$p" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT
export CLAUDE_CONFIG_DIR="$work/claude" ANDERTON_HANDOFF_DIR="$work/handoff" HOME="$work/home" CODEX_HOME="$work/codex"
mkdir -p "$CLAUDE_CONFIG_DIR/sessions" "$HOME" "$CODEX_HOME" "$work/bin"
printf '#!/usr/bin/env bash\necho "[]"\n' > "$work/bin/claude"
chmod +x "$work/bin/claude"
export PATH="$work/bin:$PATH"
requests="$CLAUDE_CONFIG_DIR/anderton/requests"
export ANDERTON_REQUEST_WAIT=90 ANDERTON_ANSWER_WAIT=15 ANDERTON_TAKE_MARGIN=3

failures=0
check() { # check <description> <command...>
  local what=$1
  shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what"; failures=$((failures + 1)); fi
}
contains() { case $out in *"$1"*) return 0 ;; *) return 1 ;; esac; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

repo="$work/repo"
other="$work/other"
for r in "$repo" "$other"; do
  git init -q "$r"
  git -C "$r" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m init
done

# host <name> <cwd> <session id>: a live process registered as a Claude Code session, which runs each command
# run_in or bg_in gives it as its own child.
host() {
  local d="$work/host-$1" p
  mkdir -p "$d"
  (cd "$2" && exec bash -c 'while :; do for c in "$1"/cmd.*; do [ -f "$c" ] || continue; mv "$c" "$c.run" || continue
    . "$c.run"; rm -f "$c.run"; done; sleep 0.1; done' host "$d") &
  p=$!
  hosts="$hosts $p"
  last_pid=$p
  jq -nc --argjson pid "$p" --argjson at "$(date +%s)000" --arg sid "$3" --arg cwd "$2" --arg name "$1" \
    '{pid: $pid, startedAt: $at, sessionId: $sid, cwd: $cwd, name: $name, kind: "interactive", status: "idle"}' \
    > "$CLAUDE_CONFIG_DIR/sessions/$p.json"
}
pid_of() { # pid_of <host>: the pid that host is registered under
  local f
  for f in "$CLAUDE_CONFIG_DIR"/sessions/*.json; do
    if [ "$(jq -r '.name // empty' "$f")" = "$1" ]; then jq -r .pid "$f"; return; fi
  done
}
send() { # send <host> <line>: queues one shell line for the host
  local n=$RANDOM$RANDOM
  printf '%s\n' "$2" > "$work/host-$1/tmp.$n"
  mv "$work/host-$1/tmp.$n" "$work/host-$1/cmd.$n"
}
run_in() { # run_in <host> <command...>: runs it as the host's child; sets $out and $status
  local h=$1 n=$RANDOM$RANDOM
  shift
  send "$h" "$(printf '%q ' "$@") > $(printf '%q' "$work/host-$h/out.$n") 2>&1; echo \$? > $(printf '%q' "$work/host-$h/rc.$n")"
  for _ in $(seq 1 600); do [ -s "$work/host-$h/rc.$n" ] && break; sleep 0.1; done
  out=$(cat "$work/host-$h/out.$n" 2>/dev/null || true)
  status=$(cat "$work/host-$h/rc.$n" 2>/dev/null || echo 99)
}
ask() { # ask <host> <label> <tool input JSON> [agent id]: the session's PermissionRequest hook gets a request, in the background
  local payload sid=${ask_sid:-}
  [ -n "$sid" ] || sid=$(jq -r .sessionId "$CLAUDE_CONFIG_DIR/sessions/$(pid_of "$1").json")
  printf '%s' "$3" > "$work/input.$2"
  payload=$(jq -nc --arg sid "$sid" --slurpfile input "$work/input.$2" --arg agent "${4:-}" '
    {session_id: $sid, hook_event_name: "PermissionRequest", tool_name: "Bash", tool_input: $input[0],
     permission_suggestions: [{type: "addRules", destination: "localSettings"}]}
    + (if $agent != "" then {agent_id: $agent, agent_type: "general-purpose"} else {} end)')
  printf '%s' "$payload" > "$work/payload.$2"
  rm -f "$work/hook.$2.out" "$work/hook.$2.rc"
  send "$1" "(env ${relay_path:+PATH=$(printf '%q' "${relay_path:-}")} ANDERTON_REQUEST_WAIT=${relay_wait:-90} ANDERTON_SHORT_WAIT=${short_wait:-} ANDERTON_TAKE_MARGIN=${take_margin:-3} $(printf '%q' "${relay_scripts:-$scripts}/permission-relay.sh") < $(printf '%q' "$work/payload.$2") > $(printf '%q' "$work/hook.$2.out") 2>&1; echo \$? > $(printf '%q' "$work/hook.$2.rc")) &"
}
hook_done() { # hook_done <label>: waits for that hook to end
  for _ in $(seq 1 400); do [ -s "$work/hook.$1.rc" ] && return 0; sleep 0.1; done
  return 1
}
hook_says() { cat "$work/hook.$1.out" 2>/dev/null || true; }
request_for() { # request_for <command text>: waits for, and prints, the request file holding that command
  local f
  for _ in $(seq 1 100); do
    for f in "$requests"/*.json; do
      [ -f "$f" ] || continue
      if [ "$(jq -r '.toolInput.command // empty' "$f")" = "$1" ]; then printf '%s\n' "$f"; return 0; fi
    done
    sleep 0.1
  done
  return 1
}
blocked() { # blocked <host> [waitingFor]: its registry says it waits on a permission prompt; with "idle", that it does not
  local f
  f="$CLAUDE_CONFIG_DIR/sessions/$(pid_of "$1").json"
  if [ "${2:-}" = idle ]; then jq -c '.status = "idle" | .waitingFor = null | .statusUpdatedAt += 1' "$f" > "$f.tmp"
  else jq -c '.status = "waiting" | .waitingFor = "permission prompt" | .statusUpdatedAt = 1' "$f" > "$f.tmp"; fi
  mv "$f.tmp" "$f"
}
allowed() { [ "$(hook_says "$1" | jq -r '.hookSpecificOutput.decision.behavior' 2>/dev/null)" = allow ]; }
denied() { [ "$(hook_says "$1" | jq -r '.hookSpecificOutput.decision.behavior' 2>/dev/null)" = deny ]; }
no_decision() { hook_done "$1" && [ -z "$(hook_says "$1")" ]; }
ends_soon() { # ends_soon <label>: that hook ends within 5 seconds, with no decision
  for _ in $(seq 1 50); do [ -s "$work/hook.$1.rc" ] && break; sleep 0.1; done
  [ -s "$work/hook.$1.rc" ] && [ -z "$(hook_says "$1")" ]
}
prompt_as() { local h=$1; shift; run_in "$h" "$scripts/prompt.sh" "$@"; }
offer_text() { # offer_text <request file> <allow|deny> <nonce> <claim>: an answer offered under that claim as it stands now
  local binding
  # shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
  binding=$(. "$scripts/session-lib.sh" && claim_binding "$4")
  printf '%s %s %s %s %s\n' "$2" "$(sha "$1")" "$3" "$binding" "$4"
}
offer() { # offer <request file> <allow|deny> <nonce> <claim> [suffix]: publishes that answer, under that file suffix
  local f
  f="$requests/$(jq -r .id "$1").decision.$3${5:-}"
  # Whole or not at all, as prompt.sh publishes: a polling hook would take a file still being written.
  offer_text "$1" "$2" "$3" "$4" > "$f.part"
  mv "$f.part" "$f"
}
put_offer() { # put_offer <decision file> <line>: publishes one offer line whole, as prompt.sh does
  printf '%s\n' "$2" > "$1.part"
  mv "$1.part" "$1"
}
receipt_is() { [ "$(cat "$requests/$(jq -r .id "$1").receipt.$2" 2>/dev/null)" = "$3" ]; }

# The repository's Anderton (lead), a project's (side), a worker each started, a session nobody started (loose), and a
# session in another repository with an Anderton of its own (far-lead, far).
host lead "$repo" lead-1
pid_lead=$last_pid
host side "$repo" side-1
pid_side=$last_pid
host loose "$repo" loose-1
host far-lead "$other" far-lead-1
pid_far_lead=$last_pid
host far "$other" far-1
run_in lead env CLAUDE_PID="$pid_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh"
run_in side env CLAUDE_PID="$pid_side" CLAUDE_CODE_SESSION_ID=side-1 "$scripts/claim.sh" --project side
run_in far-lead env CLAUDE_PID="$pid_far_lead" CLAUDE_CODE_SESSION_ID=far-lead-1 "$scripts/claim.sh"
host lead-worker "$repo" lw-1
host side-worker "$repo" sw-1
run_in lead env CLAUDE_PID="$pid_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/adopt.sh" lead-worker
check "fixture: the repository's Anderton adopts its worker" eval '[ "$status" -eq 0 ]'
run_in side env CLAUDE_PID="$pid_side" CLAUDE_CODE_SESSION_ID=side-1 "$scripts/adopt.sh" side-worker
check "fixture: the project's Anderton adopts its worker" eval '[ "$status" -eq 0 ]'

# Before any hook has handed a request over, there is no request directory: the session's prompt is its tab's.
blocked lead-worker
prompt_as lead lead-worker
check "a blocked session with no request handed over sends the user to its tab" eval '[ "$status" -eq 3 ] && contains "open its tab"'
check "  with the reasons there can be when its hook left no note" eval 'contains "started before the hook was installed" && contains "or its hook was stopped"'

# A request that waits all through this suite, answered at its end: past the short wait, since its session shows the
# block, and past the first minute, when the hook looks less often. Each date, jq, ps or sleep it starts leaves a line.
host patient "$repo" patient-1
mkdir -p "$work/count-bin"
for tool in date jq ps sleep; do
  printf '#!/usr/bin/env bash\necho >> %q\nexec %q "$@"\n' "$work/started" "$(command -v "$tool")" > "$work/count-bin/$tool"
  chmod +x "$work/count-bin/$tool"
done
blocked patient
patient_since=$(date +%s)
relay_path="$work/count-bin:$PATH" relay_wait=3600 short_wait=5 ask patient patient '{"command":"touch after-a-long-wait"}'

# A request carries the whole tool input, and only the decision bound to it answers it.
long=$(seq -f 'touch file-%03g' 1 120)
blocked lead-worker
ask lead-worker long "$(jq -nc --arg c "$long" '{command: $c, description: "Make the files"}')"
req_long=$(request_for "$long")
check "the hook records the request with its full tool input" [ -n "$req_long" ]
prompt_as lead lead-worker
check "prompt.sh shows the whole command, every line of it" eval '[ "$status" -eq 0 ] && contains "touch file-001" && contains "touch file-120" && contains "Make the files"'
check "  and the request's fingerprint, the sha256 of the request file" contains "Fingerprint: $(sha "$req_long")"
fp_long=$(sha "$req_long")
ask lead-worker short '{"command":"touch short"}'
req_short=$(request_for "touch short")
fp_short=$(sha "$req_short")
prompt_as lead lead-worker
check "two waiting requests are both listed" eval 'contains "touch short" && contains "touch file-120"'
prompt_as lead lead-worker yes 0000000000000000000000000000000000000000000000000000000000000000
check "a fingerprint no waiting request has answers nothing" eval '[ "$status" -eq 3 ] && contains "Nothing was answered"'
prompt_as lead lead-worker yes "$fp_short"
check "REQUIRED: prompt.sh <name> yes <fingerprint> answers that request through the session's hook" \
  eval '[ "$status" -eq 0 ] && contains "Handed yes" && hook_done short && allowed short'
check "  allowing this one call, with no permission change" eval '! hook_says short | grep -q updatedPermissions'
check "  while the other request is still waiting, unanswered" eval '[ ! -s "$work/hook.long.rc" ] && [ -f "$req_long" ]'
prompt_as lead lead-worker no "$fp_long"
check "REQUIRED: prompt.sh <name> no <fingerprint> refuses that request through the session's hook" \
  eval '[ "$status" -eq 0 ] && hook_done long && denied long'
check "an answered request is gone" eval '[ ! -e "$req_long" ] && [ ! -e "$req_short" ]'
prompt_as lead lead-worker yes "$fp_short"
check "the same answer can't be replayed" eval '[ "$status" -eq 3 ]'

# A decision is for one request: an identical later request is a new request with a new fingerprint.
ask lead-worker again '{"command":"touch short"}'
req_again=$(request_for "touch short")
check "an identical later request reads a new fingerprint" eval '[ -n "$req_again" ] && [ "$(sha "$req_again")" != "$fp_short" ]'
prompt_as lead lead-worker yes "$fp_short"
check "  and the old one answers nothing" eval '[ "$status" -eq 3 ] && [ ! -s "$work/hook.again.rc" ]'
id_again=$(jq -r .id "$req_again")
put_offer "$requests/$id_again.decision.0a0a" "allow $fp_short 0a0a"
sleep 2
check "a decision whose fingerprint isn't its request's is refused by the hook itself" eval '[ ! -s "$work/hook.again.rc" ] && [ "$(cat "$requests/$id_again.receipt.0a0a")" = refused ]'
rm -f "$requests/$id_again.receipt.0a0a"
prompt_as lead lead-worker yes "$(sha "$req_again")"
check "  and the right one still answers it" eval '[ "$status" -eq 0 ] && hook_done again && allowed again'

# A sub-agent's request reaches the worker's hook the same way, and is answered the same way.
ask lead-worker sub '{"command":"touch from-sub-agent"}' agent-a1
req_sub=$(request_for "touch from-sub-agent")
prompt_as lead lead-worker
check "a sub-agent's request names the sub-agent" eval 'contains "its sub-agent general-purpose (agent-a1)" && contains "touch from-sub-agent"'
prompt_as lead lead-worker yes "$(sha "$req_sub")"
check "REQUIRED: a sub-agent's request is answered yes" eval '[ "$status" -eq 0 ] && hook_done sub && allowed sub'

# The user answers in the tab first: the hook gives up, and a late answer applies to nothing.
ask lead-worker tab '{"command":"touch answered-in-tab"}'
req_tab=$(request_for "touch answered-in-tab")
fp_tab=$(sha "$req_tab")
id_tab=$(jq -r .id "$req_tab")
sleep 1.5
blocked lead-worker idle
check "a request answered in the session's tab ends its hook at once, with no decision" ends_soon tab
prompt_as lead lead-worker yes "$fp_tab"
check "  and an answer after that answers nothing" eval '[ "$status" -eq 3 ]'
blocked lead-worker
ask lead-worker next '{"command":"touch the-next-one"}'
req_next=$(request_for "touch the-next-one")
put_offer "$requests/$id_tab.decision.0b0b" "allow $fp_tab 0b0b"
sleep 2
check "  nor does a late decision ever reach a later request" eval '[ ! -s "$work/hook.next.rc" ] && [ -f "$req_next" ]'
rm -f "$requests/$id_tab.decision.0b0b"
# A decision the hook takes after the tab answered is late: it is reported, not applied.
id_next=$(jq -r .id "$req_next")
sleep 1.5
# The hook is held while both land, so it finds the answer and the tab's at the same look.
hook_next=$(jq -r .hookPid "$req_next")
kill -STOP "$hook_next"
put_offer "$requests/$id_next.decision.0c0c" "allow $(sha "$req_next") 0c0c"
blocked lead-worker idle
kill -CONT "$hook_next"
check "  and a decision the hook takes once the tab has answered is reported late, never applied" \
  eval 'no_decision next && [ "$(cat "$requests/$id_next.receipt.0c0c" 2>/dev/null)" = late ]'
rm -f "$requests/$id_next.receipt.0c0c"
blocked lead-worker

# Two answers at once: exactly one reaches the hook, and the one that reports success is the one it applied.
ask lead-worker race '{"command":"touch raced"}'
req_race=$(request_for "touch raced")
fp_race=$(sha "$req_race")
for a in yes no; do
  send lead "(env CLAUDE_PID=$pid_lead CLAUDE_CODE_SESSION_ID=lead-1 $(printf '%q' "$scripts/prompt.sh") lead-worker $a $fp_race > $(printf '%q' "$work/race.$a.out") 2>&1; echo \$? > $(printf '%q' "$work/race.$a.rc")) &"
done
for _ in $(seq 1 200); do [ -s "$work/race.yes.rc" ] && [ -s "$work/race.no.rc" ] && break; sleep 0.1; done
hook_done race || true
won=""
if [ "$(cat "$work/race.yes.rc")" = 0 ]; then won=yes; fi
if [ "$(cat "$work/race.no.rc")" = 0 ]; then won="$won${won:+,}no"; fi
check "two answers at once: exactly one succeeds" eval '[ "$won" = yes ] || [ "$won" = no ]'
check "  and it is the one the hook applied" eval '{ [ "$won" = yes ] && allowed race; } || { [ "$won" = no ] && denied race; }'

# Only a published offer reaches the hook: never one still being written, nor one being withdrawn.
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
claim_lead=$(cd "$repo" && . "$scripts/session-lib.sh" && holder_record "$(project_root "$repo")")
ask lead-worker pub '{"command":"touch only-published"}'
req_pub=$(request_for "touch only-published")
id_pub=$(jq -r .id "$req_pub")
offer "$req_pub" allow 0a1b "$claim_lead" .withdrawn
offer "$req_pub" allow 0a1c "$claim_lead" .tmp
sleep 3
check "an offer still being written, or being withdrawn, never reaches the hook" \
  eval '[ ! -s "$work/hook.pub.rc" ] && [ -f "$requests/$id_pub.decision.0a1b.withdrawn" ] && [ -f "$requests/$id_pub.decision.0a1c.tmp" ]'
rm -f "$requests/$id_pub".decision.*
prompt_as lead lead-worker yes "$(sha "$req_pub")"
check "  while a published one does" eval '[ "$status" -eq 0 ] && hook_done pub && allowed pub'

# The tab answers while the hook waits for the repository lock to take an answer: it is reported late, never applied.
ask lead-worker locked '{"command":"touch behind-the-lock"}'
req_locked=$(request_for "touch behind-the-lock")
id_locked=$(jq -r .id "$req_locked")
sleep 1.5
# The lock is held until the hook has taken the answer and the tab has answered, in that order.
rm -f "$work/lock-held" "$work/lock-release"
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
(cd "$repo" && . "$scripts/session-lib.sh" && take_repository_lock "$(project_root "$repo")" && : > "$work/lock-held" &&
  for _ in $(seq 1 300); do [ -e "$work/lock-release" ] && break; sleep 0.1; done) &
locker=$!
for _ in $(seq 1 100); do [ -e "$work/lock-held" ] && break; sleep 0.1; done
offer "$req_locked" allow 0a2d "$claim_lead"
# The tab answers only once the hook is waiting for the lock: its flock, or on BSD its sleep between two tries, is running.
# Seen once is enough: a second look can fall between two sleeps.
hook_locked=$(jq -r .hookPid "$req_locked")
lock_wait=""
for _ in $(seq 1 250); do
  if pgrep -P "$hook_locked" -f 'flock -w|sleep 0.2' >/dev/null 2>&1; then lock_wait=seen; break; fi
  sleep 0.1
done
check "fixture: the hook waits for the repository lock" [ "$lock_wait" = seen ]
blocked lead-worker idle
sleep 1
: > "$work/lock-release"
wait "$locker" || true
check "an answer the hook takes while the tab answers, as it waits for the lock, is reported late, never applied" \
  eval 'no_decision locked && [ "$(cat "$requests/$id_locked.receipt.0a2d" 2>/dev/null)" = late ]'
rm -f "$requests/$id_locked.receipt.0a2d"
blocked lead-worker

# The hook ends when it can't get the lock, and its note says so. Without flock, the lock's own cleanup replaces the
# hook's, which then leaves no note.
if command -v flock >/dev/null; then
  ask lead-worker nolock '{"command":"touch lock-never-free"}'
  req_nolock=$(request_for "touch lock-never-free")
  rm -f "$work/lock-held" "$work/lock-release"
  # shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
  (cd "$repo" && . "$scripts/session-lib.sh" && take_repository_lock "$(project_root "$repo")" && : > "$work/lock-held" &&
    for _ in $(seq 1 300); do [ -e "$work/lock-release" ] && break; sleep 0.1; done) &
  locker=$!
  for _ in $(seq 1 100); do [ -e "$work/lock-held" ] && break; sleep 0.1; done
  offer "$req_nolock" allow 0a3e "$claim_lead"
  hook_done nolock || true
  : > "$work/lock-release"
  wait "$locker" || true
  prompt_as lead lead-worker
  check "a hook that could not get the lock leaves its prompt to the tab, and prompt.sh says so" \
    eval '[ "$status" -eq 3 ] && contains "last gave up waiting at " && contains "ended before it could hand an answer over"'
fi

# An offer that is a link is never taken, whatever it points at.
ask lead-worker link '{"command":"touch through-a-link"}'
req_link=$(request_for "touch through-a-link")
offer_text "$req_link" allow 0d1e "$claim_lead" > "$work/elsewhere.offer"
ln -s "$work/elsewhere.offer" "$requests/$(jq -r .id "$req_link").decision.0d1e"
sleep 2.5
check "an offer that is a link to a valid answer is never taken" \
  eval '[ ! -s "$work/hook.link.rc" ] && [ -L "$requests/$(jq -r .id "$req_link").decision.0d1e" ]'
rm -f "$requests/$(jq -r .id "$req_link").decision.0d1e"
prompt_as lead lead-worker yes "$(sha "$req_link")"
check "  while the same answer, offered as a file, is" eval '[ "$status" -eq 0 ] && hook_done link && allowed link'

# A claim replaced at the same path, as a take-over does, drops an answer offered under the one before.
ask lead-worker cid '{"command":"touch same-path-new-claim"}'
req_cid=$(request_for "touch same-path-new-claim")
line=$(offer_text "$req_cid" allow 0c1d "$claim_lead")
cp "$claim_lead" "$work/lead-claim.bak"
jq -c '.claimId = "a-later-claim"' "$work/lead-claim.bak" > "$claim_lead"
put_offer "$requests/$(jq -r .id "$req_cid").decision.0c1d" "$line"
sleep 2.5
check "an answer offered under a claim since replaced at the same path is dropped" \
  eval 'receipt_is "$req_cid" 0c1d notyours && [ ! -s "$work/hook.cid.rc" ]'
cp "$work/lead-claim.bak" "$claim_lead"
prompt_as lead lead-worker no "$(sha "$req_cid")"
check "  while one under the claim as it stands is handed over" eval '[ "$status" -eq 0 ] && hook_done cid && denied cid'

# The main conversation's prompt answered in the tab between two looks: the status moved on, never showing the block.
blocked lead-worker idle
ask lead-worker moved '{"command":"touch answered-between-looks"}'
request_for "touch answered-between-looks" >/dev/null
blocked lead-worker idle
check "a main-conversation request whose session's status moved on, never showing the block, ends with no decision" \
  ends_soon moved
ask lead-worker subwait '{"command":"touch sub-still-waits"}' agent-b2
req_subwait=$(request_for "touch sub-still-waits")
blocked lead-worker idle
sleep 2
check "  while a sub-agent's request, which the status can't show, waits on" eval '[ ! -s "$work/hook.subwait.rc" ]'
prompt_as lead lead-worker no "$(sha "$req_subwait")"
check "    and is answered" eval '[ "$status" -eq 0 ] && hook_done subwait && denied subwait'
blocked lead-worker

# The next prompt comes up before the hook looks again: the session is still blocked, but on a later block.
ask lead-worker overtaken '{"command":"touch answered-then-the-next-came"}'
req_overtaken=$(request_for "touch answered-then-the-next-came")
sleep 1.5
hook_overtaken=$(jq -r .hookPid "$req_overtaken")
kill -STOP "$hook_overtaken"
lw_reg="$CLAUDE_CONFIG_DIR/sessions/$(pid_of lead-worker).json"
jq -c '.statusUpdatedAt += 1000' "$lw_reg" > "$lw_reg.tmp" && mv "$lw_reg.tmp" "$lw_reg"
kill -CONT "$hook_overtaken"
check "a request answered in the tab ends its hook even when the next prompt is already up" ends_soon overtaken

# The same before the hook's first look, which a slow fingerprint delays here.
blocked lead-worker
mkdir -p "$work/late-bin"
for tool in sha256sum shasum; do
  if command -v "$tool" >/dev/null; then printf '#!/usr/bin/env bash\nsleep 3\nexec %q "$@"\n' "$(command -v "$tool")" > "$work/late-bin/$tool"; fi
done
chmod +x "$work"/late-bin/*
relay_path="$work/late-bin:$PATH" ask lead-worker early '{"command":"touch answered-before-the-first-look"}'
request_for "touch answered-before-the-first-look" >/dev/null
jq -c '.statusUpdatedAt += 1000' "$lw_reg" > "$lw_reg.tmp" && mv "$lw_reg.tmp" "$lw_reg"
check "  or came up before the hook's first look" eval 'sleep 3; ends_soon early'

# A registry file caught while it is being written reads empty, which says nothing about the prompt.
blocked lead-worker
ask lead-worker halfread '{"command":"touch behind-an-empty-read"}'
req_halfread=$(request_for "touch behind-an-empty-read")
sleep 1.5
cp "$lw_reg" "$lw_reg.kept"
: > "$lw_reg"
sleep 2.5
mv "$lw_reg.kept" "$lw_reg"
check "an empty read of the registry does not end the wait" eval '[ -e "$req_halfread" ] && [ ! -s "$work/hook.halfread.rc" ]'
prompt_as lead lead-worker no "$(sha "$req_halfread")"
hook_done halfread || true

# The hook's first read of the registry is the empty one: what the next look reads is no change.
jq -c '.status = "busy" | .waitingFor = null' "$lw_reg" > "$lw_reg.tmp" && mv "$lw_reg.tmp" "$lw_reg"
mkdir -p "$work/empty-bin"
printf '#!/usr/bin/env bash\ncase "$*" in *statusUpdatedAt*) if mkdir %q 2>/dev/null; then exit 0; fi ;; esac\nexec %q "$@"\n' \
  "$work/first-read" "$(command -v jq)" > "$work/empty-bin/jq"
chmod +x "$work/empty-bin/jq"
relay_path="$work/empty-bin:$PATH" ask lead-worker firstread '{"command":"touch after-an-empty-first-read"}'
req_firstread=$(request_for "touch after-an-empty-first-read") || req_firstread=""
sleep 2.5
check "an empty first read of the registry does not end the wait at the next look" \
  eval '[ -d "$work/first-read" ] && [ -e "$req_firstread" ] && [ ! -s "$work/hook.firstread.rc" ]'
blocked lead-worker
sleep 1.5
prompt_as lead lead-worker yes "$(sha "$req_firstread")"
check "  and the request still takes an answer" eval '[ "$status" -eq 0 ] && hook_done firstread && allowed firstread'

# A background sub-agent's prompt never shows as a block, and stays out of the tab until its hook ends: a short wait.
blocked lead-worker idle
short_wait=3 ask lead-worker background '{"command":"touch from-the-background"}' agent-b3
check "a sub-agent's request whose session never shows the block waits the short wait only" \
  eval 'request_for "touch from-the-background" >/dev/null && no_decision background'
blocked lead-worker

# A request the tab has just answered can still be there when the next one arrives: the next one keeps its long wait.
ask lead-worker leaving '{"command":"touch just-answered"}'
request_for "touch just-answered" >/dev/null
short_wait=4 ask lead-worker arriving '{"command":"touch arrived-just-after"}'
req_arriving=$(request_for "touch arrived-just-after")
sleep 3
kill "$(jq -r .hookPid "$(request_for "touch just-answered")")"
sleep 15
check "a request that overlapped for a moment with one already answered outlasts the short wait" eval '[ -e "$req_arriving" ]'
prompt_as lead lead-worker no "$(sha "$req_arriving")"
hook_done arriving || true

# With a second request waiting, the registry can't tell which of the two the tab answered: both wait the short wait.
short_wait=4 ask lead-worker first '{"command":"touch one-of-two"}'
request_for "touch one-of-two" >/dev/null
sleep 6
check "a request alone in a session that shows the block outlasts the short wait" eval '[ ! -s "$work/hook.first.rc" ]'
short_wait=4 ask lead-worker second '{"command":"touch two-of-two"}'
check "  and once a second one waits beside it, both end after the short wait" \
  eval 'request_for "touch two-of-two" >/dev/null && no_decision first && no_decision second'

# An answer is taken only while there is time to decide ownership before the wait ends; too late, it is withdrawn.
relay_wait=20 take_margin=30 ask lead-worker short-wait '{"command":"touch too-late-to-take"}'
req_short=$(request_for "touch too-late-to-take")
prompt_as lead lead-worker yes "$(sha "$req_short")"
check "an answer that arrives too near the end of the wait is withdrawn, never handed over" \
  eval '[ "$status" -eq 3 ] && contains "did not take the answer in time" && no_decision short-wait'

# The last reads before a decision goes out can be slow: when they outlast the wait, nothing goes out. A jq that stalls
# on claim_stands' read stands in for a slow disk.
mkdir -p "$work/slow-bin"
printf '%s\n' '#!/usr/bin/env bash' 'case "$*" in *'"'"'$c[0] as $c'"'"'*) sleep 30 ;; esac' "exec $(printf '%q' "$(command -v jq)") \"\$@\"" \
  > "$work/slow-bin/jq"
chmod +x "$work/slow-bin/jq"
relay_path="$work/slow-bin:$PATH" relay_wait=30 take_margin=3 ask lead-worker slow '{"command":"touch decided-too-late"}'
req_slow=$(request_for "touch decided-too-late")
# shellcheck disable=SC2034 # read by the check's eval
id_slow=$(jq -r .id "$req_slow")
offer "$req_slow" allow 0f2a "$claim_lead"
for _ in $(seq 1 1200); do [ -s "$work/hook.slow.rc" ] && break; sleep 0.1; done
check "an answer whose last checks outlast the wait goes out as no decision, reported expired" \
  eval 'no_decision slow && [ "$(cat "$requests/$id_slow.receipt.0f2a" 2>/dev/null)" = expired ] || {
    echo "  hook said [$(hook_says slow)], exit $(cat "$work/hook.slow.rc" 2>/dev/null), receipt [$(cat "$requests/$id_slow".receipt.* 2>/dev/null)], files [$(ls "$requests" | grep "$id_slow" | tr "\n" " ")]"
    false
  }'

# Waiting runs out: no decision, so the session's own prompt stands.
relay_wait=2 ask lead-worker wait '{"command":"touch nobody-answers"}'
# shellcheck disable=SC2034 # read by the check's eval
req_wait=$(request_for "touch nobody-answers")
check "a request nobody answers in time gets no decision" no_decision wait
check "  and its request is gone" eval '[ ! -e "$req_wait" ]'
prompt_as lead lead-worker
check "  and prompt.sh says when and why its hook last gave up waiting" \
  eval '[ "$status" -eq 3 ] && contains "open its tab" && contains "last gave up waiting at 2" && contains "too old"'

# Who may answer.
ask side-worker sw '{"command":"touch side-work"}'
req_sw=$(request_for "touch side-work")
fp_sw=$(sha "$req_sw")
prompt_as lead side-worker
check "the repository's Anderton reads a project Anderton's worker's request" eval '[ "$status" -eq 0 ] && contains "touch side-work"'
check "  with no fingerprint: that worker is not its to answer" eval 'contains "can read these requests but not answer them" && ! contains "Fingerprint:"'
prompt_as lead side-worker yes "$fp_sw"
check "  and its yes is refused" eval '[ "$status" -eq 3 ] && contains "does not answer for side-worker" && [ ! -s "$work/hook.sw.rc" ]'

# The project's Anderton restarts: its registry entry changes under the same live process. It still holds its worker.
side_reg="$CLAUDE_CONFIG_DIR/sessions/$pid_side.json"
cp "$side_reg" "$work/side.bak"
jq -c '.startedAt += 7000' "$work/side.bak" > "$side_reg"
prompt_as lead side-worker yes "$fp_sw"
check "while its Anderton restarts in place, the repository's Anderton still may not answer its worker" \
  eval '[ "$status" -eq 3 ] && [ ! -s "$work/hook.sw.rc" ]'
relay_wait=3 ask side-worker swr '{"command":"touch during-restart"}'
check "  while the worker's hook hands its request to that Anderton, which still holds the role" \
  eval 'request_for "touch during-restart" >/dev/null && hook_done swr && [ -z "$(hook_says swr)" ]'
sw_record="$CLAUDE_CONFIG_DIR/anderton/workers/side-worker.json"
cp "$sw_record" "$work/sw.bak"
jq -c 'del(.spawnerScope)' "$work/sw.bak" > "$sw_record"
prompt_as lead side-worker yes "$fp_sw"
check "  nor when the worker's record names its Anderton the older way, by name and session" \
  eval '[ "$status" -eq 3 ] && [ ! -s "$work/hook.sw.rc" ]'
host twin "$repo" twin-1
pid_twin=$last_pid
run_in twin env CLAUDE_PID="$pid_twin" CLAUDE_CODE_SESSION_ID=twin-1 "$scripts/claim.sh" --project twin
check "fixture: another project's Anderton claims" eval '[ "$status" -eq 0 ]'
twin_reg="$CLAUDE_CONFIG_DIR/sessions/$pid_twin.json"
jq -c --arg n "$(jq -r .spawner "$work/sw.bak")" '.name = $n' "$twin_reg" > "$twin_reg.tmp" && mv "$twin_reg.tmp" "$twin_reg"
prompt_as twin side-worker yes "$fp_sw"
check "  nor another project's Anderton whose session shares the restarting one's name" \
  eval '[ "$status" -eq 3 ] && contains "does not answer for side-worker" && [ ! -s "$work/hook.sw.rc" ]'
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
twin_claim=$(cd "$repo" && . "$scripts/session-lib.sh" && holder_record "$(project_root "$repo")" twin)
kill "$pid_twin"
rm -f "$twin_reg" "$twin_claim"
cp "$work/sw.bak" "$sw_record"
blocked side
ask side sideown '{"command":"touch the-anderton-itself"}'
sleep 1
check "  nor does a restarting Anderton's own session hand its prompt over" eval 'hook_done sideown && [ -z "$(hook_says sideown)" ] && ! request_for "touch the-anderton-itself" >/dev/null 2>&1'
out=$(cd "$repo" && env CLAUDE_PID="$pid_lead" "$scripts/waiting.sh" --blocked 2>&1 || true)
check "  nor does the repository's watch hear of it" eval '! contains "=== side "'
cp "$work/side.bak" "$side_reg"
jq -c '.status = "idle" | .waitingFor = null' "$side_reg" > "$side_reg.tmp" && mv "$side_reg.tmp" "$side_reg"
ask side-worker sw2 '{"command":"touch side-work-2"}'
req_sw2=$(request_for "touch side-work-2")
prompt_as side side-worker yes "$(sha "$req_sw2")"
check "the project's Anderton answers its own worker" eval '[ "$status" -eq 0 ] && hook_done sw2 && allowed sw2'

# An answer stands only under the claim it was given under: its Anderton restarting in place, or rebinding after, drops it.
ask side-worker swb '{"command":"touch bound-to-the-claim"}'
req_swb=$(request_for "touch bound-to-the-claim")
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
side_claim=$(cd "$repo" && . "$scripts/session-lib.sh" && holder_record "$(project_root "$repo")" side)
cp "$side_claim" "$work/side-claim.bak"
cp "$side_reg" "$work/side-reg.bak"
line_a=$(offer_text "$req_swb" allow 0b1a "$side_claim")
line_b=$(offer_text "$req_swb" allow 0b1b "$side_claim")
jq -c '.startedAt += 7000' "$work/side-reg.bak" > "$side_reg"
put_offer "$requests/$(jq -r .id "$req_swb").decision.0b1a" "$line_a"
sleep 2.5
check "an answer offered before its Anderton restarted in place is dropped" \
  eval 'receipt_is "$req_swb" 0b1a notyours && [ ! -s "$work/hook.swb.rc" ]'
jq -c --argjson at "$(jq -r .startedAt "$side_reg")" '.startedAt = $at' "$work/side-claim.bak" > "$side_claim"
put_offer "$requests/$(jq -r .id "$req_swb").decision.0b1b" "$line_b"
sleep 2.5
check "  and so is one offered before its claim rebound" eval 'receipt_is "$req_swb" 0b1b notyours && [ ! -s "$work/hook.swb.rc" ]'
prompt_as side side-worker yes "$(sha "$req_swb")"
check "  while an answer under the rebound claim is handed over" eval '[ "$status" -eq 0 ] && hook_done swb && allowed swb'
cp "$work/side-claim.bak" "$side_claim"
cp "$work/side-reg.bak" "$side_reg"

# Claude Code's in-place update execs the Anderton's process: the same pid, session and procStart, a new startedAt. It
# still answers its worker, and its first answer records the new start time in its claim.
if [ -r "/proc/$pid_side/stat" ]; then side_proc=$(cut -d' ' -f22 "/proc/$pid_side/stat")
else side_proc=$(LC_ALL=C TZ=UTC ps -o lstart= -p "$pid_side" | sed 's/^ *//; s/ *$//'); fi
jq -c --arg ps "$side_proc" '.startedAt += 172800000 | .procStart = $ps' "$work/side-reg.bak" > "$side_reg"
ask side-worker swx '{"command":"touch after-the-exec"}'
req_swx=$(request_for "touch after-the-exec")
prompt_as side side-worker yes "$(sha "$req_swx")"
check "an Anderton exec'd in place answers its worker's request" eval '[ "$status" -eq 0 ] && hook_done swx && allowed swx'
check "  and its claim records its new start time" [ "$(jq -r .startedAt "$side_claim")" = "$(jq -r .startedAt "$side_reg")" ]
cp "$work/side-claim.bak" "$side_claim"
cp "$work/side-reg.bak" "$side_reg"

# Releasing an adopted session moves who answers for it, so it waits for the lock the hook decides ownership under.
host rel "$repo" rel-1
run_in lead env CLAUDE_PID="$pid_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/adopt.sh" rel
check "fixture: the repository's Anderton adopts a session" eval '[ "$status" -eq 0 ]'
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
(cd "$repo" && . "$scripts/session-lib.sh" && take_repository_lock "$(project_root "$repo")" && sleep 3) &
locker=$!
sleep 0.5
send lead "(env CLAUDE_PID=$pid_lead CLAUDE_CODE_SESSION_ID=lead-1 $(printf '%q' "$scripts/retire.sh") rel > $(printf '%q' "$work/rel.out") 2>&1; echo \$? > $(printf '%q' "$work/rel.rc")) &"
sleep 1.5
check "releasing an adopted session waits for the repository lock" \
  eval '[ ! -s "$work/rel.rc" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/rel.json" ]'
wait "$locker" || true
for _ in $(seq 1 150); do [ -s "$work/rel.rc" ] && break; sleep 0.1; done
check "  and releases it once the lock is free" \
  eval '[ "$(cat "$work/rel.rc")" = 0 ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/rel.json" ]'
# A release still waiting for the lock when another release and a new adoption land never removes the new adoption.
run_in lead env CLAUDE_PID="$pid_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/adopt.sh" rel
check "fixture: the session is adopted again" eval '[ "$status" -eq 0 ]'
rel_record="$CLAUDE_CONFIG_DIR/anderton/workers/rel.json"
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
(cd "$repo" && . "$scripts/session-lib.sh" && take_repository_lock "$(project_root "$repo")" && sleep 3) &
locker=$!
sleep 0.5
rm -f "$work/rel.rc"
send lead "(env CLAUDE_PID=$pid_lead CLAUDE_CODE_SESSION_ID=lead-1 $(printf '%q' "$scripts/retire.sh") rel > $(printf '%q' "$work/rel.out") 2>&1; echo \$? > $(printf '%q' "$work/rel.rc")) &"
sleep 1
jq -c '.adoptedAt = "2099-01-01T00:00:00Z" | .spawner = "a-later-adopter"' "$rel_record" > "$rel_record.tmp"
mv "$rel_record.tmp" "$rel_record"
cp "$rel_record" "$work/rel-newer.json"
wait "$locker" || true
for _ in $(seq 1 150); do [ -s "$work/rel.rc" ] && break; sleep 0.1; done
check "a release queued behind the lock never removes an adoption made while it waited" \
  eval '[ "$(cat "$work/rel.rc")" = 1 ] && grep -q "changed while this retirement waited" "$work/rel.out" && cmp -s "$rel_record" "$work/rel-newer.json"'
rm -f "$rel_record"

# A session never answers its own request, whatever identity its environment claims.
ask lead-worker self '{"command":"touch self-approved"}'
req_self=$(request_for "touch self-approved")
run_in lead-worker env CLAUDE_PID="$pid_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/prompt.sh" lead-worker yes "$(sha "$req_self")"
check "REQUIRED: a worker presenting its Anderton's identity can't answer its own request" \
  eval '[ "$status" -eq 3 ] && [ ! -s "$work/hook.self.rc" ] && [ -f "$req_self" ]'
send lead-worker "(env CLAUDE_PID=$pid_lead CLAUDE_CODE_SESSION_ID=lead-1 $(printf '%q' "$scripts/prompt.sh") lead-worker yes $(sha "$req_self") > $(printf '%q' "$work/sub.out") 2>&1; echo \$? > $(printf '%q' "$work/sub.rc"))"
for _ in $(seq 1 100); do [ -s "$work/sub.rc" ] && break; sleep 0.1; done
check "  nor can a process its sub-agent runs" eval '[ "$(cat "$work/sub.rc")" = 3 ] && [ ! -s "$work/hook.self.rc" ]'
run_in loose env CLAUDE_PID="$pid_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/prompt.sh" lead-worker yes "$(sha "$req_self")"
check "  and a session holding no role can't answer by naming the Anderton's pid" eval '[ "$status" -eq 3 ] && [ ! -s "$work/hook.self.rc" ]'
check "  even one whose environment names no session at all" eval 'out=$(env CLAUDE_PID="$pid_lead" "$scripts/prompt.sh" lead-worker yes "$(sha "$req_self")" 2>&1); [ $? -eq 3 ] && [ ! -s "$work/hook.self.rc" ]'
prompt_as lead lead-worker no "$(sha "$req_self")"
hook_done self || true

# A session nobody started: only the repository's Anderton answers it, and never across repositories.
blocked loose
ask loose loose '{"command":"touch loose-work"}'
req_loose=$(request_for "touch loose-work")
prompt_as side loose yes "$(sha "$req_loose")"
check "a project's Anderton may not answer a session nobody started" eval '[ "$status" -eq 3 ] && [ ! -s "$work/hook.loose.rc" ]'
prompt_as far-lead loose yes "$(sha "$req_loose")"
check "  nor may another repository's Anderton" eval '[ "$status" -eq 3 ] && contains "another project" && [ ! -s "$work/hook.loose.rc" ]'
# A fingerprint is bound to its session: another session's, given under this one's name, answers neither.
ask lead-worker bound '{"command":"touch bound-to-its-session"}'
req_bound=$(request_for "touch bound-to-its-session")
prompt_as lead lead-worker yes "$(sha "$req_loose")"
check "another session's fingerprint, given under a session's name, answers nothing" \
  eval '[ "$status" -eq 3 ] && contains "has that fingerprint" && [ ! -s "$work/hook.loose.rc" ] && [ ! -s "$work/hook.bound.rc" ]'
prompt_as lead lead-worker no "$(sha "$req_bound")"
check "  while each session's own fingerprint answers it" eval '[ "$status" -eq 0 ] && hook_done bound && denied bound'
prompt_as lead loose yes "$(sha "$req_loose")"
check "  while the repository's Anderton may" eval '[ "$status" -eq 0 ] && hook_done loose && allowed loose'
# An adoption between the answer and the hook taking it wins: the hook decides who answers again when it takes it.
ask loose adopted '{"command":"touch adopted-meanwhile"}'
req_adopted=$(request_for "touch adopted-meanwhile")
run_in side env CLAUDE_PID="$pid_side" CLAUDE_CODE_SESSION_ID=side-1 "$scripts/adopt.sh" loose
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
lead_claim=$(cd "$repo" && . "$scripts/session-lib.sh" && holder_record "$(project_root "$repo")")
offer "$req_adopted" allow 0e0e "$lead_claim"
sleep 3
check "an answer offered before a project's Anderton adopted the session is refused when the hook takes it" \
  eval '[ "$(cat "$requests/$(jq -r .id "$req_adopted").receipt.0e0e" 2>/dev/null)" = notyours ] && [ ! -s "$work/hook.adopted.rc" ]'
prompt_as side loose no "$(sha "$req_adopted")"
check "  and the adopting Anderton answers it" eval '[ "$status" -eq 0 ] && hook_done adopted && denied adopted'
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/loose.json"
# Two live sessions with one name: prompt.sh can't tell them apart, so neither hook hands anything over.
host dup "$repo" dup-1
host dup-twin "$repo" dup-2
dup_reg="$CLAUDE_CONFIG_DIR/sessions/$last_pid.json"
jq -c '.name = "dup"' "$dup_reg" > "$dup_reg.tmp" && mv "$dup_reg.tmp" "$dup_reg"
ask_sid=dup-1 ask dup dup '{"command":"touch dup-name"}'
check "a session sharing its name with another live session hands nothing over" \
  eval 'ends_soon dup && ! request_for "touch dup-name" >/dev/null 2>&1'
jq -c '.name = "dup-twin"' "$dup_reg" > "$dup_reg.tmp" && mv "$dup_reg.tmp" "$dup_reg"
ask_sid=dup-1 ask dup dup2 '{"command":"touch dup-name-2"}'
req_dup2=$(request_for "touch dup-name-2") || req_dup2=""
check "  and hands it over once its name is its own" [ -n "$req_dup2" ]
prompt_as lead dup no "$(sha "$req_dup2")"
hook_done dup2 || true
# A session with no name can't be found by prompt.sh, so its hook hands nothing over.
host unnamed "$repo" unnamed-1
un_reg="$CLAUDE_CONFIG_DIR/sessions/$last_pid.json"
ask unnamed unnamed '{"command":"touch unnamed"}'
jq -c '.name = null' "$un_reg" > "$un_reg.tmp" && mv "$un_reg.tmp" "$un_reg"
sleep 0.1
ask_sid=unnamed-1 ask unnamed unnamed2 '{"command":"touch unnamed-2"}'
check "a session with no name hands nothing over" eval 'ends_soon unnamed2 && ! request_for "touch unnamed-2" >/dev/null 2>&1'
jq -c '.name = "unnamed"' "$un_reg" > "$un_reg.tmp" && mv "$un_reg.tmp" "$un_reg"
prompt_as lead unnamed no "$(sha "$(request_for "touch unnamed")")"
hook_done unnamed || true
ask lead own '{"command":"touch the-lead-itself"}'
check "an Anderton's own session hands no prompt over" eval 'hook_done own && [ -z "$(hook_says own)" ] && ! request_for "touch the-lead-itself" >/dev/null 2>&1'
ask far far '{"command":"touch far-work"}'
req_far=$(request_for "touch far-work")
prompt_as lead far yes "$(sha "$req_far")"
check "a session in another repository is never this Anderton's to answer" eval '[ "$status" -eq 3 ] && [ ! -s "$work/hook.far.rc" ]'
run_in lead env GIT_DIR="$repo/.git" "$scripts/prompt.sh" far yes "$(sha "$req_far")"
check "  even with GIT_DIR naming this repository" eval '[ "$status" -eq 3 ] && [ ! -s "$work/hook.far.rc" ]'
prompt_as far-lead far no "$(sha "$req_far")"
hook_done far || true

# A session with no Anderton in its repository hands nothing over.
solo="$work/solo"
git init -q "$solo"
host solo "$solo" solo-1
ask solo solo '{"command":"touch solo"}'
check "a session no Anderton answers for gets no decision, at once, and hands nothing over" \
  eval 'ends_soon solo && [ "$(cat "$work/hook.solo.rc")" = 0 ] && ! request_for "touch solo" >/dev/null 2>&1'
# A repository with only a project's Anderton: a session nobody started has no one to answer it.
proj="$work/proj"
git init -q "$proj"
host proj-lead "$proj" proj-lead-1
run_in proj-lead env CLAUDE_PID="$last_pid" CLAUDE_CODE_SESSION_ID=proj-lead-1 "$scripts/claim.sh" --project only
host proj-tab "$proj" proj-tab-1
ask proj-tab projtab '{"command":"touch nobody-owns-this"}'
check "a session nobody started, where the repository has no Anderton, hands nothing over" \
  eval 'ends_soon projtab && ! request_for "touch nobody-owns-this" >/dev/null 2>&1'

# A tool input larger than any one argument may be still reaches the Anderton whole.
big=$(head -c 200000 /dev/zero | tr '\0' x)
printf '{"file_path":"big.txt","command":"write big.txt","content":"%s"}' "$big" > "$work/big.json"
ask lead-worker big "$(cat "$work/big.json")"
req_big=$(request_for "write big.txt")
check "a 200 KB tool input is recorded whole" eval '[ -n "$req_big" ] && [ "$(jq -r ".toolInput.content | length" "$req_big")" = 200000 ]'
prompt_as lead lead-worker no "$(sha "$req_big")"
check "  and answered" eval '[ "$status" -eq 0 ] && hook_done big && denied big'

# What a hook that ended without cleaning up left behind goes the next time requests are read.
jq -nc '{id: "deadbeef", sessionId: "gone-1", pid: 1, root: "/nowhere", hookPid: 1, hookStart: "0", createdAt: "2000-01-01T00:00:00Z"}' > "$requests/deadbeef.json"
echo applied > "$requests/feedface.receipt.0d0d"
touch -t 200001010000 "$requests/feedface.receipt.0d0d"
prompt_as lead lead-worker
check "a request whose hook is gone, and an old receipt with no request, are removed" \
  eval '[ ! -e "$requests/deadbeef.json" ] && [ ! -e "$requests/feedface.receipt.0d0d" ]'

# A sub-agent's request can wait while its session reads busy: the watch hears of it all the same.
jq -c '.status = "busy" | .waitingFor = null' "$lw_reg" > "$lw_reg.tmp" && mv "$lw_reg.tmp" "$lw_reg"
ask lead-worker busysub '{"command":"touch busy-sub"}' agent-b2
req_busysub=$(request_for "touch busy-sub")
out=$(cd "$repo" && env CLAUDE_PID="$pid_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/waiting.sh" --blocked 2>&1 || true)
check "the watch hears of a sub-agent's request while its session reads busy" \
  contains "=== lead-worker  $repo  (permission request $(jq -r '.id[0:8]' "$req_busysub") from its sub-agent general-purpose"
out=$(cd "$repo" && env CLAUDE_PID="$pid_side" CLAUDE_CODE_SESSION_ID=side-1 "$scripts/waiting.sh" --blocked 2>&1 || true)
check "  and only the Anderton that answers for it does" eval '! contains "permission request"'
prompt_as lead lead-worker no "$(sha "$req_busysub")"
hook_done busysub || true

# A Codex Anderton's Claude worker: Codex threads can't be told apart by the process tree, so its hook hands nothing over
# and prompt.sh refuses a caller under no Claude Code session; the user answers in the worker's tab. The Codex daemon is a
# stub that reports the claim's thread live, as coordinator.test.sh's does.
cx_scripts="$work/cx-scripts"
cp -R "$scripts" "$cx_scripts"
printf '%s\n' '#!/usr/bin/env bash' 'case $1 in claim-state) echo live ;; *) exit 1 ;; esac' > "$cx_scripts/codex-worker.py"
chmod +x "$cx_scripts/codex-worker.py"
codex_root="$work/codex-repo"
git init -q "$codex_root"
claim_file="$CLAUDE_CONFIG_DIR/anderton/$(printf '%s' "$codex_root" | git hash-object --stdin).json"
jq -nc --arg root "$codex_root" --arg home "$CODEX_HOME" '{provider: "codex", root: $root, scope: null, dir: $root, codexHome: $home,
  sessionId: "codex-thread-1", name: "codex-lead"}' > "$claim_file"
host cx-worker "$codex_root" cxw-1
pid_cx_worker=$last_pid
jq -nc --arg root "$codex_root" --argjson pid "$pid_cx_worker" --arg at "$(jq -r .startedAt "$CLAUDE_CONFIG_DIR/sessions/$pid_cx_worker.json")" '
  {name: "cx-worker", launcher: "adopted", dir: $root, root: $root, worktree: false, adopted: true, spawner: "codex-lead",
   spawnerSession: "codex-thread-1", spawnerProvider: "codex", spawnerScope: null, sessionId: "cxw-1", pid: $pid,
   sessionStartedAt: ($at | tonumber), reportTransport: "transcript"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/cx-worker.json"
relay_scripts=$cx_scripts ask cx-worker cx '{"command":"touch codex-answered"}'
check "a Codex Anderton's Claude worker hands no request over" eval 'ends_soon cx && ! request_for "touch codex-answered" >/dev/null 2>&1'
out=$(cd "$codex_root" && env CODEX_THREAD_ID=codex-thread-1 CODEX_HOME="$CODEX_HOME" "$cx_scripts/prompt.sh" cx-worker 2>&1) && status=0 || status=$?
check "  and prompt.sh refuses a caller under no Claude Code session, whatever its environment names" \
  eval '[ "$status" -eq 3 ] && contains "runs only under a Claude Code Anderton"'

# The project's Anderton resumes its session in a new process: until its Stop hook rebinds its claim, it still holds its
# worker, and its own session's prompts stay its own.
kill "$pid_side"
host side-resumed "$repo" side-1
ask side-resumed sideres '{"command":"touch resumed-anderton"}'
check "an Anderton's session resumed in a new process hands no prompt over" \
  eval 'ends_soon sideres && ! request_for "touch resumed-anderton" >/dev/null 2>&1'
ask side-worker swres '{"command":"touch resumed-spawner"}'
check "  nor does its worker hand one to the repository's Anderton" \
  eval 'ends_soon swres && ! request_for "touch resumed-spawner" >/dev/null 2>&1'

# The request that has waited since the start.
req_patient=$(request_for "touch after-a-long-wait") || req_patient=""
check "a request in a session that shows the block still waits, long after the short wait" [ -n "$req_patient" ]
while [ "$(($(date +%s) - patient_since))" -lt 70 ]; do sleep 1; done
: > "$work/started"
sleep 20
started=$(wc -l < "$work/started" | tr -d ' ')
check "  its hook starting fewer than one date, jq, ps or sleep a second by then" eval '[ "$started" -gt 0 ] && [ "$started" -lt 20 ] || { echo "  started $started in 20 seconds"; false; }'
prompt_as lead patient yes "$(sha "$req_patient")"
check "  and an answer still arrives within seconds" eval '[ "$status" -eq 0 ] && hook_done patient && allowed patient'

# Usage.
prompt_as lead lead-worker yes
check "yes without a fingerprint is a usage error" eval '[ "$status" -eq 2 ] && contains "usage: prompt.sh <name> [yes|no <fingerprint>]"'
prompt_as lead lead-worker maybe abc
check "an answer other than yes or no is a usage error" eval '[ "$status" -eq 2 ]'

[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "all checks passed"
