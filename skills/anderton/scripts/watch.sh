#!/usr/bin/env bash
# The plugin's Stop hook, which Claude Code runs in the background in every session. In a session holding an
# Anderton role, the repository's or a named project's, it keeps running, and exits 2 when a session that role
# answers for newly blocks on a person: Claude Code then wakes the holder with this script's stderr, and the next
# Stop runs it again. It only reports. waiting.sh --blocked decides what counts as blocked and which role answers
# for it, and nothing here can answer a prompt. When the role's claim names a probe (claim.sh --probe), it also runs
# that probe on its interval and wakes the holder with whatever it prints, or after ANDERTON_PROBE_FAILURES (default
# 3) failed runs in a row with "probe failing". Anywhere else, and on any failure, it exits 0 and prints nothing.
# --claude-resume is the same watch, run by the SessionStart hook of a resumed or restarted session, so an idle holder
# is watched again without waiting for its next turn to end.
# UserPromptSubmit: the turn starts. Every prompt waits on this hook, so with no event command it returns before
# reading anything, and with one it hands the payload to a detached job. It prints nothing: what it prints joins the
# prompt.
if [ "${1:-}" = --turn-start ]; then
  [ -n "${ANDERTON_EVENT_COMMAND:-}" ] || exit 0
  turn=$(cat)
  (
    # shellcheck source=SCRIPTDIR/session-lib.sh
    . "$(dirname "$0")/session-lib.sh" || exit 0
    emit_turn working "$(jq -r '.session_id // empty' <<< "$turn" 2>/dev/null)" \
      "$(jq -r '.cwd // empty' <<< "$turn" 2>/dev/null)"
  ) </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
  exit 0
fi
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

# --agy-listen <claim> [--ack <id>]: an agy Anderton's inbox listener, which that agy runs as one of its own background
# tasks. It waits for the role's watch to stage a notice, offers it by printing it and ends; agy then hands what it
# printed to the conversation, waking it if idle, and leaves the input box alone. Its output ends with the command that
# starts the next listener, carrying --ack and the notice's id, which only an agy that read the output can give: the
# watch commits a notice only when a listener started with its id (a receipt in the pending notice, received-<id>).
# Until then it stays staged, and a listener finding it offered by one that has ended offers it again: delivery is at
# least once. Each listener registers in a file of its own (agy_listener_file plus its pid), with its pid, start time
# and conversation, one per line, and takes no lock.
agy_listen() {
  local record=$1 ack=${2:-} key sid claim_id conv pending role id text offer by other n=0
  [ -f "$record" ] && [ "$(record_provider "$record")" = agy ] || { echo "Not an agy Anderton's claim: $record."; return 2; }
  case $ack in *[!A-Za-z0-9-]*) echo "Not a notice id: $ack."; return 2 ;; esac
  role=$(claim_name "$record")
  claim_id=$(jq -r '.claimId // empty' "$record")
  sid=$(jq -r '.sessionId // empty' "$record")
  if [ -z "$claim_id" ] || ! caller_matches_claim "$record" || [ "$(jq -r '.claimId // empty' "$record")" != "$claim_id" ]; then
    echo "This agy session does not hold $role, so it has no inbox to listen to. Do not start this listener again."
    return 1
  fi
  # An agy that resumed the claim's conversation listens to the claim's inbox once the claim names it.
  if [ "$(jq -r '.agyPid // empty' "$record")" != "${ANDERTON_AGY_PID:-}" ]; then
    if ! agy_rebind "$record" && [ "$(jq -r '.agyPid // empty' "$record")" != "${ANDERTON_AGY_PID:-}" ]; then
      echo "The claim of $role could not be moved to this agy process yet. Start this listener again in a minute."
      return 1
    fi
  fi
  conv=${ANTIGRAVITY_CONVERSATION_ID:-}
  key=$(basename "$record" .json)
  pending="$holders/$key.$sid.pending"
  if [ -n "$ack" ] && [ -d "$pending" ]; then : > "$pending/received-$ack"; fi
  # One listener per conversation is enough. Two started at once both run, and each offer still goes to one of them.
  for other in "$(agy_listener_file "$record")".*; do
    if [ -f "$other" ] && agy_listener_live "$other" && [ "$(sed -n 3p "$other" 2>/dev/null)" = "$conv" ]; then
      echo "The inbox listener for $role already runs. Nothing to do."
      return 0
    fi
  done
  agy_listen_file="$(agy_listener_file "$record").$$"
  if ! printf '%s\n%s\n%s\n' "$$" "$(proc_start $$)" "$conv" 2>/dev/null > "$agy_listen_file"; then
    echo "Could not register the inbox listener for $role: $holders is not writable, so messages for this role cannot reach you. Tell the user; do not start the listener again until it is fixed."
    return 1
  fi
  trap 'rm -f "$agy_listen_file"' EXIT
  while :; do
    id=$(cat "$pending/id" 2>/dev/null) || id=""
    offer="$pending/offer-$id"
    # An offer whose listener has ended, with no receipt, may never have reached agy (a cancelled background task wakes
    # no one): it is offered again.
    if [ -n "$id" ] && [ "$id" != "$ack" ] && [ ! -e "$pending/received-$id" ] && [ -d "$offer" ]; then
      by=$(cat "$offer/by" 2>/dev/null)
      # One that names no listener a minute on was left by a listener killed as it offered.
      if { [ -n "$by" ] && ! agy_listener_live "$by"; } || { [ -z "$by" ] && [ -n "$(find "$offer" -maxdepth 0 -mmin +1 2>/dev/null)" ]; }; then
        if [ "$(cat "$pending/id" 2>/dev/null)" = "$id" ]; then rm -rf "$offer"; fi
      fi
    fi
    if [ -n "$id" ] && [ "$id" != "$ack" ] && [ ! -e "$pending/received-$id" ] && [ ! -e "$offer" ]; then
      # Only for the claim and conversation it started in: after a take-over or a /clear, agy would hand the notice to
      # a holder or a conversation no one reads.
      if [ "$(jq -r '.claimId // empty' "$record" 2>/dev/null)" != "$claim_id" ] || ! caller_matches_claim "$record"; then
        echo "The inbox listener ended: this agy session no longer holds $role. Do not start it again."
        return 0
      fi
      if [ -n "$conv" ] && [ -n "${agy_session:-}" ] && [ "$agy_session" != "$conv" ]; then
        echo "This inbox listener was started in an earlier conversation and has ended. In this conversation, $(agy_listener_start "$record")."
        return 0
      fi
      if text=$(cat "$pending/message" 2>/dev/null) && [ "$(cat "$pending/id" 2>/dev/null)" = "$id" ] && mkdir "$offer" 2>/dev/null; then
        printf '%s\n' "$agy_listen_file" > "$offer/by"
        printf '%s\n\nThen start the inbox listener again: %s.\n' "$text" "$(agy_listener_start "$record" "$id")"
        return 0
      fi
    fi
    n=$((n + 1))
    # The claim moved to another agy process, which listens for it.
    if [ $((n % 5)) -eq 0 ] && [ "$(jq -r '.claimId // empty' "$record" 2>/dev/null)" = "$claim_id" ] &&
      [ "$(jq -r '.agyPid // empty' "$record" 2>/dev/null)" != "${ANDERTON_AGY_PID:-}" ]; then
      echo "This inbox listener has ended: the claim of $role moved to another agy process. $(agy_listener_start "$record")."
      return 0
    fi
    if [ $((n % 30)) -eq 0 ] &&
      { [ "$(claim_state "$record")" = gone ] || [ "$(jq -r '.claimId // empty' "$record" 2>/dev/null)" != "$claim_id" ]; }; then
      echo "The inbox listener ended: this agy session no longer holds $role. Do not start it again."
      return 0
    fi
    sleep 1
  done
}
if [ "${1:-}" = --agy-listen ]; then
  [ -n "${2:-}" ] || { echo "usage: watch.sh --agy-listen <claim> [--ack <id>]" >&2; exit 2; }
  if [ "${3:-}" = --ack ]; then agy_listen "$2" "${4:-}"; else agy_listen "$2"; fi
  exit $?
fi

# --agy-stop: agy's Stop hook, run at the end of every turn of every agy session (agy-hooks.sh registers it). An agy that
# resumed an Anderton's conversation in its pane takes the claim over from the ended process (agy_rebind). For an
# agy that holds an Anderton role with no inbox listener running in this conversation, it keeps the turn going with the
# command that starts one, only at the turn's first stop (executionNum 0): once per turn, whatever the agent does with
# it. Where the role's state cannot be written, a listener could not register, so it does not ask. It always prints one
# JSON object, as agy requires.
agy_stop() {
  local payload=$1 conv r f
  conv=$(jq -r '.conversationId // empty' <<< "$payload" 2>/dev/null)
  [ -n "$conv" ] && [ -n "${ANDERTON_AGY_PID:-}" ] || return 0
  [ "$(jq -r '.executionNum // 0' <<< "$payload" 2>/dev/null)" = 0 ] || return 0
  [ -w "$holders" ] || return 0
  for r in "$holders"/*.json; do
    [ -f "$r" ] && [ "$(record_provider "$r")" = agy ] || continue
    jq -e --arg pid "$ANDERTON_AGY_PID" --arg pane "${HERDR_PANE_ID:-}" --arg conv "$conv" '
      (.agyPid | tostring) == $pid or (.pane == $pane and .agyConversation == $conv)' "$r" >/dev/null 2>&1 || continue
    caller_matches_claim "$r" || continue
    # Its conversation resumed by this agy process: the claim follows it, and a watch starts for it. After /clear, the
    # claim follows the conversation the process has open, which a later resume opens.
    if [ "$(jq -r '.agyPid // empty' "$r")" != "$ANDERTON_AGY_PID" ]; then
      # Its listener or claim.sh may have moved it here first.
      agy_rebind "$r" || [ "$(jq -r '.agyPid // empty' "$r")" = "$ANDERTON_AGY_PID" ] || continue
    else
      agy_follow_conversation "$r" || true
      # A watch that ended, or never started after a rebind, starts again.
      agy_watch_running "$r" || start_agy_watch "$r"
    fi
    for f in "$(agy_listener_file "$r")".*; do
      if [ -f "$f" ] && agy_listener_live "$f" && [ "$(sed -n 3p "$f" 2>/dev/null)" = "$conv" ]; then return 0; fi
    done
    jq -nc --arg reason "Anderton inbox: no inbox listener runs for $(claim_name "$r") in this conversation, so messages for it wait. Start it now: $(agy_listener_start "$r"). Then end your turn." \
      '{decision: "continue", reason: $reason}'
    return 0
  done
}
if [ "${1:-}" = --agy-stop ]; then
  out=$(agy_stop "$(cat)" 2>/dev/null) || out=""
  [ -n "$out" ] || out='{}'
  printf '%s\n' "$out"
  exit 0
fi

# A startup hook can arrive before Claude writes its registry. Its native session id, PID and
# ancestry pin the launched process so a later /clear can keep custody after the ID changes.
register_claude_launch() {
  local payload=$1 sid pid cwd transcript start worker
  sid=$(jq -r '.session_id // empty' <<< "$payload") || return 1
  pid=${CLAUDE_PID:-}
  case $sid in '' | *[!a-f0-9-]*) return 1 ;; esac
  case $pid in '' | *[!0-9]*) return 1 ;; esac
  [ "$sid" = "${CLAUDE_CODE_SESSION_ID:-}" ] && has_ancestor "$$" "$pid" || return 1
  cwd=$(jq -r '.cwd // empty' <<< "$payload") || return 1
  transcript=$(jq -r '.transcript_path // empty' <<< "$payload") || return 1
  case $transcript in "$home"/projects/*/"$sid.jsonl") ;; *) return 1 ;; esac
  start=$(proc_start "$pid")
  [ -n "$start" ] || return 1
  for worker in "$holders"/workers/*.json; do
    [ -f "$worker" ] || continue
    jq -e --arg sid "$sid" --arg cwd "$cwd" '
      .claudeLaunchId == $sid and .dir == $cwd and .claudeSession == null' "$worker" >/dev/null 2>&1 || continue
    take_repository_lock "$(project_root "$cwd")"
    lock_worker "$worker" || return 1
    process_start_matches "$pid" "$start" &&
      jq -e --arg sid "$sid" --arg cwd "$cwd" '
        .claudeLaunchId == $sid and .dir == $cwd and .claudeSession == null' "$worker" >/dev/null 2>&1 &&
      bind_claude_worker "$worker" "$sid" "$pid" "$start" "$transcript"
    return
  done
}

if [ "${1:-}" = --claude-start ]; then
  register_claude_launch "$(cat)" >/dev/null 2>&1
  exit 0
fi

claude_direction_unreceived() {
  local status=0
  "$anderton_scripts/claude-worker.py" acknowledged "$1" || status=$?
  [ "$status" = 3 ]
}

take_claude_worker_watch() {
  local previous process start
  claude_worker_watch="$1"
  claude_worker_watch_key="$$ $(proc_start "$$")"
  if ! (set -C; printf '%s\n' "$claude_worker_watch_key" > "$claude_worker_watch") 2>/dev/null; then
    previous=$(cat "$claude_worker_watch" 2>/dev/null) || return 1
    read -r process start <<< "$previous"
    if process_start_matches "$process" "$start"; then return 1; fi
    [ "$(cat "$claude_worker_watch" 2>/dev/null)" = "$previous" ] || return 1
    rm -f "$claude_worker_watch"
    (set -C; printf '%s\n' "$claude_worker_watch_key" > "$claude_worker_watch") 2>/dev/null || return 1
  fi
  trap '[ "$(cat "$claude_worker_watch" 2>/dev/null)" != "$claude_worker_watch_key" ] || rm -f "$claude_worker_watch"' EXIT
}

# shellcheck disable=SC2317,SC2329  # Called under with_claude_worker_lock.
deliver_claude_direction() {
  local worker=$1 root=$2 owner=$3 worker_reg=$4 worker_sid=$5 pending=$6 now text updated
  [ "$(answering_claim "$worker" "$root")" = "$owner" ] || return 3
  [ "$(jq -r '.status // empty' "$worker_reg")" != waiting ] || return 3
  now=$(date +%s)
  jq -e --arg id "$pending" --arg sid "$worker_sid" --arg from "$(jq -r '.sessionId // empty' "$owner")" --argjson now "$now" '
    .claudeDirection | .id == $id and .target == $sid and .from == $from and ($now - (.attemptedAt // 0)) >= 60
    ' "$worker" >/dev/null || return 3
  claude_direction_unreceived "$worker" || return 3
  text=$(jq -r '.claudeDirection.text' "$worker") || return 1
  updated=$(mktemp "$worker.XXXXXX") || return 1
  if jq --argjson now "$now" '.claudeDirection.attemptedAt = $now' "$worker" > "$updated" && mv -f "$updated" "$worker"; then
    claude_direction_notice "$pending" "$text" >&2
    return 0
  fi
  rm -f "$updated"
  return 1
}

watch_claude_worker() {
  local worker root owner owner_provider transcript target pending tick worker_sid worker_pid worker_start worker_reg now
  worker_sid=$sid
  worker_pid=$(session_pid "$worker_sid")
  [ -n "$worker_pid" ] || return 0
  worker_start=$(proc_start "$worker_pid")
  worker_reg="$sessions/$worker_pid.json"
  target=$(jq -r '.name // empty' "$worker_reg") || return 0
  transcript=$(printf '%s' "$input" | jq -r '.transcript_path // empty') || return 0
  case $transcript in "$home"/projects/*/"$worker_sid.jsonl") ;; *) return 0 ;; esac
  case $worker_sid in '' | *[!a-zA-Z0-9-]*) return 0 ;; esac
  [ -f "$transcript" ] && [ -r "$transcript" ] || return 0
  [ -z "${CLAUDE_CODE_SESSION_ID:-}" ] || [ "$CLAUDE_CODE_SESSION_ID" = "$worker_sid" ] || return 0
  [ -z "${CLAUDE_PID:-}" ] || [ "$CLAUDE_PID" = "$worker_pid" ] || return 0
  worker=$(worker_record "$target" "$(jq -r '.cwd // empty' "$worker_reg")" "$worker_sid" "$worker_pid" "$(jq -r '.startedAt // empty | floor' "$worker_reg")")
  [ -n "$worker" ] && [ "$(record_provider "$worker")" = claude ] || return 0
  root=$(jq -r '.root // empty' "$worker")
  owner=$(answering_claim "$worker" "$root")
  [ -n "$owner" ] || return 0
  owner_provider=$(record_provider "$owner")
  claude_stop_matches "$worker" "$worker_sid" "$worker_pid" "$worker_start" "$transcript" || return 0
  take_claude_worker_watch "${worker%.json}.$worker_sid.watch" || return 0
  with_claude_worker_lock "$root" "$worker" "$worker_sid" "$worker_pid" "$worker_start" "$transcript" \
    bind_claude_worker "$worker" "$worker_sid" "$worker_pid" "$worker_start" "$transcript" || return 0
  uses_claude_transcript "$worker" "$owner_provider" || return 0
  tick=${ANDERTON_WATCH_TICK:-30}
  while [ -f "$worker" ] && claude_stop_matches "$worker" "$worker_sid" "$worker_pid" "$worker_start"; do
    owner=$(answering_claim "$worker" "$root")
    now=$(date +%s)
    if [ -n "$owner" ] && [ "$(record_provider "$owner")" != claude ] &&
      pending=$(jq -er --arg sid "$worker_sid" --arg from "$(jq -r '.sessionId // empty' "$owner")" --argjson now "$now" '
      .claudeDirection | select(.target == $sid and .from == $from and ($now - (.attemptedAt // 0)) >= 60) | .id // empty
      ' "$worker" 2>/dev/null) && claude_direction_unreceived "$worker"; then
      if with_claude_worker_lock "$root" "$worker" "$worker_sid" "$worker_pid" "$worker_start" "$transcript" \
        deliver_claude_direction "$worker" "$root" "$owner" "$worker_reg" "$worker_sid" "$pending"; then
        return 2
      elif [ "$?" != 3 ]; then
        echo 'An Anderton direction is still queued. Delivery could not complete. End another turn after the lock clears to retry.' >&2
        return 0
      fi
    fi
    sleep "$tick"
  done
  return 0
}

runtime=claude
if [ "${1:-}" = --codex ]; then
  runtime=codex
  record=$2
  [ -f "$record" ] && [ "$(record_provider "$record")" = codex ] || exit 0
  sid=$(jq -r '.sessionId // empty' "$record") || exit 0
  cwd=$(jq -r '.dir // empty' "$record") || exit 0
  export CODEX_THREAD_ID="$sid"
  CODEX_HOME=$(jq -r '.codexHome // empty' "$record") || exit 0
  export CODEX_HOME
  unset CLAUDE_PID CLAUDE_CODE_SESSION_ID
  pid=$sid
  reg=""
elif [ "${1:-}" = --agy ]; then
  # claim.sh starts this for an agy Anderton: it runs as long as the role, and tells the holder through its inbox
  # listener (agy_listen).
  runtime=agy
  record=$2
  [ -f "$record" ] && [ "$(record_provider "$record")" = agy ] || exit 0
  # The claim this watch serves, read once, so its pane, socket and claim id are one claim's: a take-over writes another
  # claim id, process, pane or socket into the record.
  snapshot=$(jq -c '{claimId, agyPid, agyStart, pane, socket, sessionId, dir}' "$record") || exit 0
  agy_claim_identity=$(printf '%s' "$snapshot" | jq -c '[.claimId, .agyPid, .agyStart, .pane, .socket]') || exit 0
  sid=$(printf '%s' "$snapshot" | jq -r '.sessionId // empty')
  cwd=$(printf '%s' "$snapshot" | jq -r '.dir // empty')
  ANDERTON_AGY_SESSION=$sid
  HERDR_PANE_ID=$(printf '%s' "$snapshot" | jq -r '.pane // empty')
  HERDR_SOCKET_PATH=$(printf '%s' "$snapshot" | jq -r '.socket // empty')
  ANDERTON_AGY_WATCH_CLAIM=$record
  ANDERTON_AGY_WATCH_CLAIM_ID=$(printf '%s' "$snapshot" | jq -r '.claimId // empty')
  ANDERTON_AGY_WATCH_HOLDER=$(printf '%s' "$snapshot" | jq -r '"\(.agyPid):\(.agyStart)"')
  export ANDERTON_AGY_SESSION HERDR_PANE_ID HERDR_SOCKET_PATH ANDERTON_AGY_WATCH_CLAIM ANDERTON_AGY_WATCH_CLAIM_ID ANDERTON_AGY_WATCH_HOLDER
  unset CLAUDE_PID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID
  pid=$sid
  reg=""
else
  resumed=""
  [ "${1:-}" != --claude-resume ] || resumed=1
  input=$(cat)
  # The Claude Code process this Stop hook runs under, before the watch sets CLAUDE_PID to the holder's.
  hook_pid=${CLAUDE_PID:-}
  sid=$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null) || exit 0
  cwd=$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null) || exit 0
  claude_transcript=$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null)
  if [ -z "$sid" ] || [ -z "$cwd" ]; then exit 0; fi
  # A resume's hook can run before Claude Code registers the session, which is all that says who holds a role.
  if [ -n "$resumed" ]; then
    for _ in $(seq 1 60); do
      [ "$(jq -r '.sessionId // empty' "$sessions/${hook_pid:-0}.json" 2>/dev/null)" != "$sid" ] || break
      sleep 0.5
    done
  fi

  # The registry, not the record, says which session the holder's process runs now: /clear gives it a new id.
  record="" pid="" reg=""
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    p=$(jq -r '.pid // empty' "$r" 2>/dev/null)
    [ -n "$p" ] || continue
    if [ "$(jq -r '.sessionId // empty' "$sessions/$p.json" 2>/dev/null)" = "$sid" ] && is_holder "$sessions/$p.json" "$r"; then
      record=$r pid=$p reg="$sessions/$p.json"
      break
    fi
  done <<EOF
$(project_holders "$(project_root "$cwd")")
EOF
  # The record follows the session, not only its process: after /clear the process has a new session id,
  # and after a resume or restart the session has a new process or start time. claim.sh --rebind brings
  # the record up to date under the claim lock, and never takes a role from a live holder or another session.
  rebind() { # rebind <record> [pid]: as this session, run by that process; true once it holds the role
    local p scope args
    p=${2:-$(session_pid "$sid")}
    [ -n "$p" ] || return 1
    scope=$(jq -r '.scope // empty' "$1" 2>/dev/null) || return 1
    args=(--rebind)
    if [ -n "$scope" ]; then args+=(--project "$scope"); fi
    (cd "$cwd" && CLAUDE_CODE_SESSION_ID="$sid" CLAUDE_PID="$p" "$(dirname "$0")/claim.sh" "${args[@]}") >/dev/null 2>&1 &&
      is_holder "$sessions/$p.json" "$1" && record=$1 pid=$p reg="$sessions/$p.json"
  }
  if [ -n "$record" ]; then
    if [ "$(jq -r '.sessionId // empty' "$record" 2>/dev/null)" != "$sid" ] || claim_restarted "$record"; then rebind "$record" "$pid" || true; fi
  else
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      if [ "$(jq -r '.sessionId // empty' "$r" 2>/dev/null)" = "$sid" ] && rebind "$r"; then break; fi
    done <<EOF
$(project_holders "$(project_root "$cwd")")
EOF
  fi
  # The same session resumed twice runs as two processes, and only one of them holds the role.
  if [ -n "$resumed" ] && [ -n "$record" ] && [ "$pid" != "$hook_pid" ]; then exit 0; fi
  emit_turn idle "$sid" "$cwd" >/dev/null 2>&1
  if [ -z "$record" ]; then
    [ -z "$resumed" ] || exit 0
    watch_claude_worker
    exit $?
  fi
fi
still_holds_role() {
  case $runtime in
    agy) [ "$(jq -c '[.claimId, .agyPid, .agyStart, .pane, .socket]' "$record" 2>/dev/null)" = "$agy_claim_identity" ] ;;
    codex) caller_matches_claim "$record" ;;
    *)
      # Judged again only when either file has changed since it last said yes, or the process no longer runs.
      read_text "$reg" || read_failed
      role_files=$text
      read_text "$record" || read_failed
      role_files+=$text
      if [ "$role_files" = "$role_confirmed" ] && process_start_matches "$pid" "$role_start"; then return 0; fi
      role_start=$(proc_start "$pid")
      # A no is asked twice, since one read that fails says no too, and this ends the watch.
      { is_holder "$reg" "$record" || is_holder "$reg" "$record"; } && role_confirmed=$role_files
      ;;
  esac
}
role_files="" role_confirmed="" role_start="" role_not_restarted=""
# The staged notice, by its id, has reached the agy holder once a listener started with its id (agy_listen): nothing
# here types into agy's pane. Until then the notice stays staged, and its sources, the mailbox and the block and probe
# bookmarks, stay where they were.
agy_hand_over() {
  local id
  id=$(cat "$pending/id" 2>/dev/null) || return 1
  [ -e "$pending/received-$id" ]
}

key=$(basename "$record" .json)
mailbox_root=$(jq -r '.root // empty' "$record" 2>/dev/null)
mailbox_root=${mailbox_root:-$(project_root "$cwd")}
mailbox_scope=$(jq -r '.scope // empty' "$record" 2>/dev/null)
# Only the mailbox of the role this claim is: a claim whose root and scope do not name its own path reads no one's mail.
if [ "$record" != "$legacy_holder" ] && [ "$(holder_path "$mailbox_root" "$mailbox_scope")" != "$record" ]; then
  exit 0
fi
mailbox=$(mailbox_dir "$mailbox_root" "$mailbox_scope")
watcher="$holders/$key.watch"
parent_pid=$PPID
[ "$runtime" = claude ] || parent_pid=0
pending="$holders/$key.$pid.pending"
blocked_backlog="$holders/$key.$pid.blocked"
# Per holder: an earlier holder's last pass must not record a block this holder has not heard about.
reported="$holders/$key.$pid.reported"
reported_keep=200
tick=${ANDERTON_WATCH_TICK:-30}
# Claude Code ends this hook at the timeout hooks.json gives it, and only the holder's next Stop starts it again, so a
# role that hears nothing that long would stop being watched without a word. The watch wakes the holder a day early.
limit=$(jq -r '.hooks.Stop[0].hooks[0].timeout // empty' "$(dirname "$0")/../../../hooks/hooks.json" 2>/dev/null)
case $limit in '' | *[!0-9]*) limit=1209600 ;; esac
renew=${ANDERTON_WATCH_RENEW:-$((limit - 86400))}
clock; started=$now_s
last_liveness_check=0
mkdir -p "$holders" 2>/dev/null || exit 0
[ -w "$holders" ] || exit 0
# Who the watch serves: for agy, the claim's session and the agy process holding it, from the identity read once at its
# start, so a resumed process's watch waits for the ended process's watch to leave rather than leaving itself.
watch_for=$pid
if [ "$runtime" = agy ]; then watch_for="$pid@$(printf '%s' "$agy_claim_identity" | jq -r '.[1]')"; fi
# One watch per role: it holds an OS lock on $watcher.flock for as long as it runs, and the kernel releases the lock when
# the process holding it ends, so there is no lock file to judge or clear. A python3 helper holds it, through a
# descriptor no other child of this watch inherits, and ends when this watch does. $watcher names the holder for
# readers (agy's watch checks, waiting.sh): this watch's pid, who it serves, the parent it started under, its start.
# For a Claude holder the helper also ends this watch once nothing can hear it: Claude Code has closed its end of the
# stderr channel this watch wakes it through (its ends are close-on-exec, so an in-place update closes them, and so
# does its exit), or the hook's wrapper process Claude Code waits on has gone. It polls every watch_poll_ds, gives TERM
# watch_grace_ds and then KILLs, and lets go of the lock once this watch has gone or watch_reap_ds has passed.
watch_lock_helper='
import calendar, fcntl, os, select, signal, stat, subprocess, sys, time
path, watch, wait, monitor, wrapper = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), sys.argv[4] == "1", int(sys.argv[5])
poll, grace, reap = (float(a) / 10 for a in sys.argv[6:9])
named, token = sys.argv[9], sys.argv[10]
fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
channels = []
if monitor:
    try:
        if stat.S_ISSOCK(os.fstat(3).st_mode) or stat.S_ISFIFO(os.fstat(3).st_mode):
            channels.append(3)
    except OSError:
        pass
# Closed only once nothing can read what this watch writes: Claude Code has closed its end, not merely stopped writing
# to it. Linux reports that as POLLHUP (a socket) or POLLERR (a pipe); kqueue, as EOF on the write filter. Each check
# waits up to poll.
if hasattr(select, "kqueue"):
    kq = select.kqueue()
    changes = [select.kevent(c, select.KQ_FILTER_WRITE) for c in channels]
    def closed():
        if changes and any(e.flags & select.KQ_EV_EOF for e in kq.control(changes, len(changes), 0)):
            return True
        time.sleep(poll)
        return False
else:
    poller = select.poll()
    for c in channels:
        poller.register(c, 0)
    def closed():
        if not channels:
            time.sleep(poll)
            return False
        gone = select.POLLHUP | select.POLLERR | select.POLLNVAL
        return any(e & gone for _, e in poller.poll(int(poll * 1000)))
def unheard():
    if monitor and wrapper:
        try:
            os.kill(wrapper, 0)
        except ProcessLookupError:
            return True
        except OSError:
            pass
    return closed()
# Each waiting watch names itself in the .next file, and the one that started last is the newest: a watch that started
# earlier but wrote later names itself only until the newest writes its token back. A token counts only while its
# process runs with the start it names, so one a watch left as it ended never sends a waiter away; the waiter that
# finds it names itself again. Only a whole line, a pid and a start time, counts, so a file half there never sends the
# newest waiter away.
def started(stamp):
    if stamp.isdigit():
        return int(stamp)
    try:
        return calendar.timegm(time.strptime(stamp, "%a %b %d %H:%M:%S %Y"))
    except ValueError:
        return None
def proc_start(pid):
    # A process that has ended but is not yet reaped (Z) or is going (X) still shows its start time: it counts as gone.
    try:
        with open("/proc/" + pid + "/stat") as f:
            stat_line = f.read()
        fields = stat_line[stat_line.rindex(") ") + 2:].split()
        return None if fields[0] in ("Z", "X") else fields[19]
    except (OSError, ValueError, IndexError):
        if os.path.isdir("/proc/self"):
            return None
    try:
        out = subprocess.run(["ps", "-o", "stat=", "-o", "lstart=", "-p", pid], env=dict(os.environ, LC_ALL="C", TZ="UTC"),
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True).stdout.strip()
    except OSError:
        return None
    state, _, stamp = out.partition(" ")
    return None if not stamp or state.startswith("Z") else stamp.strip()
def name_self():
    with open(named + ".next." + str(watch), "w") as f:
        f.write(token + "\n")
    os.replace(named + ".next." + str(watch), named + ".next")
def superseded():
    try:
        with open(named + ".next") as f:
            text = f.read()
    except OSError:
        return False
    line = text[:-1] if text.endswith("\n") else ""
    pid, _, start = line.partition(" ")
    if not (pid.isdigit() and start) or line == token:
        return False
    if proc_start(pid) != start:
        name_self()
        return False
    theirs, mine = started(start), started(token.partition(" ")[2])
    if theirs is None or mine is None or theirs > mine:
        return True
    if theirs < mine:
        name_self()
    return False
# A waiter that stops waiting takes its token with it, when the file still holds it.
def drop_token():
    try:
        with open(named + ".next") as f:
            if f.read() == token + "\n":
                os.unlink(named + ".next")
    except OSError:
        pass
# Its pid first, then "locked", or why it stopped waiting: 4 once a newer watch waits, 3 once nothing can hear this one,
# 1 once it has gone, 5 at the end of a limited wait.
def stop(reason):
    try:
        os.write(1, (reason + "\n").encode())
    except OSError:
        pass
    sys.exit(0)
os.write(1, (str(os.getpid()) + "\n").encode())
end = time.time() + wait if wait > 0 else None
while True:
    if superseded():
        stop("4")
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except OSError:
        pass
    if os.getppid() != watch:
        drop_token()
        stop("1")
    if unheard():
        drop_token()
        stop("3")
    if end is not None and time.time() >= end:
        stop("5")
drop_token()
os.write(1, b"locked\n")
os.close(1)
def gone_by(deadline):
    while time.time() < deadline:
        if os.getppid() != watch:
            return True
        time.sleep(0.05)
    return os.getppid() != watch
while os.getppid() == watch:
    if unheard():
        os.kill(watch, signal.SIGTERM)
        if not gone_by(time.time() + grace):
            os.kill(watch, signal.SIGKILL)
            gone_by(time.time() + reap)
        # A shell ended by a signal may not have run its EXIT trap (bash 3.2): its file goes while the lock is still held.
        try:
            with open(named) as f:
                if f.read().split()[:1] == [str(watch)]:
                    os.unlink(named)
        except (OSError, IndexError):
            pass
        break
'
lock_pid="" lock_status=""
# watch_lock <seconds, 0 for no limit>: takes the role's lock, and sets lock_pid to the helper holding it; else sets
# lock_status to why the helper stopped waiting. A pipe, not a named one, so a watch killed while it waits leaves nothing.
watch_lock() {
  local monitor=0 line=""
  [ "$runtime" = claude ] && [ "$parent_pid" != 0 ] && monitor=1
  exec 7< <(exec python3 -c "$watch_lock_helper" "$watcher.flock" "$$" "$1" "$monitor" "$parent_pid" \
    "$watch_poll_ds" "$watch_grace_ds" "$watch_reap_ds" "$watcher" "$watch_token" 3>&2 2>/dev/null </dev/null)
  read -r lock_pid <&7 || lock_pid=""
  read -r line <&7 || line=""
  exec 7<&-
  [ "$line" = locked ] && [ -n "$lock_pid" ] && return 0
  lock_status=$line lock_pid=""
  return 1
}
holds_lock() { [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; }
# Claude Code hears a hook's exit through the process that started it, so a watch that lost that process wakes no one.
orphaned() { # orphaned <pid> <the parent it started under>
  local now
  [ "$2" != 0 ] || return 1
  now=$(proc_parent "$1")
  [ -n "$now" ] && [ "$now" -ne "$2" ]
}
# recorded_runtime <pid>: the runtime of the watch that process runs, by the arguments it was started with (claim.sh
# starts an agy watch with --agy, the Codex plugin a Codex one with --codex; a Stop hook passes none), or nothing.
recorded_runtime() {
  case $(ps -ww -o command= -p "$1" 2>/dev/null) in
    *watch.sh*--agy*) echo agy ;;
    *watch.sh*--codex*) echo codex ;;
    *watch.sh*) echo claude ;;
  esac
}
# legacy_live <pid> <start>: true while that process, another than this one, runs watch.sh and started when the file
# naming it says.
legacy_live() {
  [ -n "$1" ] && [ "$1" != "$$" ] && process_start_matches "$1" "$2" || return 1
  case $(ps -ww -o command= -p "$1" 2>/dev/null) in *watch.sh*) return 0 ;; esac
  return 1
}
# legacy_ours <pid> <for>: true when this watch stops the earlier version's watch that pid runs, published for <for>: a
# Claude one; or, from an agy watch still serving its claim, the agy watch of that claim published for the same agy
# session, so never a taker's. Another runtime's is left for claim.sh.
legacy_ours() {
  case $(recorded_runtime "$1") in
    claude) return 0 ;;
    agy)
      # Before the agy process was part of it, an agy watch named its session alone.
      [ "$runtime" = agy ] && [ -n "$2" ] && [ "${2%@*}" = "${watch_for%@*}" ] && still_holds_role || return 1
      case $(ps -ww -o command= -p "$1" 2>/dev/null) in *"watch.sh --agy $record") return 0 ;; esac
      ;;
  esac
  return 1
}
# stop_legacy <pid> <start> <for>: ends a watch an earlier version of this script started, which takes no OS lock, when
# legacy_ours says so, only while that pid still runs it and started when the file naming it says. TERM runs its EXIT
# trap, which ends its probe's group; an agy one's whole group is ended, as claim.sh ends it.
stop_legacy() {
  local target=$1
  legacy_ours "$1" "$3" || return 0
  process_start_matches "$1" "$2" || return 0
  # claim.sh starts an agy watch in a session of its own: its group is the watch and what it started.
  if [ "$(recorded_runtime "$1")" = agy ] && kill -0 -- "-$1" 2>/dev/null; then target=-$1; fi
  kill -TERM -- "$target" 2>/dev/null
  for _ in $(seq 1 50); do
    kill -0 -- "$target" 2>/dev/null || return 0
    sleep 0.1
  done
  # While its leader runs, the group's id cannot be reused.
  if process_start_matches "$1" "$2"; then kill -KILL -- "$target" 2>/dev/null; fi
}
# A new watch waits for the lock with no limit, since an unheard watch may take any time to end. Each Stop of a session
# starts one while the earlier ones still run, so only the newest waits: each names itself in $watcher.next, and a
# waiter leaves once another has. It leaves too once nothing can hear it (Claude), or once its role is not held (agy,
# Codex, which have no reply channel). The watch holding the lock is never signalled from here.
watch_token="$$ $(proc_start $$)"
printf '%s\n' "$watch_token" >"$watcher.next.$$" && mv -f "$watcher.next.$$" "$watcher.next" || exit 0
wait_slice=0
[ "$runtime" = claude ] || wait_slice=$tick
until watch_lock "$wait_slice"; do
  [ "$lock_status" = 5 ] || exit 0
  still_holds_role || exit 0
done
probe_pid=""
# A probe runs in its own process group, so a watch that ends must end it too; ending the helper frees the lock at once.
# Its file goes while it still holds the lock, so no later watch's can be the one removed.
trap '[ -z "$probe_pid" ] || kill -TERM "$probe_pid" 2>/dev/null
  if [ -n "$lock_pid" ]; then
    { read -r named _ <"$watcher"; } 2>/dev/null && [ "$named" = "$$" ] && rm -f "$watcher"
    kill -TERM "$lock_pid" 2>/dev/null
  fi' EXIT
publish_watch() {
  printf '%s %s %s %s\n' "$$" "$watch_for" "$parent_pid" "$(proc_start $$)" >"$watcher.tmp.$$" && mv -f "$watcher.tmp.$$" "$watcher"
  [ "$runtime" != agy ] || echo "$$" >"$watcher.agy-inbox"
}
# A Claude watch from an earlier version of this script, which takes no OS lock, named by the file it keeps, is stopped:
# the next Stop of the session it served starts this version's. One that made the file after this watch found none is
# caught too, since this watch then makes it only if it is still absent. Another runtime's is left for claim.sh.
for _ in 1 2 3; do
  named="" named_for="" named_start=""
  if { read -r named named_for _ named_start <"$watcher"; } 2>/dev/null; then
    if [ "$named" != "$$" ]; then stop_legacy "$named" "$named_start" "$named_for"; fi
    # Another runtime's, still running, stays named: the loop below waits until it has gone.
    legacy_live "$named" "$named_start" || publish_watch
    break
  fi
  if (set -C; printf '%s %s %s %s\n' "$$" "$watch_for" "$parent_pid" "$(proc_start $$)" >"$watcher") 2>/dev/null; then
    [ "$runtime" != agy ] || echo "$$" >"$watcher.agy-inbox"
    break
  fi
done

find "$holders" -maxdepth 1 -name "$key.*.reported" ! -path "$reported" -exec rm -f {} + 2>/dev/null
: >> "$reported" || exit 0
if [ "$runtime" = claude ]; then export CLAUDE_PID="$pid"; fi

# The probe's state outlives the holder: the role keeps its probe across sessions, so it keeps the bookmarks too.
# The probe reads its bookmarks from ANDERTON_PROBE_STATE and writes the ones it would advance to into
# ANDERTON_PROBE_STAGE, for each source it read in full. They move into the state once its output has woken the
# holder, or when it printed nothing, so a bookmark never passes an item the holder has not been told about. A run
# that timed out may have staged half a write, so its stage is dropped.
scripts=$(cd "$(dirname "$0")" && pwd)
printf -v codex_probe '%q sweep' "$scripts/codex-workers.sh"
printf -v worker_probe '%q sweep' "$scripts/worker.sh"
# A sub-agent of a Claude holder still in one turn after this many seconds is told to the holder, once per turn: work that
# long belongs in a spawn.sh worker's tab. It is read from the sub-agent transcripts beside the holder's own.
subagent_limit=${ANDERTON_SUBAGENT_LIMIT:-600}
subagent_dir="" subagent_probe=""
# Only from the holder's own process: a session id can name two, and the transcript beside the payload is the caller's.
if [ "$runtime" = claude ] && [ -n "${hook_pid:-}" ] && [ "$hook_pid" = "$pid" ]; then
  case $claude_transcript in "$home"/projects/*/"$sid.jsonl") subagent_dir=${claude_transcript%.jsonl}/subagents ;; esac
fi
if [ -n "$subagent_dir" ]; then
  printf -v subagent_probe '%q long-subagents %q %q' "$scripts/claude-worker.py" "$subagent_dir" "$subagent_limit"
fi
# A worker finished by its own last report that its Anderton has not closed is told to it once, then each hour it stays.
printf -v finished_probe 'ANDERTON_WATCH_CLAIM=%q ANDERTON_AGY_WATCH_CLAIM=%q %q --finished-probe' "$record" \
  "${ANDERTON_AGY_WATCH_CLAIM:-}" "$scripts/waiting.sh"
probe_out_max=6000
probe_timeout=${ANDERTON_PROBE_TIMEOUT:-120}
probe_fail_at=${ANDERTON_PROBE_FAILURES:-3}
probe_news="" probe_alert="" probe_why="" probe_run="" probe_commit="" probe_told="" probe_counted="" probe_repeat=""
probe_flagged="" probe_flagged_set=""
stage_moves() { # true when this run's stage would change a bookmark
  local f
  for f in "$probe_run/stage"/* "$probe_run/stage"/.[!.]*; do
    if [ -e "$f" ] && ! cmp -s "$f" "$probe_dir/bookmarks/$(basename "$f")"; then return 0; fi
  done
  return 1
}
# Runs a probe (argument 4) in a process group of its own and exits with its status, the only process that signals that
# group. When the probe exits it KILLs what is left in the group, so nothing a run started outlives it, unless the run
# moved it to another group or session itself. It TERMs the group, gives it two seconds and KILLs it once its watch
# (argument 1, started at argument 2) has gone, a zombie or a pid with another start counting as gone; on TERM, HUP or
# INT; and once the probe has run argument 3 seconds, exiting 124 then, or 125 for any other run it ended before the probe
# ended on its own. It reaps the
# probe only after its last signal to the group: until then the probe's pid, the group's id, cannot be reused.
probe_supervisor='
import os, signal, subprocess, sys, time
watch, start, limit, command = sys.argv[1:5]
signal.signal(signal.SIGCHLD, signal.SIG_DFL)
try:
    limit = float(limit)
except ValueError:
    sys.stderr.write("probe failing: its time limit, " + repr(limit) + ", is not a number of seconds\n")
    sys.exit(1)
def state(pid):
    if os.environ.get("ANDERTON_PROCESS_TABLE") != "ps":
        try:
            with open("/proc/" + pid + "/stat") as f:
                line = f.read()
            fields = line[line.rindex(") ") + 2:].split()
            return fields[0], fields[19]
        except (OSError, ValueError, IndexError):
            if os.path.isdir("/proc/self"):
                return "", ""
    try:
        out = subprocess.run(["ps", "-o", "stat=", "-o", "lstart=", "-p", pid],
                             env=dict(os.environ, LC_ALL="C", TZ="UTC"), stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, universal_newlines=True, timeout=2).stdout.strip()
    except subprocess.TimeoutExpired:
        return None
    except OSError:
        return "", ""
    s, _, stamp = out.partition(" ")
    return s, stamp.strip()
# An answer it cannot get is asked again; after six seconds without one the process counts as gone, so the run ends.
unknown_since = {}
unread = []
def known(pid):
    found = state(pid)
    if found is not None:
        unknown_since.pop(pid, None)
        return found
    if time.time() - unknown_since.setdefault(pid, time.time()) < 6:
        return None
    unread.append(pid)
    return "", ""
def watch_runs():
    found = known(watch)
    return found is None or (found[0] != "" and found[0][0] not in "ZX" and found[1] == start)
def probe_ended():
    found = known(group_id)
    if found is None:
        return None
    return found[0] == "" or found[0][0] in "ZX"
def signal_group(sig):
    try:
        os.killpg(group, sig)
    except OSError:
        pass
stopped = []
for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
    signal.signal(s, lambda n, f: stopped.append(n))
group = os.fork()
if group == 0:
    os.setpgid(0, 0)
    for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT, signal.SIGPIPE):
        signal.signal(s, signal.SIG_DFL)
    try:
        os.execvp("bash", ["bash", "-c", command])
    finally:
        os._exit(127)
try:
    os.setpgid(group, group)
except OSError:
    pass
group_id = str(group)
deadline = time.time() + limit if limit > 0 else None
looks = 0
end = timed_out = False
while not stopped:
    ended = probe_ended()
    if ended:
        break
    if ended is False and deadline is not None and time.time() >= deadline:
        timed_out = end = True
        break
    if looks % 5 == 0 and not watch_runs():
        end = True
        break
    looks += 1
    time.sleep(0.2)
if end or stopped:
    signal_group(signal.SIGTERM)
    time.sleep(2)
signal_group(signal.SIGKILL)
status = os.waitpid(group, 0)[1]
if timed_out:
    sys.exit(124)
# A probe this ended, by TERM or by the KILL it ends every run with, has not ended on its own, whatever made it end one.
if unread or end or stopped or (os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGKILL):
    sys.exit(125)
if os.WIFSIGNALED(status):
    sys.exit(128 + os.WTERMSIG(status))
sys.exit(os.WEXITSTATUS(status))
'
run_probe() { # run_probe <command>: sets $probe_news, $probe_alert, $probe_why, $probe_run and $probe_commit
  local p d status=0 fails="" me_start=${watch_token#"$$ "}
  probe_news="" probe_alert="" probe_why="" probe_commit="" probe_told="" probe_counted="" probe_repeat=""
  probe_flagged="" probe_flagged_set=""
  mkdir -p "$probe_dir/bookmarks" 2>/dev/null || return 0
  # A run whose watch was killed outright: its supervisor has ended what it started, or will once it notices.
  for d in "$probe_dir"/run.*; do
    if [ -d "$d" ] && ! kill -0 "${d##*.}" 2>/dev/null; then rm -rf "$d"; fi
  done
  probe_run="$probe_dir/run.$$"
  rm -rf "$probe_run"
  mkdir -p "$probe_run/stage" 2>/dev/null || return 0
  date +%s > "$probe_dir/last"
  [ -n "$me_start" ] && [ "$me_start" != "$watch_token" ] || me_start=$(proc_start $$)
  # Under its supervisor, which ends whatever the probe started: when it is done, on a signal from this watch, and once
  # this watch has gone however it went, killed outright or before probe_pid below is set. The supervisor has a process
  # group of its own, so nothing aimed at this watch's group ends it first.
  set -m
  (cd "$cwd" && ANDERTON_PROBE_STATE="$probe_dir/bookmarks" ANDERTON_PROBE_STAGE="$probe_run/stage" ANDERTON_REPORTED_BLOCKS="$reported" \
    exec python3 -c "$probe_supervisor" "$$" "$me_start" "$probe_timeout" "$1") \
    < /dev/null > "$probe_run/out" 2> "$probe_run/err" &
  p=$!
  set +m
  probe_pid=$p
  trap 'exit 143' TERM HUP INT
  wait "$p" 2>/dev/null
  status=$?
  probe_pid=""
  # 124 and 125 are the supervisor's: a timeout, and any other run it ended before the probe did. A probe that exits
  # either itself reads the same. Neither commits what the run staged.
  if [ "$status" -eq 124 ] || [ "$status" -eq 125 ]; then
    if [ "$status" -eq 124 ]; then probe_why="timed out after ${probe_timeout}s"; else probe_why="ended before the probe finished"; fi
    status=timeout
    # What it printed before it hung comes back unchanged next run, with its bookmark never moved: told once by the
    # failure alert rather than on every run.
    : > "$probe_run/out"
  elif [ -n "$(find "$probe_run/stage" -mindepth 1 ! -type f 2>/dev/null)" ]; then
    status=1
    probe_why="staged something other than a plain file; a bookmark is one flat file"
    : > "$probe_run/out"
  else
    # A probe killed by a signal makes bash report it on stderr, which is the wake's text.
    probe_why=$(grep . "$probe_run/err" 2>/dev/null | tail -n 1 | cut -c 1-300)
    probe_why=${probe_why#probe failing: }
    probe_why=${probe_why:-exit $status with no message}
    probe_commit=1
  fi
  trap - TERM HUP INT
  if [ -s "$probe_run/out" ]; then
    probe_news=$(head -c "$probe_out_max" "$probe_run/out")
    if [ "$(wc -c < "$probe_run/out")" -gt "$probe_out_max" ]; then
      cp "$probe_run/out" "$probe_dir/last-output"
      probe_news="$probe_news
(cut at $probe_out_max bytes; the whole output is in $probe_dir/last-output)"
    fi
  fi
  # The same words with no bookmark to move is a probe repeating itself: the holder has heard it. Words are the whole
  # output, before any cut or routing, so a new item past the cut, or handed to another role, is new.
  # Up to the cut, without trailing newlines, as the watch has always summed what it told; past it, streamed, since only
  # a whole sum is new anyway and the output can be large.
  if [ -n "$probe_news" ] && [ "$(wc -c < "$probe_run/out")" -le "$probe_out_max" ]; then
    probe_told=$(printf '%s' "$(cat "$probe_run/out")" | cksum)
  elif [ -n "$probe_news" ]; then
    probe_told=$(cksum < "$probe_run/out")
  fi
  if [ -n "$probe_news" ] && [ "$probe_told" = "$(cat "$probe_dir/told" 2>/dev/null)" ] && ! stage_moves; then
    probe_news="" probe_told="" probe_repeat=1
  fi
  if [ "$status" = 0 ]; then
    # A run with keyed lines has succeeded only once they are routed (route_probe); one repeating them unrouted, as
    # already told, keeps the count where it was.
    grep -q '^\[key ' "$probe_run/out" 2>/dev/null || rm -f "$probe_dir/failures"
    return 0
  fi
  count_probe_failure
}
# count_probe_failure: one more failed run in a row, for $probe_why; the alert once there are enough. A run counts
# once; a second cause in the same run only changes what the alert says.
count_probe_failure() {
  local fails=""
  { read -r fails < "$probe_dir/failures"; } 2>/dev/null
  case $fails in '' | *[!0-9]*) fails=0 ;; esac
  if [ -z "$probe_counted" ]; then
    probe_counted=1
    fails=$((fails + 1))
    echo "$fails" > "$probe_dir/failures"
  fi
  [ "$fails" -ge "$probe_fail_at" ] || return 0
  # At most one alert an hour, kept across successes, so a probe that fails and recovers by turns cannot loop.
  if [ ! -e "$probe_dir/alerted" ] || [ -n "$(find "$probe_dir/alerted" -mmin +60 2>/dev/null)" ]; then
    probe_alert="probe failing: $probe_why ($fails runs in a row; at most one such alert an hour)"
  fi
}
# route_probe [check]: lines of the run's whole output keyed to an item another role owns go to that role's mailbox;
# this holder hears the rest. An item that could not go to its owner (flagged NOT ROUTED or NOT FORWARDED) comes first
# in the wake, never cut, and is appended to not-routed.log, which the routing alert names; the rest is cut as
# run_probe cuts. Runs with one add up to "probe failing: routing". Should the router fail outright, the whole output
# is told as it was, keys and all, under one NOT ROUTED line. With check (a run that only repeats keyed output already
# told), the router still runs: a flagged item whose outcome is new since the last told run (a map that broke, an
# owner now in another workgroup) is told, logged and counted as above, and nothing else is told again. The flagged
# lines last told are kept in flagged, committed with the run. Runs with any flagged item count. Bookmarks are never
# held back. What owner.sh says on stderr is logged in route.log.
route_probe() {
  local routed why flagged rest fresh n log="$probe_dir/not-routed.log"
  grep -q '^\[key ' "$probe_run/out" 2>/dev/null || return 0
  if ! routed=$("$scripts/owner.sh" --route "$record" < "$probe_run/out" 2> "$probe_run/route-err"); then
    why=$(grep . "$probe_run/route-err" 2>/dev/null | tail -n 1 | cut -c 1-300)
    if [ "${1:-}" != check ]; then
      grep '^\[key ' "$probe_run/out" | sed "s/^/$(date -u +%Y-%m-%dT%H:%M:%SZ) router failed: /" >> "$log" 2>/dev/null
      probe_news="NOT ROUTED (the router failed: ${why:-no reason given}; hand each [key ...] line to its owner with role-message.sh, and never report one to the user as your own news; they are also in $log):
$probe_news"
    fi
    probe_why="${probe_counted:+$probe_why; }routing: $why (see $log)"
    count_probe_failure
    return 0
  fi
  if [ -s "$probe_run/route-err" ]; then
    sed "s/^/$(date -u +%Y-%m-%dT%H:%M:%SZ) /" "$probe_run/route-err" >> "$probe_dir/route.log" 2>/dev/null
    tail -n 500 "$probe_dir/route.log" > "$probe_dir/route.log.tmp" 2>/dev/null && mv -f "$probe_dir/route.log.tmp" "$probe_dir/route.log"
  fi
  flagged=$(printf '%s\n' "$routed" | grep -E '^NOT (ROUTED|FORWARDED) \(') || flagged=""
  probe_flagged=$flagged probe_flagged_set=1
  if [ "${1:-}" = check ]; then
    # Only what was not flagged when this output was last told.
    fresh=$(printf '%s\n' "$flagged" | grep -vxF -f "$probe_dir/flagged" 2>/dev/null | grep .) || fresh=""
    [ -s "$probe_dir/flagged" ] || fresh=$flagged
    if [ -n "$fresh" ]; then
      printf '%s\n' "$fresh" | sed "s/^/$(date -u +%Y-%m-%dT%H:%M:%SZ) /" >> "$log" 2>/dev/null
      tail -n 1000 "$log" > "$log.tmp" 2>/dev/null && mv -f "$log.tmp" "$log"
      probe_news=$fresh
    fi
  else
    rest=$(printf '%s\n' "$routed" | grep -vE '^NOT (ROUTED|FORWARDED) \(') || rest=""
    if [ -n "$flagged" ]; then
      printf '%s\n' "$flagged" | sed "s/^/$(date -u +%Y-%m-%dT%H:%M:%SZ) /" >> "$log" 2>/dev/null
      tail -n 1000 "$log" > "$log.tmp" 2>/dev/null && mv -f "$log.tmp" "$log"
    fi
    probe_news=$(printf '%s' "$rest" | head -c "$probe_out_max")
    if [ "$(printf '%s' "$rest" | wc -c)" -gt "$probe_out_max" ]; then
      printf '%s\n' "$routed" > "$probe_dir/last-output"
      probe_news="$probe_news
(cut at $probe_out_max bytes; the whole output is in $probe_dir/last-output)"
    fi
    if [ -n "$flagged" ]; then probe_news="$flagged${probe_news:+
$probe_news}"; fi
  fi
  why=$(grep '^not routed [0-9]*: ' "$probe_run/route-err" 2>/dev/null | tail -n 1 | cut -c 1-300)
  if [ -z "$why" ] && [ -n "$flagged" ]; then
    n=$(printf '%s\n' "$flagged" | grep -c .)
    why="$n item(s) not forwarded: their owners are outside this role's workgroup"
  fi
  if [ -n "$why" ]; then
    probe_why="${probe_counted:+$probe_why; }routing: $why (each kept in $log)"
    count_probe_failure
  elif [ -z "$probe_counted" ]; then
    rm -f "$probe_dir/failures"
  fi
}
commit_probe() {
  local f
  [ -n "$probe_run" ] || return 0
  if [ -n "$probe_told" ]; then printf '%s\n' "$probe_told" > "$probe_dir/told"; fi
  if [ -n "$probe_flagged_set" ]; then
    if [ -n "$probe_flagged" ]; then printf '%s\n' "$probe_flagged" > "$probe_dir/flagged"; else rm -f "$probe_dir/flagged"; fi
  fi
  if [ -n "$probe_alert" ]; then printf '%s\n' "$probe_why" > "$probe_dir/alerted"; fi
  if [ -n "$probe_commit" ]; then
    for f in "$probe_run/stage"/* "$probe_run/stage"/.[!.]*; do
      if [ -e "$f" ]; then mv -f "$f" "$probe_dir/bookmarks/"; fi
    done
  fi
  rm -rf "$probe_run"
  probe_run=""
}

select_worker_probe() {
  if [ "$runtime" != claude ]; then
    probe=$worker_probe
    [ -n "$(cd "$cwd" && "$scripts/waiting.sh" --workers)" ]
  elif [ -n "$scan_state" ] && ! [[ $scan_state =~ $reports_by_transcript ]]; then
    # The state was read, so no worker is Codex's or agy's either.
    return 1
  elif { grep -qE '"(reportTransport|spawnerProvider)"[[:space:]]*:[[:space:]]*"(transcript|codex)"' "$holders"/workers/*.json 2>/dev/null &&
    [ -n "$(cd "$cwd" && "$scripts/waiting.sh" --transcript-workers)" ]; } ||
    { grep -qE '"provider"[[:space:]]*:[[:space:]]*"agy"' "$holders"/workers/*.json 2>/dev/null &&
      [ -n "$(cd "$cwd" && "$scripts/waiting.sh" --agy-workers)" ]; }; then
    probe=$worker_probe
  else
    probe=$codex_probe
    grep -qE '"provider"[[:space:]]*:[[:space:]]*"codex"' "$holders"/workers/*.json 2>/dev/null &&
    [ -n "$(cd "$cwd" && "$scripts/waiting.sh" --codex-workers)" ]
  fi
}

# Sets last to when the probe with state folder $1 last ran, in epoch seconds.
probe_last() {
  last=""
  { read -r last < "$1/last"; } 2>/dev/null || true
  case $last in '' | *[!0-9]*) last=0 ;; esac
}
# Queues probe $1, with state folder $2, in sources: the one that ran longest ago first.
queue_probe() {
  local i=0
  probe_last "$2"
  while [ "$i" -lt "${#sources[@]}" ] && [ "${ran[$i]}" -le "$last" ]; do i=$((i + 1)); done
  sources=(${sources[@]+"${sources[@]:0:$i}"} "$1" ${sources[@]+"${sources[@]:$i}"})
  ran=(${ran[@]+"${ran[@]:0:$i}"} "$last" ${ran[@]+"${ran[@]:$i}"})
}
# Whether a worker record could be this role's, read from the files: each names the project whose Anderton started it, and
# one that names another project, or the repository's role, is never a project's. waiting.sh decides which are.
may_have_workers() {
  local f
  case $mailbox_scope in '' | *[!A-Za-z0-9:./_-]*) return 0 ;; esac
  for f in "$holders"/workers/*.json; do
    [ -f "$f" ] || continue
    read_text "$f" || return 0
    [[ $text =~ $spawner_scope_field ]] && [ "${BASH_REMATCH[2]}" != "$mailbox_scope" ] || return 0
  done
  return 1
}
# True when the probe $source is known to find nothing, so it need not run. A run after failed ones ends their count.
nothing_to_tell() {
  [ ! -e "$probe_dir/failures" ] || return 1
  case $source in
    finished) ! may_have_workers ;;
    # claude-worker.py long-subagents takes a transcript unwritten for an hour as one of a sub-agent not at work.
    subagents) [ -z "$(find "$subagent_dir" -maxdepth 1 -name 'agent-*.jsonl' -mmin -61 2>&1)" ] ;;
    *) return 1 ;;
  esac
}
spawner_scope_field='"spawnerScope"[[:space:]]*:[[:space:]]*(null|"([^"]*)")'

# Sets scan_state to everything waiting.sh --blocked decides by for a Claude holder: the blocked background sessions, every
# claim, worker record, hold and permission request, every registry entry, and which of the processes they name still
# run. It starts no process, except to list the background sessions once they are due. False where something no file here
# shows decides too: an agy pane, a Codex daemon, a transcript of a blocked background session.
scan_inputs() {
  local f t
  scan_state=""
  # Without /proc, whether a process is still the same one takes a ps each, which is what a scan costs.
  [ "$runtime" = claude ] && proc_table || return 1
  if command -v claude >/dev/null 2>&1; then
    if list_blocked_agents; then [ "$blocked_agents" = '[]' ] || return 1; else scan_state=unlisted; fi
  fi
  for f in "$holders"/*.json "$holders"/workers/*.json "$holders"/workers/*.held "$holders"/requests/*.json "$sessions"/*.json; do
    [ -f "$f" ] || continue
    read_text "$f" || read_failed
    if [[ $text =~ $other_provider ]]; then return 1; fi
    case $f in "$sessions"/*)
      if [[ $text =~ $waits_on_person ]]; then
        # Listed only once it has a transcript.
        if [[ $text =~ $session_id_field ]]; then
          for t in "$home"/projects/*/"${BASH_REMATCH[1]}".jsonl; do if [ -e "$t" ]; then scan_state+=$t; fi; done
        fi
      else
        # What it does and since when decides nothing while it waits on no one, and changes with every turn.
        while [[ $text =~ $passing_field ]]; do text=${text/"${BASH_REMATCH[0]}"/}; done
      fi
    esac
    scan_state+="$f $text"
    while [[ $text =~ $pid_field ]]; do
      text=${text#*"${BASH_REMATCH[0]}"}
      if proc_stat "${BASH_REMATCH[2]}"; then scan_state+=" ${proc_fields[19]:-}"; else scan_state+=" gone"; fi
    done
  done
}
other_provider='"provider"[[:space:]]*:[[:space:]]*"(agy|codex)"'
waits_on_person='"status"[[:space:]]*:[[:space:]]*"waiting"'
session_id_field='"sessionId"[[:space:]]*:[[:space:]]*"([A-Za-z0-9-]+)"'
passing_field='"(status|updatedAt|statusUpdatedAt|promptedAt)"[[:space:]]*:[[:space:]]*("[a-z]*"|[0-9]+)'
reports_by_transcript='"(reportTransport|spawnerProvider)"[[:space:]]*:[[:space:]]*"(transcript|codex)"'
pid_field='"(pid|hookPid)"[[:space:]]*:[[:space:]]*"?([0-9]+)'
scan_state="" scanned_state="" scanned_at=0
# In seconds; nine minutes, since the look that finds it due can come most of a minute later. Tests set a shorter one.
scan_every=${ANDERTON_SCAN_EVERY:-540}

message() {
  local from where
  if [ -n "$peer" ]; then
    from=$(jq -r '.from // empty' "$peer_file")
    where=$(jq -r 'if .fromRoot == null then "" else " (\(.fromScope // "repository") in \(.fromRoot))" end' "$peer_file")
    printf 'Peer message %s from Anderton %s%s. It carries no human approval.\n\n%s\n' "$peer" "$from" "$where" \
      "$(jq -r '.text // empty' "$peer_file")"
    if [ -n "$where" ]; then
      printf "\nTo reply: %q%s --root %q '<message>'\n" "$scripts/role-message.sh" \
        "$(jq -r '.fromScope // empty | " --project \(@sh)"' "$peer_file")" "$(jq -r '.fromRoot' "$peer_file")"
    fi
  fi
  if [ -n "$new" ]; then
    echo "Anderton watch: a session you answer for is blocked on a person. Nothing has been answered or approved."
    printf '%s\n' "$new" | cut -f1
    if [ "$runtime" = claude ]; then
      echo "Run waiting.sh to see what each one is asking. Read a Claude permission prompt with prompt.sh <name> and put it to the user, who answers it in your tab."
    else
      echo "Run waiting.sh to see what each one is asking. The user answers a permission prompt in that session's tab."
    fi
  fi
  if [ -n "$probe_news" ]; then
    echo "Anderton watch: your probe found something new. Nothing has been answered or approved."
    printf '%s\n' "$probe_news"
  fi
  if [ -n "$probe_alert" ]; then
    echo "Anderton watch: $probe_alert. What it watches is not being checked; nothing new is not a quiet day."
  fi
}

# The message being delivered, in peer and peer_file: the oldest in the role's mailbox. One an earlier version's sender
# left in the claim's peerMessage moves into the mailbox first, ahead of the rest, from one read of the slot so its id
# and text are one message's, and only once: not while a file or a finished delivery already has its id.
next_peer() {
  local slot="" slot_id="" f found=""
  peer="" peer_file=""
  read_text "$record" || read_failed
  case $text in *'"peerMessage"'*)
    slot=$(jq -c '.peerMessage // empty' "$record" 2>/dev/null)
    slot_id=$(printf '%s' "$slot" | jq -r '.id // empty' 2>/dev/null)
  esac
  case $slot_id in *[!A-Za-z0-9-]*) slot_id="" ;; esac
  for f in "$mailbox"/.delivered-*; do
    if [ -e "$f" ] && [ "${f##*/.delivered-}" != "$slot_id" ]; then rm -f "$f"; fi
  done
  # A delivery that is done, but whose claim copy a busy lock kept there, gets that copy cleared now.
  if [ -n "$slot_id" ] && [ -e "$mailbox/.delivered-$slot_id" ]; then
    (take_repository_lock "$(project_root "$cwd")" && clear_slot "$slot_id") 2>/dev/null || true
    jq -e --arg id "$slot_id" '.peerMessage.id == $id' "$record" >/dev/null 2>&1 || rm -f "$mailbox/.delivered-$slot_id"
  elif [ -n "$slot_id" ]; then
    for f in "$mailbox"/[0-9]*-"$slot_id".json; do
      if [ -f "$f" ]; then found=1; fi
    done
    if [ -z "$found" ] && mkdir -p "$mailbox" && printf '%s\n' "$slot" > "$mailbox/.incoming-$slot_id"; then
      mv -f "$mailbox/.incoming-$slot_id" "$mailbox/0000000000000000000-$slot_id.json"
    fi
  fi
  peer_file=$(mailbox_head "$mailbox")
  [ -n "$peer_file" ] || return 0
  peer=$(jq -r '.id // empty' "$peer_file" 2>/dev/null)
  case $peer in
    '' | *[!A-Za-z0-9-]*)
      # Unreadable, it would hold every message behind it; it is kept aside, not deleted.
      mv -f "$peer_file" "$mailbox/.unreadable-${peer_file##*/}"
      peer="" peer_file=""
      ;;
  esac
}

# finish_peer <id> [locked]: its delivery is done. The file goes only now; the claim's copy is cleared under the
# repository lock, which a caller holding it says, and when the lock cannot be had the next pass tries again.
finish_peer() {
  local f
  for f in "$mailbox"/[0-9]*-"$1".json; do
    if [ -f "$f" ]; then mv -f "$f" "$mailbox/.delivered-$1"; fi
  done
  rm -f "$mailbox/.attempt-$1"
  if jq -e --arg id "$1" '.peerMessage.id == $id' "$record" >/dev/null 2>&1; then
    if [ -n "${2:-}" ]; then
      clear_slot "$1"
    else
      (take_repository_lock "$(project_root "$cwd")" && clear_slot "$1") 2>/dev/null || true
    fi
  fi
  jq -e --arg id "$1" '.peerMessage.id == $id' "$record" >/dev/null 2>&1 || rm -f "$mailbox/.delivered-$1"
}

clear_slot() {
  local updated
  jq -e --arg id "$1" '.peerMessage.id == $id' "$record" >/dev/null 2>&1 || return 0
  updated=$(mktemp "$record.XXXXXX") || return 1
  jq 'del(.peerMessage)' "$record" > "$updated" && mv -f "$updated" "$record"
}

# True when the head is to be delivered now. Its receipt in the transcript finishes it, whoever delivered it, an earlier
# version's watch included; one sent a minute ago with no receipt is sent again.
claude_peer_ready() {
  local attempt status=0
  case $claude_transcript in "$home"/projects/*/"$sid.jsonl") ;; *) return 1 ;; esac
  [ -r "$claude_transcript" ] || return 1
  attempt=$(cat "$mailbox/.attempt-$peer" 2>/dev/null)
  case $attempt in '' | *[!0-9]*) attempt=0 ;; esac
  "$scripts/claude-worker.py" peer-received "$claude_transcript" "$sid" "$peer" || status=$?
  if [ "$status" = 0 ]; then
    finish_peer "$peer"
    return 1
  fi
  [ "$attempt" != 0 ] || return 0
  [ "$status" = 3 ] && [ "$(( $(date +%s) - attempt ))" -ge 60 ]
}

mark_peer_attempt() {
  date +%s > "$mailbox/.attempt-$peer"
}

commit_blocked() {
  [ -n "$new" ] || return 0
  printf '%s\n' "$new" >> "$reported"
  tail -n "$reported_keep" "$reported" > "$reported.tmp" && mv "$reported.tmp" "$reported"
}

stage_delivery() {
  local staged id
  staged=$(mktemp -d "$holders/.notice.XXXXXX") || return 1
  if [ "$runtime" = agy ]; then
    id=$(new_claim_id) || return 1
    printf '%s\n' "$id" > "$staged/id"
    { printf 'Anderton notice %s.\n\n' "$id"; message; } > "$staged/message"
  else
    message > "$staged/message"
  fi
  printf '%s' "$peer" > "$staged/peer"
  printf '%s' "$new" > "$staged/blocked"
  if [ -n "$probe_run" ]; then
    printf '%s' "$probe_dir" > "$staged/probe-dir"
    printf '%s' "$probe_news" > "$staged/news"
    printf '%s' "$probe_told" > "$staged/told"
    printf '%s' "$probe_flagged" > "$staged/flagged"
    printf '%s' "$probe_flagged_set" > "$staged/flagged-set"
    printf '%s' "$probe_alert" > "$staged/alert"
    printf '%s' "$probe_why" > "$staged/why"
    printf '%s' "$probe_commit" > "$staged/commit"
    mv "$probe_run" "$staged/probe" || return 1
  fi
  mv "$staged" "$pending"
}

deliver_pending() {
  (
    take_repository_lock "$(project_root "$cwd")"
    still_holds_role || exit 1
    if [ "$runtime" = agy ]; then agy_hand_over || exit 1; else "$scripts/codex-worker.py" notice "$record" "$pending" || exit 1; fi
    if [ -s "$pending/peer" ]; then finish_peer "$(cat "$pending/peer")" locked; fi
  ) || return 1
  new=$(cat "$pending/blocked")
  commit_blocked || return 1
  if [ -d "$pending/probe" ]; then
    probe_run="$pending/probe"
    probe_dir=$(cat "$pending/probe-dir")
    probe_news=$(cat "$pending/news")
    probe_flagged=$(cat "$pending/flagged" 2>/dev/null) || probe_flagged=""
    probe_flagged_set=$(cat "$pending/flagged-set" 2>/dev/null) || probe_flagged_set=""
    # A notice staged before routing has no told file: its own words are what was told.
    probe_told=$(cat "$pending/told" 2>/dev/null) || probe_told=""
    if [ -z "$probe_told" ] && [ -n "$probe_news" ]; then probe_told=$(printf '%s' "$probe_news" | cksum); fi
    probe_alert=$(cat "$pending/alert")
    probe_why=$(cat "$pending/why")
    probe_commit=$(cat "$pending/commit")
    commit_probe
  fi
  rm -rf "$pending"
}

# A worker of this role blocking on a person mid-turn, and going back to work, to ANDERTON_EVENT_COMMAND (see emit_event
# in session-lib.sh): no hook fires inside a turn, and this watch runs while the holder is idle. Turn hooks own working
# and idle otherwise. A Codex worker has no registry status, so it reports none.
status_seen="$holders/$key.statuses"
registry_status() {
  [ -n "$1" ] || return 0
  case $(jq -r '.status // empty' "$sessions/$1.json" 2>/dev/null) in
    busy) echo working ;;
    idle) echo idle ;;
    waiting) echo waiting ;;
  esac
}
claim_id_field='"claimId"[[:space:]]*:[[:space:]]*"([A-Za-z0-9-]+)"'
emit_statuses() {
  local claim scope w name wsid st last statuses="" mine=""
  [ -n "${ANDERTON_EVENT_COMMAND:-}" ] || return 0
  read_text "$record" || read_failed
  if [[ $text =~ $claim_id_field ]]; then
    claim=${BASH_REMATCH[1]}
    for w in "$holders"/workers/*.json; do
      [ -f "$w" ] || continue
      read_text "$w" || read_failed
      case $text in *"$claim"*) mine=1 ;; esac
    done
    if [ -z "$mine" ] && [ ! -s "$status_seen" ]; then return 0; fi
  fi
  claim=$(jq -r '.claimId // empty' "$record" 2>/dev/null)
  scope=$(jq -r '.scope // empty' "$record" 2>/dev/null)
  [ -n "$claim" ] && [ -n "$scope" ] || return 0
  for w in "$holders"/workers/*.json; do
    [ -f "$w" ] || continue
    [ "$(jq -r '.spawnerClaimId // empty' "$w" 2>/dev/null)" = "$claim" ] || continue
    name=$(jq -r '.name // empty' "$w")
    wsid=$(jq -r '.claudeSession.id // .claudeLaunchId // .sessionId // empty' "$w")
    [ -n "$name" ] && [ -n "$wsid" ] || continue
    st=$(registry_status "$(session_pid "$wsid")")
    last=$(awk -v n="$name" '$1 == n { print $2 }' "$status_seen" 2>/dev/null)
    if [ "$st" = waiting ] && [ "$last" != waiting ]; then
      emit_event "$claim" "$scope" status "status=waiting" "worker=$name"
    elif [ "$last" = waiting ] && [ "$st" = working ]; then
      emit_event "$claim" "$scope" status "status=working" "worker=$name"
    fi
    statuses="$statuses$name ${st:-none}
"
  done
  printf '%s' "$statuses" > "$status_seen.tmp" 2>/dev/null && mv -f "$status_seen.tmp" "$status_seen"
}

custom_from="" custom_probe="" custom_every=""
# The blocked background sessions are listed once for every watch that looks within most of a tick.
whole_tick=${tick%%.*}
ANDERTON_AGENTS_MAX_AGE=$((${whole_tick:-0} * 2 / 3))
export ANDERTON_AGENTS_MAX_AGE
# The marks by which a look skips what the one before it found: the role confirmed, no restart, the state scanned, the
# probe read. new_look, at the start of each, drops them all unless the look before read everything it asked for, so
# that nothing is skipped on the strength of a read that failed.
ANDERTON_LOOK="$watcher.look"
export -n ANDERTON_LOOK
note_failed_reads
new_look() {
  if ! read_text "$ANDERTON_LOOK" || [ "$text" != ok ]; then
    role_confirmed="" role_not_restarted="" scanned_state="" custom_from=""
  fi
  { printf ok > "$ANDERTON_LOOK"; } 2>/dev/null || true
}
while new_look; still_holds_role; do
  if orphaned "$$" "$parent_pid"; then exit 0; fi
  # A restart in place can write its new start time after this watch began.
  if [ "$runtime" = claude ] && [ "$role_files" != "$role_not_restarted" ]; then
    restarted=$(claim_restart_state "$record") || restarted=""
    case $restarted in yes) rebind "$record" "$pid" || true ;; no) role_not_restarted=$role_files ;; *) read_failed ;; esac
  fi
  clock
  if [ "$runtime" != claude ] && [ "$((now_s - last_liveness_check))" -ge 60 ]; then
    last_liveness_check=$now_s
    if [ "$(claim_state "$record")" = gone ]; then exit 0; fi
  fi
  # Only the lock's holder watches: one whose helper was ended has lost it. Its file, removed or left naming a process
  # that is no watch, names it again. While it names an earlier version's running watch, which takes no OS lock, this one
  # neither scans nor tells, since waiting.sh confirms a watch by that file: one legacy_ours names is stopped here,
  # another runtime's is left for claim.sh, which ends its whole process group.
  holds_lock || exit 0
  named="" named_for="" named_start=""
  { read -r named named_for _ named_start <"$watcher"; } 2>/dev/null
  if [ "$named" != "$$" ]; then
    if legacy_live "$named" "$named_start"; then
      if legacy_ours "$named" "$named_for"; then stop_legacy "$named" "$named_start" "$named_for"; else sleep "$tick"; fi
      continue
    fi
    publish_watch
  fi
  emit_statuses
  if { [ "$runtime" = codex ] || [ "$runtime" = agy ]; } && [ -d "$pending" ]; then
    now=$(cd "$cwd" 2>/dev/null &&
      ANDERTON_PENDING_PROBE_STAGE="$pending/probe/stage" ANDERTON_BLOCKER_BOOKMARKS="$holders/$key.codex-probe/bookmarks" \
        ANDERTON_WATCH_CLAIM="$record" "$scripts/waiting.sh" --blocked 2>/dev/null | grep '^=== ')
    # What a watch that lost the role, its lock or its file while waiting.sh ran found is not its to tell: waiting.sh,
    # unable to confirm the role, says only that. The loop's top names this watch again in its file, or ends it.
    still_holds_role || exit 0
    holds_lock || exit 0
    named_now=""; { read -r named_now _ <"$watcher"; } 2>/dev/null
    [ "$named_now" = "$$" ] || continue
    # The receipt stays with the message already submitted. Keep later blockers for the next message,
    # even if the user answers them in their pane while this receipt is still pending.
    new=$(printf '%s\n' "$now" | grep -vxF -f "$reported" -f "$pending/blocked" | grep .)
    if [ -n "$new" ]; then
      { cat "$blocked_backlog" 2>/dev/null; printf '%s\n' "$new"; } |
        sort -u > "$blocked_backlog.tmp" && mv -f "$blocked_backlog.tmp" "$blocked_backlog"
    fi
    deliver_pending
    sleep "$tick"
    continue
  fi
  # With nothing changed since the last scan its answer stands. One is made every scan_every seconds all the same, should
  # something scan_inputs does not read ever decide.
  scan_inputs || scan_state=""
  if [ -z "$scan_state" ] || [ "$scan_state" != "$scanned_state" ] || [ "$((now_s - scanned_at))" -ge "$scan_every" ]; then
    scanned_state=$scan_state scanned_at=$now_s
    # Whatever it says on stderr goes into the look's file, so an answer with a complaint is not a whole one either.
    complaints=$ANDERTON_LOOK
    [ -w "$complaints" ] || complaints=/dev/null
    answer=$(cd "$cwd" 2>/dev/null && ANDERTON_LOOK="$ANDERTON_LOOK" ANDERTON_WATCH_CLAIM="$record" \
      "$scripts/waiting.sh" --blocked 2>>"$complaints") || read_failed
    now=""
    while IFS= read -r line; do
      case $line in '=== '*) now="$now${now:+
}$line" ;; esac
    done <<< "$answer"
  fi
  still_holds_role || exit 0
  holds_lock || exit 0
  # A scan run while the file named another watch was not this one's to tell: waiting.sh confirms a watch by it.
  named_now=""; { read -r named_now _ <"$watcher"; } 2>/dev/null
  [ "$named_now" = "$$" ] || continue
  new=""
  if [ -n "$now" ] || [ -s "$blocked_backlog" ]; then
    new=$( { printf '%s\n' "$now"; cat "$blocked_backlog" 2>/dev/null; } | grep -vxF -f "$reported" | sort -u | grep .)
  fi
  next_peer
  if [ "$runtime" = claude ] && [ -n "$peer" ] && ! claude_peer_ready; then peer=""; fi
  probe_news="" probe_alert="" probe_run="" probe_told=""
  # A reporting probe ends this watch. Give the least recently run probe the first chance to wake it. A session already
  # blocked is told now: a probe can run for minutes, and the next watch runs the probes this one skipped.
  sources=() ran=()
  if [ -z "$new$peer" ]; then
    queue_probe codex "$holders/$key.codex-probe"
    queue_probe custom "$holders/$key.probe"
    if [ -n "$subagent_probe" ] && [ -d "$subagent_dir" ]; then queue_probe subagents "$holders/$key.subagent-probe"; fi
    queue_probe finished "$holders/$key.finished-probe"
  fi
  for source in ${sources[@]+"${sources[@]}"}; do
    if [ "$source" = subagents ]; then
      probe=$subagent_probe every=60 probe_dir="$holders/$key.subagent-probe"
    elif [ "$source" = finished ]; then
      probe=$finished_probe every=60 probe_dir="$holders/$key.finished-probe"
    elif [ "$source" = codex ]; then
      every=${tick%%.*} probe_dir="$holders/$key.codex-probe"
    else
      read_text "$record" || read_failed
      if [ "$text" != "$custom_from" ]; then
        # "<seconds> <command>" from one read, and only from one that succeeded; "0 " for a role without a probe.
        custom_probe=""
        if custom=$(jq -r 'if .probe.command then
            "\(.probe.every // 60 | if type == "number" then floor else 60 end) \(.probe.command)" else "0 " end' "$record" 2>/dev/null) &&
          [ -n "$custom" ]; then
          custom_every=${custom%% *} custom_probe=${custom#* } custom_from=$text
        else
          read_failed
        fi
      fi
      probe=$custom_probe every=$custom_every
      [ -n "$probe" ] || continue
      probe_dir="$holders/$key.probe"
    fi
    probe_last "$probe_dir"
    clock
    # The interval holds across watches, so a busy source wakes the holder at most once per interval.
    if [ "$((now_s - last))" -ge "${every:-60}" ] && { [ "$source" != codex ] || select_worker_probe; }; then
      # It counts as run, so it and the others come due as they would have.
      if nothing_to_tell && printf '%s\n' "$now_s" 2>/dev/null > "$probe_dir/last"; then continue; fi
      if [ "$source" = codex ]; then run_probe "$probe"; else ANDERTON_AGY_WATCH_CLAIM="" run_probe "$probe"; fi
      # A run can take minutes: what it found is this holder's to hear only if the role and the watch are still its.
      if ! still_holds_role || ! holds_lock || orphaned "$$" "$parent_pid"; then
        rm -rf "$probe_run"
        exit 0
      fi
      # And only if it is still the role's probe: a run of the one just replaced or removed tells nothing.
      if [ "$source" = custom ] && [ "$(jq -r '.probe.command // empty' "$record" 2>/dev/null)" != "$probe" ]; then
        rm -rf "$probe_run"
        rm -f "$probe_dir/failures" "$probe_dir/told"
        probe_news="" probe_alert="" probe_told=""
      fi
      if [ -n "$probe_news" ] || [ -n "$probe_repeat" ]; then
        if [ -n "$probe_news" ]; then route_probe; else route_probe check; fi
        # Routing can wait on other roles' locks: a probe replaced meanwhile tells nothing, and its bookmarks stay put.
        if [ "$source" = custom ] && [ "$(jq -r '.probe.command // empty' "$record" 2>/dev/null)" != "$probe" ]; then
          rm -rf "$probe_run"
          rm -f "$probe_dir/failures" "$probe_dir/told"
          probe_news="" probe_alert="" probe_told=""
        fi
      fi
      # Nothing to tell, so nothing a bookmark could pass unheard.
      if [ -n "$probe_news" ] || [ -n "$probe_alert" ]; then break; fi
      commit_probe
      probe_run=""
    fi
  done
  if [ -n "$new$peer$probe_news$probe_alert" ]; then
    if [ "$runtime" = codex ] || [ "$runtime" = agy ]; then
      # Staged once, then committed under the repository lock for the claim this watch serves once it has the notice;
      # the block and probe bookmarks advance only then, and until then it stays staged for the next pass.
      if stage_delivery; then
        rm -f "$blocked_backlog"
        deliver_pending
      fi
    else
      # No lock: the mailbox is this watch's alone to take from, so a busy repository only delays the next pass.
      still_holds_role || exit 0
      if [ -n "$peer" ]; then mark_peer_attempt; fi
      message >&2
      commit_blocked
      commit_probe
      exit 2
    fi
  fi
  clock
  if [ "$runtime" = claude ] && [ "$((now_s - started))" -ge "$renew" ]; then
    echo "Anderton watch: renewing before Claude Code's time limit on this watch. Nothing is new; end your turn and it starts again." >&2
    exit 2
  fi
  sleep "$tick"
done
exit 0
