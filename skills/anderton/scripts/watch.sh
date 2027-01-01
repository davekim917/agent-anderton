#!/usr/bin/env bash
# The plugin's Stop hook, which Claude Code runs in the background in every session. In a session holding an
# Anderton role, the repository's or a named project's, it keeps running, and exits 2 when a session that role
# answers for newly blocks on a person: Claude Code then wakes the holder with this script's stderr, and the next
# Stop runs it again. It only reports. waiting.sh --blocked decides what counts as blocked and which role answers
# for it, and nothing here can answer a prompt. When the role's claim names a probe (claim.sh --probe), it also runs
# that probe on its interval and wakes the holder with whatever it prints, or after ANDERTON_PROBE_FAILURES (default
# 3) failed runs in a row with "probe failing". Anywhere else, and on any failure, it exits 0 and prints nothing.
# --claude-resume is the same watch, run by the SessionStart hook of a resumed or restarted session, so an idle holder
# is watched again without waiting for its next turn to end, and of one started as a copy of another ("fork"), which is
# how Claude Code moves a conversation into the background: the role follows it (follow_conversation).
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

# A different conversation in the same agy belongs to a sibling while the claim's own lock is open.
# Inbox access also requires both conversation IDs when the process has multiple conversations open.
agy_conversation_conflicts() {
  local claim_conv
  claim_conv=$(jq -r '.agyConversation // empty' "$1" 2>/dev/null)
  if [ "${3:-}" = inbox ] && { [ -z "$claim_conv" ] || [ -z "$2" ]; } &&
    [[ $(agy_presence_ids "$ANDERTON_AGY_PID" "$(jq -r '.agyHome // empty' "$1" 2>/dev/null)" | sort -u) == *$'\n'* ]]; then
    return 0
  fi
  [ -n "$claim_conv" ] && [ -n "$2" ] && [ "$2" != "$claim_conv" ] &&
    agy_holds_conversation "$ANDERTON_AGY_PID" "$(jq -r '.agyHome // empty' "$1" 2>/dev/null)" "$claim_conv"
}

# --agy-listen <claim> [--ack <id>]: an agy Anderton's inbox listener, which that agy runs as one of its own background
# tasks. It waits for the role's watch to stage a notice, offers it by printing it and ends; agy then hands what it
# printed to the conversation, waking it if idle, and leaves the input box alone. Its output ends with the command that
# starts the next listener, carrying --ack and the notice's id, which only an agy that read the output can give: the
# watch commits a notice only when a listener started with its id (a receipt in the pending notice, received-<id>).
# Until then it stays staged, and a listener finding it offered by one that has ended offers it again: delivery is at
# least once. Each listener registers in a file of its own (agy_listener_file plus its pid), with its pid, start time
# and conversation, one per line, and takes no lock.
agy_listen() {
  local record=$1 ack=${2:-} key sid claim_id conv pending role id text offer by other inbox_refusal n=0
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
  inbox_refusal="This conversation does not hold the inbox for $role. Do not start this listener again."
  if agy_conversation_conflicts "$record" "$conv" inbox; then
    echo "$inbox_refusal"
    return 0
  fi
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
      if agy_conversation_conflicts "$record" "$conv" inbox; then
        echo "$inbox_refusal"
        return 0
      fi
      # While /swarm runs, herdr can report a worker's conversation alongside the claim's still-open one.
      if [ -n "$conv" ] && [ -n "${agy_session:-}" ] && [ "$agy_session" != "$conv" ] &&
        ! agy_holds_conversation "$ANDERTON_AGY_PID" "$(jq -r '.agyHome // empty' "$record" 2>/dev/null)" "$conv"; then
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
agy_turn_state() {
  local conv=$1 log
  case $conv in '' | *[!A-Za-z0-9-]*) return 1 ;; esac
  log="$HOME/.gemini/antigravity-cli/brain/$conv/.system_generated/logs/transcript_full.jsonl"
  [ -r "$log" ] || return 1
  jq -rnR 'reduce (inputs | fromjson? | objects) as $e ({id: "", kind: ""};
    if $e.type == "USER_INPUT" then
      (($e.step_index // "" | tostring) + "@" + ($e.created_at // "" | tostring)) as $tid |
      if $tid != "@" and ($e.content | type == "string") and ($e.content | test("\\S")) then
        {id: $tid, kind: "human"}
      else . end
    elif $e.type == "SYSTEM_MESSAGE" then
      .kind = "auto"
    else . end) | "\(.id)\u001f\(.kind)"' "$log" 2>/dev/null
}
agy_stop() {
  local payload=$1 conv r f turn_id
  conv=$(jq -r '.conversationId // empty' <<< "$payload" 2>/dev/null)
  [ -n "$conv" ] && [ -n "${ANDERTON_AGY_PID:-}" ] || return 0
  [ "$(jq -r '.executionNum // 0' <<< "$payload" 2>/dev/null)" = 0 ] || return 0
  [ -w "$holders" ] || return 0
  for r in "$holders"/*.json; do
    [ -f "$r" ] && [ "$(record_provider "$r")" = agy ] || continue
    jq -e --arg pid "$ANDERTON_AGY_PID" --arg pane "${HERDR_PANE_ID:-}" --arg conv "$conv" '
      (.agyPid | tostring) == $pid or (.pane == $pane and .agyConversation == $conv)' "$r" >/dev/null 2>&1 || continue
    caller_matches_claim "$r" || continue
    agy_conversation_conflicts "$r" "$conv" && continue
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
    if jq -e '(.probe.command // "") != ""' "$r" >/dev/null 2>&1; then
      turn_id=""
      IFS=$'\x1f' read -r turn_id _ <<EOF
$(agy_turn_state "$conv" || true)
EOF
      [ -z "$turn_id" ] || oneshot_timer_lock "$r" "agy:${conv:-unknown}:$turn_id"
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

# --agy-timer-gate: agy's PreToolUse hook on schedule (registered under agent-anderton-agy-inbox). When this agy
# conversation holds an Anderton role whose claim has a --probe, refuses recurring CronExpression schedules
# unconditionally, and requires an active, unlocked human USER_INPUT turn for one-shot DurationSeconds schedules
# (refusing missing/unreadable logs, SYSTEM_MESSAGE wakes, and turns locked by Stop). Never prints "allow"; outputs
# only {} or deny.
agy_timer_gate() {
  local payload=$1 tool conv cron_expr r turn_id="" last_kind=""
  tool=$(jq -r '.toolCall.name // empty' <<< "$payload" 2>/dev/null)
  [ "$tool" = schedule ] || return 0
  conv=$(jq -r '.conversationId // empty' <<< "$payload" 2>/dev/null)
  cron_expr=$(jq -r '.toolCall.args.CronExpression // empty' <<< "$payload" 2>/dev/null)
  [ -n "${ANDERTON_AGY_PID:-}" ] || return 0
  for r in "$holders"/*.json; do
    [ -f "$r" ] && [ "$(record_provider "$r")" = agy ] || continue
    jq -e --arg pid "$ANDERTON_AGY_PID" --arg pane "${HERDR_PANE_ID:-}" --arg conv "$conv" '
      (.agyPid | tostring) == $pid or ($conv != "" and .pane == $pane and .agyConversation == $conv)' "$r" >/dev/null 2>&1 || continue
    caller_matches_claim "$r" || continue
    agy_conversation_conflicts "$r" "$conv" && continue
    jq -e '(.probe.command // "") != ""' "$r" >/dev/null 2>&1 || return 0
    if [ -n "$cron_expr" ]; then
      jq -nc --arg reason "Anderton self-polling timer blocked: $(claim_name "$r") already has a --probe, so watch.sh wakes you through your inbox listener. Recurring agy schedule timers (CronExpression) are forbidden on a probed role; add any missing source to the zero-token shell probe instead." \
        '{decision: "deny", reason: $reason}'
      return 0
    fi
    IFS=$'\x1f' read -r turn_id last_kind <<EOF
$(agy_turn_state "$conv" || true)
EOF
    if [ -z "$turn_id" ] || [ "$last_kind" != human ] || oneshot_timer_locked "$r" "agy:${conv:-unknown}:$turn_id"; then
      jq -nc --arg reason "Anderton self-polling timer blocked: $(claim_name "$r") already has a --probe. One-shot agy schedule timers (DurationSeconds) are permitted only during an active human turn and are refused on autonomous, timer, or watch turns without a new human message; put periodic checks in the zero-token shell probe instead." \
        '{decision: "deny", reason: $reason}'
      return 0
    fi
    return 0
  done
}
if [ "${1:-}" = --agy-timer-gate ]; then
  out=$(agy_timer_gate "$(cat)" 2>/dev/null) || out=""
  [ -n "$out" ] || out='{}'
  printf '%s\n' "$out"
  exit 0
fi

# --claude-compact: Claude Code SessionStart (matcher: compact) hook. When the compacted session holds an Anderton role,
# prints a concise post-compaction instruction pointing at the authoritative SQLite handoff store and live worker list.
claude_compact_hint() {
  local payload=$1 sid cwd p r line
  sid=$(jq -r '.session_id // empty' <<< "$payload" 2>/dev/null) || return 0
  cwd=$(jq -r '.cwd // empty' <<< "$payload" 2>/dev/null) || return 0
  [ -n "$sid" ] && [ -n "$cwd" ] || return 0
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    p=$(jq -r '.pid // empty' "$r" 2>/dev/null)
    [ -n "$p" ] || continue
    if [ "$(jq -r '.sessionId // empty' "$sessions/$p.json" 2>/dev/null)" = "$sid" ] && is_holder "$sessions/$p.json" "$r"; then
      line=$(handoff_line "$r" 2>/dev/null || true)
      printf 'Anderton post-compaction: context was compacted. Run %q show (and %q --workers) before acting on compacted summaries; the SQLite handoff store is authoritative.\n' \
        "$anderton_scripts/handoff.sh" "$anderton_scripts/waiting.sh"
      [ -z "$line" ] || printf '%s\n' "$line"
      return 0
    fi
  done <<EOF
$(project_holders "$(project_root "$cwd")")
EOF
}
if [ "${1:-}" = --claude-compact ]; then
  claude_compact_hint "$(cat)" 2>/dev/null || true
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

watch_script_path="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
watch_script_start_fp=""
watch_script_fp() {
  python3 -c 'import os, sys
try:
    st = os.stat(sys.argv[1])
    print(f"{st.st_dev}:{st.st_ino}:{st.st_mtime_ns}:{st.st_size}")
except OSError:
    pass' "$watch_script_path"
}
watch_script_changed() {
  local cur
  [ -n "${watch_script_start_fp:-}" ] || return 1
  cur=$(watch_script_fp)
  [ -n "$cur" ] && [ "$cur" != "$watch_script_start_fp" ]
}

runtime=claude
codex_watch_gen="" agy_watch_gen="" agy_holder_identity=""
if [ "${1:-}" = --codex ]; then
  runtime=codex
  record=$2
  [ -f "$record" ] && [ "$(record_provider "$record")" = codex ] || exit 0
  sid=$(jq -r '.sessionId // empty' "$record") || exit 0
  cwd=$(jq -r '.dir // empty' "$record") || exit 0
  codex_watch_gen=$(jq -r '.watchGeneration // empty' "$record" 2>/dev/null) || exit 0
  watch_script_start_fp=$(watch_script_fp)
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
  # The claim this watch serves, read once, so its pane, socket, claim id and watchGeneration are one claim's: a
  # take-over or re-claim writes another identity or generation into the record.
  snapshot=$(jq -c '{claimId, agyPid, agyStart, pane, socket, sessionId, dir, watchGeneration}' "$record") || exit 0
  agy_holder_identity=$(printf '%s' "$snapshot" | jq -c '[.claimId, .agyPid, .agyStart, .pane, .socket]') || exit 0
  agy_watch_gen=$(printf '%s' "$snapshot" | jq -r '.watchGeneration // empty') || exit 0
  watch_script_start_fp=$(watch_script_fp)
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
  rebind() { # rebind <record> [pid]: as this session, run by that process; true once it holds the role, and sets moved
    # to what the holder is to hear when this very call moved it here from another session (claim.sh exits 10)
    local p scope args said status=0
    moved=""
    p=${2:-$(session_pid "$sid")}
    [ -n "$p" ] || return 1
    scope=$(jq -r '.scope // empty' "$1" 2>/dev/null) || return 1
    args=(--rebind)
    if [ -n "$scope" ]; then args+=(--project "$scope"); fi
    said=$(cd "$cwd" && CLAUDE_CODE_SESSION_ID="$sid" CLAUDE_PID="$p" "$(dirname "$0")/claim.sh" "${args[@]}" 2>/dev/null) || status=$?
    case $status in 0) ;; 10) moved=$said ;; *) return 1 ;; esac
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
  # Claude Code moved the holder's conversation into this session: the role comes with it, and the first thing this session
  # hears says so. Asked as such a session starts, and at each turn's end of a background session, should that hook not
  # have run. The record of the move is in the old transcript by then, or moments later.
  follow_conversation() {
    local claims=() r tries=1 found=""
    moved=""
    while IFS= read -r r; do [ -z "$r" ] || claims+=("$r"); done <<EOF
$(project_holders "$(project_root "$cwd")")
EOF
    [ "${#claims[@]}" -gt 0 ] || return 1
    [ -z "$resumed" ] || tries=5
    while :; do
      r=$("$anderton_scripts/claude-worker.py" continued-claims "$home" "$sid" "${claims[@]}" 2>/dev/null | head -n 1)
      if [ -n "$r" ]; then
        # As the process this hook runs in: another can run the same session.
        if rebind "$r" "$hook_pid" || [ -n "$moved" ]; then break; fi
        # Refused, as while another call holds the repository's lock: tried again here, since an idle session has no next
        # turn that would.
        if [ -z "$found" ]; then found=1 tries=5; fi
      fi
      tries=$((tries - 1))
      [ "$tries" -gt 0 ] || return 1
      sleep "${ANDERTON_FOLLOW_WAIT:-2}"
    done
    [ -n "$moved" ] || return 1
    printf '%s\n' "$moved" >&2
  }
  if [ -z "$record" ] && { [ "$(printf '%s' "$input" | jq -r '.source // empty' 2>/dev/null)" = fork ] ||
    { [ -z "$resumed" ] && [ "$(jq -r '.kind // empty' "$sessions/${hook_pid:-0}.json" 2>/dev/null)" = bg ]; }; }; then
    if follow_conversation; then exit 2; fi
  fi
  # The same session resumed twice runs as two processes, and only one of them holds the role.
  if [ -n "$resumed" ] && [ -n "$record" ] && [ "$pid" != "$hook_pid" ]; then exit 0; fi
  emit_turn idle "$sid" "$cwd" >/dev/null 2>&1
  if [ -z "$record" ]; then
    [ -z "$resumed" ] || exit 0
    watch_claude_worker
    exit $?
  fi
  if [ -z "$resumed" ] && jq -e '(.probe.command // "") != ""' "$record" >/dev/null 2>&1; then
    cl_turn_id=""
    IFS=$'\x1f' read -r cl_turn_id _ <<EOF
$(claude_turn_state "$claude_transcript" || true)
EOF
    [ -z "$cl_turn_id" ] || oneshot_timer_lock "$record" "claude:${sid:-unknown}:$cl_turn_id"
  fi
fi
still_owns_claim() {
  case $runtime in
    agy) [ "$(jq -c '[.claimId, .agyPid, .agyStart, .pane, .socket]' "$record" 2>/dev/null)" = "$agy_holder_identity" ] ;;
    codex) caller_matches_claim "$record" ;;
    # A no is asked twice: one read that fails says no too, and this ends the watch.
    *) is_holder "$reg" "$record" || is_holder "$reg" "$record" ;;
  esac
}
claim_lost() {
  ! still_owns_claim
}
watch_gen_current() {
  case $runtime in
    agy) [ "$(jq -r '.watchGeneration // empty' "$record" 2>/dev/null)" = "$agy_watch_gen" ] ;;
    codex) [ "$(jq -r '.watchGeneration // empty' "$record" 2>/dev/null)" = "$codex_watch_gen" ] ;;
    *) return 0 ;;
  esac
}
still_holds_role() {
  still_owns_claim && watch_gen_current
}
# True when a same-holder re-claim bumped watchGeneration AND a verified replacement watch for this claim and new
# generation is already live and queued on .watch.next (holding its .watch.flock wait). Keeps this daemon alive if the
# replacement failed before opening .watch.flock.
handoff_ready() {
  local next_pid="" next_start="" gen_pid="" gen_val="" cur_gen=""
  if [ "$runtime" != agy ] && [ "$runtime" != codex ]; then return 1; fi
  ! watch_gen_current || return 1
  { read -r next_pid next_start < "$watcher.next"; } 2>/dev/null || return 1
  [ -n "$next_pid" ] && [ "$next_pid" != "$$" ] || return 1
  watch_pid_matches_claim "$next_pid" "$next_start" "$record" "$runtime" || return 1
  { read -r gen_pid gen_val < "$watcher.next.gen"; } 2>/dev/null || return 1
  cur_gen=$(jq -r '.watchGeneration // empty' "$record" 2>/dev/null)
  [ "$gen_pid" = "$next_pid" ] && [ -n "$cur_gen" ] && [ "$gen_val" = "$cur_gen" ]
}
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
digest_dir="$holders/$key.digest"
# Per holder: an earlier holder's last pass must not record a block this holder has not heard about.
reported="$holders/$key.$pid.reported"
reported_keep=200
tick=${ANDERTON_WATCH_TICK:-30}
# Claude Code ends this hook at the timeout hooks.json gives it, and only the holder's next Stop starts it again, so a
# role that hears nothing that long would stop being watched without a word. The watch wakes the holder a day early.
limit=$(jq -r '.hooks.Stop[0].hooks[0].timeout // empty' "$(dirname "$0")/../../../hooks/hooks.json" 2>/dev/null)
case $limit in '' | *[!0-9]*) limit=1209600 ;; esac
renew=${ANDERTON_WATCH_RENEW:-$((limit - 86400))}
started=$(date +%s)
last_liveness_check=0
mkdir -p "$holders" 2>/dev/null || exit 0
[ -w "$holders" ] || exit 0
# Who the watch serves: for agy, the claim's session and the agy process holding it, from the identity read once at its
# start, so a resumed process's watch waits for the ended process's watch to leave rather than leaving itself.
watch_for=$pid
if [ "$runtime" = agy ]; then watch_for="$pid@$(printf '%s' "$agy_holder_identity" | jq -r '.[1]')"; fi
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
named, token, watch_gen = sys.argv[9], sys.argv[10], sys.argv[11]
fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
next_lock_fd = os.open(named + ".next.lock", os.O_RDWR | os.O_CREAT, 0o600)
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
    fcntl.flock(next_lock_fd, fcntl.LOCK_EX)
    try:
        with open(named + ".next." + str(watch), "w") as f:
            f.write(token + "\n")
        os.replace(named + ".next." + str(watch), named + ".next")
        if watch_gen:
            with open(named + ".next.gen." + str(watch), "w") as f:
                f.write(str(watch) + " " + watch_gen + "\n")
            os.replace(named + ".next.gen." + str(watch), named + ".next.gen")
    finally:
        fcntl.flock(next_lock_fd, fcntl.LOCK_UN)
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
    fcntl.flock(next_lock_fd, fcntl.LOCK_EX)
    try:
        try:
            with open(named + ".next") as f:
                if f.read() == token + "\n":
                    os.unlink(named + ".next")
                    try:
                        os.unlink(named + ".next.gen")
                    except OSError:
                        pass
        except OSError:
            pass
    finally:
        fcntl.flock(next_lock_fd, fcntl.LOCK_UN)
# Its pid first, then "locked", or why it stopped waiting: 4 once a newer watch waits, 3 once nothing can hear this one,
# 1 once it has gone, 5 at the end of a limited wait.
def stop(reason):
    try:
        os.write(1, (reason + "\n").encode())
    except OSError:
        pass
    sys.exit(0)
os.write(1, (str(os.getpid()) + "\n").encode())
if superseded():
    stop("4")
name_self()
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
  local monitor=0 line="" wgen=""
  [ "$runtime" = claude ] && [ "$parent_pid" != 0 ] && monitor=1
  if [ "$runtime" = agy ]; then wgen=$agy_watch_gen; elif [ "$runtime" = codex ]; then wgen=$codex_watch_gen; fi
  exec 7< <(exec python3 -c "$watch_lock_helper" "$watcher.flock" "$$" "$1" "$monitor" "$parent_pid" \
    "$watch_poll_ds" "$watch_grace_ds" "$watch_reap_ds" "$watcher" "$watch_token" "$wgen" 3>&2 2>/dev/null </dev/null)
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
# legacy_live <pid> <start>: true while that process, another than this one, runs watch.sh for this claim (verified by
# exact claim path for agy/codex so a stale .watch pointing to another role's watch never blocks takeover).
legacy_live() {
  local rt
  [ -n "$1" ] && [ "$1" != "$$" ] || return 1
  rt=$(recorded_runtime "$1")
  case $rt in
    agy | codex) watch_pid_matches_claim "$1" "$2" "$record" "$rt" ;;
    claude) process_start_matches "$1" "$2" ;;
    *) return 1 ;;
  esac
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
drop_watch_token() {
  drop_watch_next_token "$watcher" "$watch_token"
}
if claim_lost || handoff_ready; then exit 0; fi
wait_slice=0
if [ "$runtime" != claude ]; then
  wait_slice=$tick
  case ${wait_slice%%.*} in
    '' | *[!0-9]*) ;;
    *) [ "${wait_slice%%.*}" -le 2 ] || wait_slice=2 ;;
  esac
fi
until watch_lock "$wait_slice"; do
  if [ "$lock_status" != 5 ] || claim_lost || handoff_ready; then
    drop_watch_token
    exit 0
  fi
done
probe_pid=""
# A probe runs in its own process group, so a watch that ends must end it too; ending the helper frees the lock at once.
# Its file goes while it still holds the lock, so no later watch's can be the one removed.
trap '[ -z "$probe_pid" ] || kill -TERM "$probe_pid" 2>/dev/null
  ! declare -F cleanup_batch_probes >/dev/null 2>&1 || cleanup_batch_probes
  if [ -n "$lock_pid" ]; then
    { read -r named _ <"$watcher"; } 2>/dev/null && [ "$named" = "$$" ] && rm -f "$watcher"
    kill -TERM "$lock_pid" 2>/dev/null
  fi' EXIT
if claim_lost || handoff_ready; then exit 0; fi
publish_watch() {
  [ "$runtime" != agy ] || echo "$$" >"$watcher.agy-inbox"
  [ "$runtime" = claude ] || echo "$$" >"$watcher.gen"
  printf '%s %s %s %s\n' "$$" "$watch_for" "$parent_pid" "$(proc_start $$)" >"$watcher.tmp.$$" && mv -f "$watcher.tmp.$$" "$watcher"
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
  [ "$runtime" != agy ] || echo "$$" >"$watcher.agy-inbox"
  [ "$runtime" = claude ] || echo "$$" >"$watcher.gen"
  if (set -C; printf '%s %s %s %s\n' "$$" "$watch_for" "$parent_pid" "$(proc_start $$)" >"$watcher") 2>/dev/null; then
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
# The pull-request reports of its cloud workers, one GitHub request per repository each time.
printf -v cloud_probe 'ANDERTON_WATCH_CLAIM=%q ANDERTON_AGY_WATCH_CLAIM=%q %q sweep' "$record" \
  "${ANDERTON_AGY_WATCH_CLAIM:-}" "$scripts/cloud-worker.sh"
cloud_every=${ANDERTON_CLOUD_EVERY:-60}
case $cloud_every in '' | *[!0-9]*) cloud_every=60 ;; esac
probe_out_max=6000
probe_timeout=${ANDERTON_PROBE_TIMEOUT:-120}
fast_probe_timeout=${ANDERTON_FAST_PROBE_TIMEOUT:-15}
probe_fail_at=${ANDERTON_PROBE_FAILURES:-3}
max_batch_peers=${ANDERTON_MAX_BATCH_PEERS:-8}
case $max_batch_peers in '' | *[!0-9]* | 0) max_batch_peers=8 ;; esac
notice_max_bytes=${ANDERTON_NOTICE_MAX_BYTES:-24000}
case $notice_max_bytes in '' | *[!0-9]* | 0) notice_max_bytes=24000 ;; esac
coalesce_sec=${ANDERTON_COALESCE_SEC:-2}
if ! awk -v v="$coalesce_sec" 'BEGIN { exit !(v ~ /^[0-9]+([.][0-9]+)?$/ && v >= 0) }'; then coalesce_sec=2; fi
coalesce_enabled() { awk -v v="$coalesce_sec" 'BEGIN { exit !(v + 0 > 0) }'; }
probe_news="" probe_alert="" probe_why="" probe_run="" probe_commit="" probe_told="" probe_counted="" probe_repeat=""
probe_flagged="" probe_flagged_set="" probe_routed="" probe_prev_last=""
peers=() peer_files=() notice_body=""
batch_probe_sources=() batch_probe_dirs=() batch_probe_runs=() batch_probe_news=() batch_probe_tolds=()
batch_probe_flaggeds=() batch_probe_flagged_sets=() batch_probe_alerts=() batch_probe_whys=() batch_probe_commits=()
batch_probe_commands=() batch_probe_routed=() batch_probe_prev_lasts=() batch_probe_from_digest=()
digest_wake=0
reset_batch_probes() {
  batch_probe_sources=() batch_probe_dirs=() batch_probe_runs=() batch_probe_news=() batch_probe_tolds=()
  batch_probe_flaggeds=() batch_probe_flagged_sets=() batch_probe_alerts=() batch_probe_whys=() batch_probe_commits=()
  batch_probe_commands=() batch_probe_routed=() batch_probe_prev_lasts=() batch_probe_from_digest=()
}
restore_probe_run() {
  local r=$1 d=$2 prev=$3
  [ -z "$r" ] || rm -rf "$r"
  if [ -n "$d" ]; then
    if [ -n "$prev" ]; then
      printf '%s\n' "$prev" > "$d/last" 2>/dev/null || true
    else
      rm -f "$d/last" 2>/dev/null || true
    fi
  fi
}
cleanup_batch_probes() {
  local i=0
  while [ "$i" -lt "${#batch_probe_sources[@]}" ]; do
    if [ "${batch_probe_from_digest[$i]:-}" = 1 ]; then
      [ -z "${batch_probe_runs[$i]}" ] || rm -rf "${batch_probe_runs[$i]}"
    else
      restore_probe_run "${batch_probe_runs[$i]}" "${batch_probe_dirs[$i]}" "${batch_probe_prev_lasts[$i]}"
    fi
    i=$((i + 1))
  done
  reset_batch_probes
}
compact_batch_probes() {
  local idx
  local -a ks=() kd=() kr=() kn=() kt=() kf=() kfs=() ka=() kw=() kc=() kcmd=() kro=() kpl=() kfd=()
  for idx in "$@"; do
    ks+=("${batch_probe_sources[$idx]}")
    kd+=("${batch_probe_dirs[$idx]}")
    kr+=("${batch_probe_runs[$idx]}")
    kn+=("${batch_probe_news[$idx]}")
    kt+=("${batch_probe_tolds[$idx]}")
    kf+=("${batch_probe_flaggeds[$idx]}")
    kfs+=("${batch_probe_flagged_sets[$idx]}")
    ka+=("${batch_probe_alerts[$idx]}")
    kw+=("${batch_probe_whys[$idx]}")
    kc+=("${batch_probe_commits[$idx]}")
    kcmd+=("${batch_probe_commands[$idx]}")
    kro+=("${batch_probe_routed[$idx]}")
    kpl+=("${batch_probe_prev_lasts[$idx]}")
    kfd+=("${batch_probe_from_digest[$idx]}")
  done
  batch_probe_sources=(${ks[@]+"${ks[@]}"})
  batch_probe_dirs=(${kd[@]+"${kd[@]}"})
  batch_probe_runs=(${kr[@]+"${kr[@]}"})
  batch_probe_news=(${kn[@]+"${kn[@]}"})
  batch_probe_tolds=(${kt[@]+"${kt[@]}"})
  batch_probe_flaggeds=(${kf[@]+"${kf[@]}"})
  batch_probe_flagged_sets=(${kfs[@]+"${kfs[@]}"})
  batch_probe_alerts=(${ka[@]+"${ka[@]}"})
  batch_probe_whys=(${kw[@]+"${kw[@]}"})
  batch_probe_commits=(${kc[@]+"${kc[@]}"})
  batch_probe_commands=(${kcmd[@]+"${kcmd[@]}"})
  batch_probe_routed=(${kro[@]+"${kro[@]}"})
  batch_probe_prev_lasts=(${kpl[@]+"${kpl[@]}"})
  batch_probe_from_digest=(${kfd[@]+"${kfd[@]}"})
}
append_batch_probe() {
  batch_probe_sources+=("$1")
  batch_probe_dirs+=("$probe_dir")
  batch_probe_runs+=("$probe_run")
  batch_probe_news+=("$probe_news")
  batch_probe_tolds+=("$probe_told")
  batch_probe_flaggeds+=("$probe_flagged")
  batch_probe_flagged_sets+=("$probe_flagged_set")
  batch_probe_alerts+=("$probe_alert")
  batch_probe_whys+=("$probe_why")
  batch_probe_commits+=("$probe_commit")
  batch_probe_commands+=("${2:-}")
  batch_probe_routed+=("$probe_routed")
  batch_probe_prev_lasts+=("$probe_prev_last")
  batch_probe_from_digest+=("${3:-}")
  probe_run=""
}
commit_batch_probes() {
  local i=0 rc=0
  while [ "$i" -lt "${#batch_probe_sources[@]}" ]; do
    probe_dir=${batch_probe_dirs[$i]}
    probe_run=${batch_probe_runs[$i]}
    probe_news=${batch_probe_news[$i]}
    probe_told=${batch_probe_tolds[$i]}
    probe_flagged=${batch_probe_flaggeds[$i]}
    probe_flagged_set=${batch_probe_flagged_sets[$i]}
    probe_alert=${batch_probe_alerts[$i]}
    probe_why=${batch_probe_whys[$i]}
    probe_commit=${batch_probe_commits[$i]}
    if commit_probe; then
      batch_probe_dirs[i]="" batch_probe_runs[i]=""
    else
      rc=1
    fi
    i=$((i + 1))
  done
  reset_batch_probes
  return "$rc"
}
filter_replaced_custom_probes() {
  local i=0 cur_cmd=""
  local -a keep_idxs=()
  while [ "$i" -lt "${#batch_probe_sources[@]}" ]; do
    if [ "${batch_probe_sources[$i]}" = custom ]; then
      if cur_cmd=$(jq -r '.probe.command // empty' "$record" 2>/dev/null) && [ "$cur_cmd" != "${batch_probe_commands[$i]}" ]; then
        rm -rf "${batch_probe_runs[$i]}"
        rm -f "${batch_probe_dirs[$i]}/failures" "${batch_probe_dirs[$i]}/told"
        i=$((i + 1))
        continue
      fi
    fi
    keep_idxs+=("$i")
    i=$((i + 1))
  done
  compact_batch_probes ${keep_idxs[@]+"${keep_idxs[@]}"}
}
text_has_human_block() {
  # shellcheck disable=SC2016 # literal backtick characters in regex classes
  awk '
    /waiting on (approval|user input)|blocked on a person/ { found=1; exit 0 }
    saw_blocked && /[^ \t\r*_#>`~-]/ { found=1; exit 0 }
    /^[ \t*_#`-]*BLOCKED[*_`]*:[ \t*_#>`~-]*[^ \t\r*_#>`~-]/ { found=1; exit 0 }
    /^[ \t*_#`-]*BLOCKED[*_`]*:[ \t\r*_#>`~-]*$/ { saw_blocked=1 }
    END { exit (found ? 0 : 1) }
  '
}
has_fast_human_block() {
  local i=0 out_file
  while [ "$i" -lt "${#batch_probe_sources[@]}" ]; do
    out_file="${batch_probe_runs[$i]}/out"
    if [ -f "$out_file" ] && text_has_human_block < "$out_file"; then
      return 0
    fi
    if [ "${batch_probe_sources[$i]}" = codex ] && agy_stage_has_kind "${batch_probe_runs[$i]}" "$out_file" "BLOCKED"; then
      return 0
    fi
    if printf '%s\n' "${batch_probe_news[$i]}" | text_has_human_block; then
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}
text_has_urgent_tag() {
  awk '
    /^[ \t]*(\[key [^]]*\][ \t]+)?\[[Uu][Rr][Gg][Ee][Nn][Tt]\]([ \t]|$)/ { found=1; exit 0 }
    END { exit (found ? 0 : 1) }
  '
}
text_has_urgent_worker_event() {
  # shellcheck disable=SC2016 # literal backtick characters in regex classes
  awk '
    /waiting on (approval|user input)|blocked on a person/ { found=1; exit 0 }
    /^agy worker [a-z0-9-]+ exited:/ { found=1; exit 0 }
    / turn [^ ]+ (failed|interrupted)\.|usage limit/ { found=1; exit 0 }
    /^[ \t]*(\[key [^]]*\][ \t]+)?\[[Uu][Rr][Gg][Ee][Nn][Tt]\]([ \t]|$)/ { found=1; exit 0 }
    saw_kind && /[^ \t\r*_#>`~-]/ { found=1; exit 0 }
    /^[ \t*_#`-]*((RESULT|QUESTION|BLOCKED|ANSWER))[*_`]*:[ \t*_#>`~-]*[^ \t\r*_#>`~-]/ { found=1; exit 0 }
    /^[ \t*_#`-]*((RESULT|QUESTION|BLOCKED|ANSWER))[*_`]*:[ \t*_#>`~-]*$/ { saw_kind=1 }
    END { exit (found ? 0 : 1) }
  '
}
text_has_urgent_peer_line() {
  # shellcheck disable=SC2016 # literal backtick characters in regex classes
  awk '
    /waiting on (approval|user input)|blocked on a person/ { found=1; exit 0 }
    /^[ \t]*(\[key [^]]*\][ \t]+)?\[[Uu][Rr][Gg][Ee][Nn][Tt]\]([ \t]|$)/ { found=1; exit 0 }
    saw_kind && /[^ \t\r*_#>`~-]/ { found=1; exit 0 }
    /^[ \t*_#`-]*((BLOCKED|QUESTION|ANSWER|DEPLOY))[*_`]*:[ \t*_#>`~-]*[^ \t\r*_#>`~-]/ { found=1; exit 0 }
    /^[ \t*_#`-]*((BLOCKED|QUESTION|ANSWER|DEPLOY))[*_`]*:[ \t*_#>`~-]*$/ { saw_kind=1 }
    END { exit (found ? 0 : 1) }
  '
}
agy_stage_has_kind() { # agy_stage_has_kind <run_dir> <out_file> <kinds_regex>
  local run_dir=$1 out_file=$2 kinds=$3 name sf kind
  [ -f "$out_file" ] || return 1
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    sf="$run_dir/stage/agy-$name.json"
    [ -f "$sf" ] || continue
    kind=$(jq -r '.kind // empty' "$sf" 2>/dev/null || true)
    case $kind in
      RESULT | QUESTION | BLOCKED | ANSWER)
        printf '%s\n' "$kind" | grep -Eq "^($kinds)$" && return 0
        ;;
    esac
  done <<EOF
$(sed -n 's/^agy worker \([a-z0-9-]*\) ended a turn;.*$/\1/p' "$out_file" 2>/dev/null)
EOF
  return 1
}
batch_probe_is_urgent() {
  local i=$1 src run_dir out_file
  src=${batch_probe_sources[$i]}
  run_dir=${batch_probe_runs[$i]}
  [ -z "${batch_probe_alerts[$i]}" ] || return 0
  [ -z "${batch_probe_flaggeds[$i]}" ] || return 0
  [ "$src" != subagents ] || return 0
  if [ "${batch_probe_routed[$i]:-}" = 1 ] && [ -f "$run_dir/routed-out" ]; then
    out_file="$run_dir/routed-out"
  else
    out_file="$run_dir/out"
  fi
  case $src in
    custom)
      if [ -f "$out_file" ] && text_has_urgent_tag < "$out_file"; then return 0; fi
      printf '%s\n' "${batch_probe_news[$i]}" | text_has_urgent_tag && return 0
      return 1
      ;;
    finished)
      if [ -f "$out_file" ] && { text_has_human_block < "$out_file" || text_has_urgent_tag < "$out_file"; }; then return 0; fi
      printf '%s\n' "${batch_probe_news[$i]}" | { text_has_human_block || text_has_urgent_tag; } && return 0
      return 1
      ;;
    codex)
      if [ -f "$out_file" ] && text_has_urgent_worker_event < "$out_file"; then return 0; fi
      if printf '%s\n' "${batch_probe_news[$i]}" | text_has_urgent_worker_event; then return 0; fi
      agy_stage_has_kind "$run_dir" "$out_file" "RESULT|QUESTION|BLOCKED|ANSWER" && return 0
      return 1
      ;;
    *)
      return 0
      ;;
  esac
}
peer_is_urgent() {
  local pfile=$1
  [ -r "$pfile" ] || return 0
  # Direct role-message.sh messages (no .probe field) are always urgent; routed probe forwards inspect body for [urgent].
  if jq -e '(.probe // null) == null' "$pfile" >/dev/null 2>&1; then return 0; fi
  jq -r '.text // empty' "$pfile" 2>/dev/null | text_has_urgent_peer_line
}
digest_every_sec() {
  local d=""
  d=$(jq -r 'if has("digestEvery") and (.digestEvery | type) == "number" then (.digestEvery | floor | tostring) else "" end' "$record" 2>/dev/null || true)
  if [ -z "$d" ]; then d=${ANDERTON_DIGEST_EVERY:-300}; fi
  case $d in '' | *[!0-9]*) d=300 ;; esac
  printf '%s\n' "$d"
}
run_has_stage_files() {
  local f
  for f in "$1/stage"/* "$1/stage"/.[!.]*; do
    [ -e "$f" ] && return 0
  done
  return 1
}
digest_has_items() {
  local dp src
  [ -e "$digest_dir/peers-waiting" ] && return 0
  for dp in "$digest_dir/probes"/*; do
    [ -d "$dp/run" ] || continue
    src=$(basename "$dp")
    case $src in codex | finished | subagents | custom) return 0 ;; esac
  done
  return 1
}
digest_is_due() {
  local now_ts=$1 d_every=$2 since=""
  [ "$d_every" -gt 0 ] || return 0
  { read -r since < "$digest_dir/since"; } 2>/dev/null || since=""
  case $since in '' | *[!0-9]*) return 1 ;; esac
  [ "$(( now_ts - since ))" -ge "$d_every" ]
}
revalidate_digest() {
  local cur_cmd="" expected_cmd="" held_pid="" stray src old_dir
  [ -d "$digest_dir" ] || return 0
  mkdir -p "$digest_dir/probes" 2>/dev/null || true
  # Recover any complete .old.* generation before cleanup if a crash occurred between the replacement renames.
  for src in codex finished subagents custom; do
    if [ ! -d "$digest_dir/probes/$src/run" ]; then
      for old_dir in "$digest_dir"/.old.*."$src" "$digest_dir/.old.$src"; do
        if [ -d "$old_dir/run" ] && [ -f "$old_dir/probe-dir" ] && [ -f "$old_dir/news" ]; then
          mv "$old_dir" "$digest_dir/probes/$src" 2>/dev/null && break
        fi
      done
    fi
  done
  rm -rf "$digest_dir"/.old.* "$digest_dir"/.save.* 2>/dev/null || true
  for stray in "$digest_dir/probes"/*; do
    [ -e "$stray" ] || continue
    src=$(basename "$stray")
    case $src in codex | finished | subagents | custom) ;; *) rm -rf "$stray" 2>/dev/null || true ;; esac
  done
  if [ -d "$digest_dir/probes/custom" ]; then
    expected_cmd=$(cat "$digest_dir/probes/custom/probe-cmd" 2>/dev/null || true)
    if cur_cmd=$(jq -r '.probe.command // empty' "$record" 2>/dev/null) && [ "$cur_cmd" != "$expected_cmd" ]; then
      rm -rf "$digest_dir/probes/custom"
    fi
  fi
  if [ -d "$digest_dir/probes/subagents" ]; then
    held_pid=$(cat "$digest_dir/probes/subagents/holder-pid" 2>/dev/null || true)
    if [ "$runtime" != claude ] || [ "$held_pid" != "$pid" ]; then
      rm -rf "$digest_dir/probes/subagents"
    fi
  fi
  if ! digest_has_items; then
    rm -rf "$digest_dir"
  elif [ ! -s "$digest_dir/since" ]; then
    # Recover from a crash after saving a digest probe but before writing since.
    write_file_atomic "$digest_dir/since" "$(date +%s)" || true
  fi
}
merge_deferred_codex_probe() {
  local dp="$digest_dir/probes/codex" prev_out cur_out prepend_file merged_file line name prev_sf cur_sf merged_sf f bn
  [ -d "$dp/run" ] || return 0
  prev_out="$dp/run/out"
  cur_out="$probe_run/out"
  [ -s "$prev_out" ] && [ -f "$cur_out" ] || return 0
  prepend_file="$probe_run/codex-prepend"
  : > "$prepend_file"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    name=$(printf '%s\n' "$line" | sed -n 's/^agy worker \([a-z0-9-]*\) ended a turn;.*$/\1/p')
    if [ -n "$name" ]; then
      # If the fresh sweep already emitted a newer turn-end or exit for this worker, the fresh event supersedes it.
      if grep -Eq "^agy worker ${name} (ended a turn;|exited:)" "$cur_out" 2>/dev/null; then
        continue
      fi
      printf '%s\n' "$line" >> "$prepend_file"
      prev_sf="$dp/run/stage/agy-$name.json"
      cur_sf="$probe_run/stage/agy-$name.json"
      if [ -f "$prev_sf" ]; then
        if [ -f "$cur_sf" ]; then
          # Preserve the deferred turn's told/seq/kind while retaining any newer worked/up state from the fresh sweep.
          merged_sf="$probe_run/stage/.agy-$name.merged.$$"
          if jq -nc --slurpfile p "$prev_sf" --slurpfile c "$cur_sf" '
            ($p[0] // {}) as $prev | ($c[0] // {}) as $cur |
            $prev + {worked: (if ($cur.worked // "") != "" then $cur.worked else ($prev.worked // "") end),
                     up: (if ($cur.up // "") != "" then $cur.up else ($prev.up // "") end),
                     seen: (if ($cur.seen // "") != "" then $cur.seen else ($prev.seen // "") end)}' \
            > "$merged_sf" 2>/dev/null; then
            mv -f "$merged_sf" "$cur_sf"
          else
            rm -f "$merged_sf"
            cp "$prev_sf" "$cur_sf" 2>/dev/null || true
          fi
        else
          cp "$prev_sf" "$cur_sf" 2>/dev/null || true
        fi
      fi
    else
      if ! grep -qxF "$line" "$cur_out" 2>/dev/null; then
        printf '%s\n' "$line" >> "$prepend_file"
      fi
    fi
  done < "$prev_out"
  if [ -s "$prepend_file" ]; then
    # Carry over any deferred non-agy worker stage bookmarks absent from the fresh run.
    for f in "$dp/run/stage"/* "$dp/run/stage"/.[!.]*; do
      [ -f "$f" ] || continue
      bn=$(basename "$f")
      case $bn in agy-*.json) continue ;; esac
      [ -e "$probe_run/stage/$bn" ] || cp "$f" "$probe_run/stage/$bn" 2>/dev/null || true
    done
    merged_file="$probe_run/codex-merged"
    cat "$prepend_file" "$cur_out" > "$merged_file" 2>/dev/null || { rm -f "$prepend_file"; return 0; }
    mv -f "$merged_file" "$cur_out" || { rm -f "$prepend_file"; return 0; }
    if probe_news=$(cut_utf8_bytes "$probe_out_max" < "$cur_out"); then
      if [ "$(wc -c < "$cur_out")" -gt "$probe_out_max" ]; then
        probe_news="$probe_news
(cut at $probe_out_max bytes; the whole output is in $probe_dir/last-output)"
      fi
    fi
  fi
  rm -f "$prepend_file"
}
merge_bookmarkless_deferred() {
  local src=$1 run_cmd=$2 dp="$digest_dir/probes/$1" prev_file cur_file merged_file prev_cmd=""
  [ -d "$dp/run" ] || return 0
  [ "$(cat "$dp/has-stage" 2>/dev/null || true)" = 0 ] || return 0
  if run_has_stage_files "$probe_run"; then return 0; fi
  if [ "$src" = custom ]; then
    prev_cmd=$(cat "$dp/probe-cmd" 2>/dev/null || true)
    [ "$prev_cmd" = "$run_cmd" ] || return 0
  fi
  if [ "$(cat "$dp/routed" 2>/dev/null || true)" = 1 ] && [ -f "$dp/run/routed-out" ]; then
    prev_file="$dp/run/routed-out"
  else
    prev_file="$dp/run/out"
  fi
  [ -s "$prev_file" ] || return 0
  if [ "$probe_routed" = 1 ] && [ -f "$probe_run/routed-out" ]; then
    cur_file="$probe_run/routed-out"
  else
    cur_file="$probe_run/out"
  fi
  [ -s "$cur_file" ] || return 0
  merged_file="$probe_run/merged-out"
  awk '!seen[$0]++' "$prev_file" "$cur_file" > "$merged_file" 2>/dev/null || return 0
  mv -f "$merged_file" "$cur_file" || return 0
  if ! probe_news=$(cut_utf8_bytes "$probe_out_max" < "$cur_file"); then return 0; fi
  if [ "$(wc -c < "$cur_file")" -gt "$probe_out_max" ]; then
    probe_news="$probe_news
(cut at $probe_out_max bytes; the whole output is in $probe_dir/last-output)"
  fi
  # Keep probe_told from the raw current run so an identical rerun suppresses repeats cleanly.
}
save_probe_entry_to_digest() {
  local idx=$1 now_ts=$2 write_since=${3:-1} src tmp dest old_dest has_stage
  mkdir -p "$digest_dir/probes" 2>/dev/null || return 1
  src=${batch_probe_sources[$idx]}
  tmp=$(mktemp -d "$digest_dir/.save.XXXXXX" 2>/dev/null) || return 1
  has_stage=0
  if run_has_stage_files "${batch_probe_runs[$idx]}"; then has_stage=1; fi
  if ! printf '%s' "${batch_probe_dirs[$idx]}" > "$tmp/probe-dir" ||
    ! printf '%s' "${batch_probe_news[$idx]}" > "$tmp/news" ||
    ! printf '%s' "${batch_probe_tolds[$idx]}" > "$tmp/told" ||
    ! printf '%s' "${batch_probe_flaggeds[$idx]}" > "$tmp/flagged" ||
    ! printf '%s' "${batch_probe_flagged_sets[$idx]}" > "$tmp/flagged-set" ||
    ! printf '%s' "${batch_probe_alerts[$idx]}" > "$tmp/alert" ||
    ! printf '%s' "${batch_probe_whys[$idx]}" > "$tmp/why" ||
    ! printf '%s' "${batch_probe_commits[$idx]}" > "$tmp/commit" ||
    ! printf '%s' "${batch_probe_commands[$idx]}" > "$tmp/probe-cmd" ||
    ! printf '%s' "${batch_probe_routed[$idx]}" > "$tmp/routed" ||
    ! printf '%s' "${batch_probe_prev_lasts[$idx]}" > "$tmp/prev-last" ||
    ! printf '%s' "$pid" > "$tmp/holder-pid" ||
    ! printf '%s' "$has_stage" > "$tmp/has-stage" ||
    ! mv "${batch_probe_runs[$idx]}" "$tmp/run"; then
    rm -rf "$tmp"
    return 1
  fi
  batch_probe_runs[idx]=""
  dest="$digest_dir/probes/$src"
  old_dest="$digest_dir/.old.$$.$src"
  rm -rf "$old_dest" 2>/dev/null || true
  if [ -e "$dest" ]; then mv "$dest" "$old_dest" || { rm -rf "$tmp"; return 1; }; fi
  if ! mv "$tmp" "$dest"; then
    if [ -e "$old_dest" ]; then mv "$old_dest" "$dest" 2>/dev/null || true; fi
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$old_dest" 2>/dev/null || true
  if [ "$write_since" -eq 1 ] && [ ! -s "$digest_dir/since" ]; then
    write_file_atomic "$digest_dir/since" "$now_ts" || return 1
  fi
}
save_batch_to_digest() {
  local now_ts=$1 routine_peers=$2 i=0
  mkdir -p "$digest_dir/probes" 2>/dev/null || return 1
  if [ "$routine_peers" -eq 1 ]; then
    : > "$digest_dir/peers-waiting" || return 1
  fi
  while [ "$i" -lt "${#batch_probe_sources[@]}" ]; do
    if [ "${batch_probe_from_digest[$i]:-}" = 1 ]; then
      [ -z "${batch_probe_runs[$i]}" ] || rm -rf "${batch_probe_runs[$i]}"
      batch_probe_runs[i]=""
      i=$((i + 1))
      continue
    fi
    save_probe_entry_to_digest "$i" "$now_ts" 0 || return 1
    i=$((i + 1))
  done
  if [ ! -s "$digest_dir/since" ]; then
    write_file_atomic "$digest_dir/since" "$now_ts" || return 1
  fi
  reset_batch_probes
}
batch_has_source() {
  local want=$1 s
  for s in ${batch_probe_sources[@]+"${batch_probe_sources[@]}"}; do
    [ "$s" = "$want" ] && return 0
  done
  return 1
}
load_deferred_probes() {
  local dp src work_run p_dir p_cmd
  revalidate_digest
  [ -d "$digest_dir/probes" ] || return 0
  for dp in "$digest_dir/probes"/*; do
    [ -d "$dp/run" ] || continue
    src=$(basename "$dp")
    case $src in codex | finished | subagents | custom) ;; *) continue ;; esac
    batch_has_source "$src" && continue
    p_dir=$(cat "$dp/probe-dir" 2>/dev/null) || continue
    [ -n "$p_dir" ] || continue
    probe_news=$(cat "$dp/news" 2>/dev/null) || continue
    probe_told=$(cat "$dp/told" 2>/dev/null) || continue
    probe_flagged=$(cat "$dp/flagged" 2>/dev/null) || continue
    probe_flagged_set=$(cat "$dp/flagged-set" 2>/dev/null) || continue
    probe_alert=$(cat "$dp/alert" 2>/dev/null) || continue
    probe_why=$(cat "$dp/why" 2>/dev/null) || continue
    probe_commit=$(cat "$dp/commit" 2>/dev/null) || continue
    probe_routed=$(cat "$dp/routed" 2>/dev/null) || continue
    probe_prev_last=$(cat "$dp/prev-last" 2>/dev/null) || continue
    p_cmd=$(cat "$dp/probe-cmd" 2>/dev/null) || continue
    # Fail closed: never load an empty digest entry that could commit a bookmark without delivering news.
    if [ -z "$probe_news" ] && [ -z "$probe_alert" ]; then continue; fi
    mkdir -p "$p_dir" 2>/dev/null || continue
    work_run="$p_dir/run.digest.$$.$src"
    rm -rf "$work_run"
    cp -R "$dp/run" "$work_run" 2>/dev/null || { rm -rf "$work_run"; continue; }
    probe_dir=$p_dir
    probe_run=$work_run
    append_batch_probe "$src" "$p_cmd" 1
  done
}
prune_digest() {
  local had_peers=$1 src
  shift
  [ -d "$digest_dir" ] || return 0
  for src in "$@"; do
    rm -rf "$digest_dir/probes/$src"
  done
  if [ "$had_peers" -eq 1 ]; then
    rm -f "$digest_dir/peers-waiting"
  fi
  if ! digest_has_items; then
    rm -rf "$digest_dir"
  fi
}
# Returns 0 if file has [key ...] lines, 1 if not, 2 on grep error (fail closed).
probe_has_keys() {
  local rc=0
  grep -q '^\[key ' "$1" 2>/dev/null || rc=$?
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ]; then return "$rc"; fi
  return 2
}
cut_utf8_bytes() {
  python3 -c 'import sys; data = sys.stdin.buffer.read(max(0, int(sys.argv[1]))); sys.stdout.buffer.write(data.decode("utf-8", errors="ignore").encode("utf-8"))' "$1"
}
write_file_atomic() {
  local dest=$1 tmp
  tmp=$(mktemp "${dest}.tmp.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s\n' "$2" > "$tmp" 2>/dev/null || ! mv -f "$tmp" "$dest" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
}
copy_file_atomic() {
  local src=$1 dest=$2 tmp
  tmp=$(mktemp "${dest}.tmp.XXXXXX" 2>/dev/null) || return 1
  if ! cp "$src" "$tmp" 2>/dev/null || ! mv -f "$tmp" "$dest" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
}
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
run_probe() { # run_probe <command> [timeout]: sets $probe_news, $probe_alert, $probe_why, $probe_run and $probe_commit
  local p d status=0 fails="" key_rc=1 me_start=${watch_token#"$$ "} run_limit=${2:-$probe_timeout}
  probe_news="" probe_alert="" probe_why="" probe_commit="" probe_told="" probe_counted="" probe_repeat=""
  probe_flagged="" probe_flagged_set="" probe_routed="" probe_prev_last=""
  mkdir -p "$probe_dir/bookmarks" 2>/dev/null || return 0
  # A run whose watch was killed outright: its supervisor has ended what it started, or will once it notices.
  for d in "$probe_dir"/run.*; do
    if [ -d "$d" ] && ! kill -0 "${d##*.}" 2>/dev/null; then rm -rf "$d"; fi
  done
  probe_run="$probe_dir/run.$$"
  rm -rf "$probe_run"
  mkdir -p "$probe_run/stage" 2>/dev/null || return 0
  if [ -f "$probe_dir/last" ]; then probe_prev_last=$(cat "$probe_dir/last" 2>/dev/null || true); fi
  date +%s > "$probe_dir/last"
  [ -n "$me_start" ] && [ "$me_start" != "$watch_token" ] || me_start=$(proc_start $$)
  # Under its supervisor, which ends whatever the probe started: when it is done, on a signal from this watch, and once
  # this watch has gone however it went, killed outright or before probe_pid below is set. The supervisor has a process
  # group of its own, so nothing aimed at this watch's group ends it first.
  set -m
  (cd "$cwd" && ANDERTON_PROBE_STATE="$probe_dir/bookmarks" ANDERTON_PROBE_STAGE="$probe_run/stage" ANDERTON_REPORTED_BLOCKS="$reported" \
    exec python3 -c "$probe_supervisor" "$$" "$me_start" "$run_limit" "$1") \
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
    if [ "$status" -eq 124 ]; then probe_why="timed out after ${run_limit}s"; else probe_why="ended before the probe finished"; fi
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
    if ! probe_news=$(cut_utf8_bytes "$probe_out_max" < "$probe_run/out"); then
      rm -rf "$probe_run"
      probe_run="" probe_news="" probe_alert="" probe_commit="" probe_told="" probe_repeat=""
      return 1
    fi
    key_rc=0
    probe_has_keys "$probe_run/out" || key_rc=$?
    if [ "$key_rc" -ge 2 ]; then
      rm -rf "$probe_run"
      probe_run="" probe_news="" probe_alert="" probe_commit="" probe_told="" probe_repeat=""
      return 1
    fi
    if [ "$(wc -c < "$probe_run/out")" -gt "$probe_out_max" ] && [ "$key_rc" -eq 1 ]; then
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
    [ "$key_rc" -eq 0 ] || rm -f "$probe_dir/failures"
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
  local routed why flagged rest fresh n key_rc=0 log="$probe_dir/not-routed.log"
  probe_has_keys "$probe_run/out" || key_rc=$?
  if [ "$key_rc" -eq 1 ]; then return 0; fi
  if [ "$key_rc" -ge 2 ]; then
    rm -rf "$probe_run"
    probe_run="" probe_news="" probe_alert="" probe_commit="" probe_told="" probe_repeat=""
    return 1
  fi
  if ! routed=$("$scripts/owner.sh" --route "$record" < "$probe_run/out" 2> "$probe_run/route-err"); then
    why=$(grep . "$probe_run/route-err" 2>/dev/null | tail -n 1 | cut -c 1-300)
    if [ "${1:-}" != check ]; then
      if [ "$(wc -c < "$probe_run/out")" -gt "$probe_out_max" ]; then
        probe_news="$probe_news
(cut at $probe_out_max bytes; the whole output is in $probe_dir/last-output)"
      fi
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
    probe_routed=1
    # Persist full post-routing output for this role so batch-cap spills never resurface forwarded items.
    if ! write_file_atomic "$probe_run/routed-out" "$routed"; then
      rm -rf "$probe_run"
      probe_run="" probe_news="" probe_alert="" probe_commit="" probe_told="" probe_repeat=""
      return 1
    fi
    rest=$(printf '%s\n' "$routed" | grep -vE '^NOT (ROUTED|FORWARDED) \(') || rest=""
    if [ -n "$flagged" ]; then
      printf '%s\n' "$flagged" | sed "s/^/$(date -u +%Y-%m-%dT%H:%M:%SZ) /" >> "$log" 2>/dev/null
      tail -n 1000 "$log" > "$log.tmp" 2>/dev/null && mv -f "$log.tmp" "$log"
    fi
    if [ -n "$rest" ]; then
      if ! probe_news=$(printf '%s' "$rest" | cut_utf8_bytes "$probe_out_max"); then
        rm -rf "$probe_run"
        probe_run="" probe_news="" probe_alert="" probe_commit="" probe_told="" probe_repeat=""
        return 1
      fi
    else
      probe_news=""
    fi
    if [ "$(printf '%s' "$rest" | wc -c)" -gt "$probe_out_max" ]; then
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
  if [ -n "$probe_told" ]; then printf '%s\n' "$probe_told" > "$probe_dir/told" || return 1; fi
  if [ -n "$probe_flagged_set" ]; then
    if [ -n "$probe_flagged" ]; then
      printf '%s\n' "$probe_flagged" > "$probe_dir/flagged" || return 1
    else
      rm -f "$probe_dir/flagged" || return 1
    fi
  fi
  if [ -n "$probe_alert" ]; then printf '%s\n' "$probe_why" > "$probe_dir/alerted" || return 1; fi
  if [ -n "$probe_commit" ]; then
    mkdir -p "$probe_dir/bookmarks" || return 1
    for f in "$probe_run/stage"/* "$probe_run/stage"/.[!.]*; do
      if [ -e "$f" ]; then mv -f "$f" "$probe_dir/bookmarks/" || return 1; fi
    done
    case $probe_dir in *.cloud-probe) "$scripts/cloud-worker.sh" told "$probe_dir/bookmarks" >/dev/null 2>&1 || true ;; esac
  fi
  rm -rf "$probe_run" || return 1
  probe_run=""
}

select_worker_probe() {
  if [ "$runtime" != claude ]; then
    probe=$worker_probe
    [ -n "$(cd "$cwd" && "$scripts/waiting.sh" --workers)" ]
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

probe_last() {
  local last
  last=$(cat "$1/last" 2>/dev/null)
  case $last in '' | *[!0-9]*) last=0 ;; esac
  printf '%s\n' "$last"
}

format_peer_block() {
  local pid_msg=$1 pfile=$2 from where text from_scope="" from_root=""
  [ -r "$pfile" ] || return 1
  from=$(jq -r '.from // empty' "$pfile" 2>/dev/null) || return 1
  where=$(jq -r 'if .fromRoot == null then "" else " (\(.fromScope // "repository") in \(.fromRoot))" end' "$pfile" 2>/dev/null) || return 1
  text=$(jq -r '.text // empty' "$pfile" 2>/dev/null) || return 1
  if [ -n "$where" ]; then
    from_scope=$(jq -r '.fromScope // empty | " --project \(@sh)"' "$pfile" 2>/dev/null) || return 1
    from_root=$(jq -r '.fromRoot' "$pfile" 2>/dev/null) || return 1
  fi
  printf 'Peer message %s from Anderton %s%s. It carries no human approval.\n\n%s\n' "$pid_msg" "$from" "$where" "$text"
  if [ -n "$where" ]; then
    printf "\nTo reply: %q%s --root %q '<message>'\n" "$scripts/role-message.sh" "$from_scope" "$from_root"
  fi
}

byte_len() { printf '%s' "$1" | wc -c | tr -d ' '; }

# Builds notice_body honoring ANDERTON_NOTICE_MAX_BYTES without ever cutting mandatory sections: blocked sessions,
# NOT ROUTED / NOT FORWARDED lines, failure alerts, the spill pointer for any kept mandatory probe with normal output,
# and at least one item so a tiny cap cannot wedge the queue — even if their minimum exceeds ANDERTON_NOTICE_MAX_BYTES.
# Optional items (extra peers, plain probes) defer so total bytes stay <= ANDERTON_NOTICE_MAX_BYTES whenever the
# mandatory minimum fits; normal probe output is cut on valid UTF-8 boundaries and spilled to $probe_dir/last-output.
prepare_notice() {
  local blocked_section="" alert_section="" probe_header="" flagged_section=""
  local -a peer_blocks=() p_flagged=() p_normal=() p_pointer=() p_short_ptr=() p_block_len=() p_ptr_len=() p_short_len=() p_urgent=() keep_idxs=()
  local i=0 j=0 n_probes=${#batch_probe_sources[@]} p_dir p_run p_news p_alert
  local fixed_bytes=0 rem=0 avail=0 block="" kept_normal="" nl_norm=""
  local has_blocked=0 has_flagged=0 has_alert=0 has_normal=0 has_urgent_normal=0 header_overhead=0
  local total_normal=0 min_normal=0 urgent_total_normal=0 urgent_min_normal=0 future_min=0 mandatory_future_min=0 avail_rem=0 budget_i=0 this_min=0 kept_probes=0 any_deferred=0 routine_hdr_extra=0

  spill_probe_output() {
    if [ "${batch_probe_routed[$i]:-}" = 1 ]; then
      if [ -f "$p_run/routed-out" ]; then
        copy_file_atomic "$p_run/routed-out" "$p_dir/last-output" || return 1
      else
        return 1
      fi
    elif [ -f "$p_run/out" ]; then
      copy_file_atomic "$p_run/out" "$p_dir/last-output" || return 1
    else
      write_file_atomic "$p_dir/last-output" "$nl_norm" || return 1
    fi
  }

  # "Anderton notice <36-char-uuid>.\n\n" is 55 bytes.
  if [ "$runtime" = agy ]; then header_overhead=55; fi

  while [ "$i" -lt "${#peers[@]}" ]; do
    if ! block=$(format_peer_block "${peers[$i]}" "${peer_files[$i]}"); then return 1; fi
    peer_blocks+=("$block")
    i=$((i + 1))
  done

  if [ -n "$new" ]; then
    has_blocked=1
    blocked_section="Anderton watch: a session you answer for is blocked on a person. Nothing has been answered or approved.
$(printf '%s\n' "$new" | cut -f1)
"
    if [ "$runtime" = claude ]; then
      blocked_section="${blocked_section}Run waiting.sh to see what each one is asking. Read a Claude permission prompt with prompt.sh <name> and put it to the user, who answers it in your tab.
"
    else
      blocked_section="${blocked_section}Run waiting.sh to see what each one is asking. The user answers a permission prompt in that session's tab.
"
    fi
  fi

  i=0
  while [ "$i" -lt "$n_probes" ]; do
    p_news=${batch_probe_news[$i]}
    p_alert=${batch_probe_alerts[$i]}
    p_dir=${batch_probe_dirs[$i]}
    if [ -n "$p_news" ]; then
      if [ "${digest_wake:-0}" -eq 1 ]; then
        probe_header="Anderton watch: routine digest (batched updates). Nothing has been answered or approved.
"
      else
        probe_header="Anderton watch: your probe found something new. Nothing has been answered or approved.
"
      fi
      p_flagged[i]=$(printf '%s\n' "$p_news" | grep -E '^NOT (ROUTED|FORWARDED) \(' || true)
      p_normal[i]=$(printf '%s\n' "$p_news" | grep -vE '^NOT (ROUTED|FORWARDED) \(' || true)
      if [ -n "${p_flagged[$i]}" ]; then
        has_flagged=1
        flagged_section="${flagged_section}${p_flagged[$i]}
"
      fi
      if [ -n "${p_normal[$i]}" ]; then
        has_normal=1
        p_block_len[i]=$(byte_len "${p_normal[$i]}
")
        p_pointer[i]="(cut at $notice_max_bytes bytes; the whole output is in $p_dir/last-output)"
        p_ptr_len[i]=$(byte_len "${p_pointer[$i]}
")
        p_short_ptr[i]="(cut: $p_dir/last-output)"
        p_short_len[i]=$(byte_len "${p_short_ptr[$i]}
")
        p_urgent[i]=0
        if [ "${batch_probe_from_digest[$i]:-}" != 1 ] && batch_probe_is_urgent "$i"; then
          p_urgent[i]=1
        fi
        total_normal=$((total_normal + p_block_len[i]))
        if [ "${p_block_len[$i]}" -lt "${p_ptr_len[$i]}" ]; then
          min_normal=$((min_normal + p_block_len[i]))
          if [ "${p_urgent[$i]}" -eq 1 ]; then
            has_urgent_normal=1
            urgent_total_normal=$((urgent_total_normal + p_block_len[i]))
            urgent_min_normal=$((urgent_min_normal + p_block_len[i]))
          fi
        else
          min_normal=$((min_normal + p_ptr_len[i]))
          if [ "${p_urgent[$i]}" -eq 1 ]; then
            has_urgent_normal=1
            urgent_total_normal=$((urgent_total_normal + p_block_len[i]))
            urgent_min_normal=$((urgent_min_normal + p_ptr_len[i]))
          fi
        fi
      else
        p_urgent[i]=0
        p_block_len[i]=0
        p_pointer[i]=""
        p_ptr_len[i]=0
        p_short_ptr[i]=""
        p_short_len[i]=0
      fi
    else
      p_urgent[i]=0
      p_flagged[i]=""
      p_normal[i]=""
      p_block_len[i]=0
      p_pointer[i]=""
      p_ptr_len[i]=0
      p_short_ptr[i]=""
      p_short_len[i]=0
    fi
    if [ -n "$p_alert" ]; then
      has_alert=1
      alert_section="${alert_section}Anderton watch: $p_alert. What it watches is not being checked; nothing new is not a quiet day.
"
    fi
    i=$((i + 1))
  done

  measure_fixed() {
    local inc_probe_hdr=${1:-1} total=$header_overhead k=0 eff_probe_hdr=""
    if [ "$inc_probe_hdr" -eq 1 ]; then eff_probe_hdr=$probe_header; fi
    while [ "$k" -lt "${#peer_blocks[@]}" ]; do
      if [ "$k" -gt 0 ]; then total=$((total + 1)); fi
      total=$((total + $(byte_len "${peer_blocks[$k]}") + 1))
      k=$((k + 1))
    done
    if [ "${#peer_blocks[@]}" -gt 0 ] && [ -n "${blocked_section}${eff_probe_hdr}${alert_section}" ]; then
      total=$((total + 1))
    fi
    total=$((total + $(byte_len "$blocked_section") + $(byte_len "$eff_probe_hdr") + $(byte_len "$flagged_section") + $(byte_len "$alert_section")))
    printf '%s\n' "$total"
  }

  # Reserve cap budget by urgency tier first: routine probes (fresh or deferred) never evict urgent peers.
  if [ "$has_flagged" -eq 1 ] || [ "$has_urgent_normal" -eq 1 ]; then
    fixed_bytes=$(measure_fixed 1)
  else
    fixed_bytes=$(measure_fixed 0)
  fi

  while [ "${#peers[@]}" -gt 0 ]; do
    local needed=$fixed_bytes drop_idx=-1 pk=0
    local -a np=() npf=() npb=()
    if [ "$has_urgent_normal" -eq 1 ]; then
      if [ "$((fixed_bytes + urgent_total_normal))" -le "$notice_max_bytes" ]; then
        needed=$((fixed_bytes + urgent_total_normal))
      else
        needed=$((fixed_bytes + urgent_min_normal))
      fi
    fi
    if [ "$needed" -le "$notice_max_bytes" ]; then break; fi
    if [ "${#peers[@]}" -eq 1 ] && [ "$has_blocked" -eq 0 ] && [ "$has_flagged" -eq 0 ] && [ "$has_alert" -eq 0 ] && [ "$has_urgent_normal" -eq 0 ]; then
      break
    fi
    # Prefer evicting a trailing routine forwarded peer over an urgent peer.
    pk=$((${#peers[@]} - 1))
    while [ "$pk" -ge 0 ]; do
      if ! peer_is_urgent "${peer_files[$pk]}"; then drop_idx=$pk; break; fi
      pk=$((pk - 1))
    done
    if [ "$drop_idx" -lt 0 ]; then drop_idx=$((${#peers[@]} - 1)); fi
    pk=0
    while [ "$pk" -lt "${#peers[@]}" ]; do
      if [ "$pk" -ne "$drop_idx" ]; then
        np+=("${peers[$pk]}")
        npf+=("${peer_files[$pk]}")
        npb+=("${peer_blocks[$pk]}")
      fi
      pk=$((pk + 1))
    done
    peers=(${np[@]+"${np[@]}"})
    peer_files=(${npf[@]+"${npf[@]}"})
    peer_blocks=(${npb[@]+"${npb[@]}"})
    if [ "$has_flagged" -eq 1 ] || [ "$has_urgent_normal" -eq 1 ]; then
      fixed_bytes=$(measure_fixed 1)
    else
      fixed_bytes=$(measure_fixed 0)
    fi
  done

  if [ "$has_flagged" -eq 0 ] && [ "$has_urgent_normal" -eq 0 ] && [ -n "$probe_header" ]; then
    routine_hdr_extra=$(($(measure_fixed 1) - fixed_bytes))
  fi
  rem=$((notice_max_bytes - fixed_bytes - routine_hdr_extra))
  if [ "$rem" -lt 0 ]; then rem=0; fi
  if [ "$has_normal" -eq 1 ] && [ "$total_normal" -gt "$rem" ] && [ "$min_normal" -gt "$rem" ]; then
    i=0
    while [ "$i" -lt "$n_probes" ]; do
      if [ -n "${p_normal[$i]}" ]; then
        p_pointer[i]=${p_short_ptr[$i]}
        p_ptr_len[i]=${p_short_len[$i]}
      fi
      i=$((i + 1))
    done
  fi
  i=0
  while [ "$i" -lt "$n_probes" ]; do
    nl_norm=${p_normal[$i]}
    if [ -z "$nl_norm" ]; then
      keep_idxs+=("$i")
      i=$((i + 1))
      continue
    fi
    p_dir=${batch_probe_dirs[$i]}
    p_run=${batch_probe_runs[$i]}
    block="${nl_norm}
"
    future_min=0
    mandatory_future_min=0
    j=$((i + 1))
    while [ "$j" -lt "$n_probes" ]; do
      if [ -n "${p_normal[$j]}" ]; then
        if [ "${p_block_len[$j]}" -lt "${p_ptr_len[$j]}" ]; then
          this_min=${p_block_len[$j]}
        else
          this_min=${p_ptr_len[$j]}
        fi
        if [ "${p_urgent[$i]}" -eq 0 ] || [ "${p_urgent[$j]}" -eq 1 ]; then
          future_min=$((future_min + this_min))
        fi
        if [ -n "${p_flagged[$j]}" ] || [ -n "${batch_probe_alerts[$j]}" ]; then
          mandatory_future_min=$((mandatory_future_min + this_min))
        fi
      fi
      j=$((j + 1))
    done
    budget_i=$((rem - future_min))
    if [ "$budget_i" -lt 0 ]; then budget_i=0; fi
    avail_rem=$((rem - mandatory_future_min))
    if [ "$avail_rem" -lt 0 ]; then avail_rem=0; fi
    if [ "${p_block_len[$i]}" -le "$budget_i" ] || { [ "${p_block_len[$i]}" -le "$avail_rem" ] && [ "${p_block_len[$i]}" -le "${p_ptr_len[$i]}" ]; }; then
      case $nl_norm in
        *"(cut at $probe_out_max bytes; the whole output is in $p_dir/last-output)")
          spill_probe_output || return 1
          ;;
      esac
      kept_normal="${kept_normal}${block}"
      rem=$((rem - p_block_len[i]))
      kept_probes=$((kept_probes + 1))
      keep_idxs+=("$i")
    else
      local ptr="${p_pointer[$i]}
"
      local ptr_len=${p_ptr_len[$i]}
      avail=$((budget_i - ptr_len - 1))
      if [ "$avail" -gt 0 ]; then
        local cut_part chunk
        spill_probe_output || return 1
        if ! cut_part=$(printf '%s' "$nl_norm" | cut_utf8_bytes "$avail"); then return 1; fi
        chunk="${cut_part}
${ptr}"
        kept_normal="${kept_normal}${chunk}"
        rem=$((rem - $(byte_len "$chunk")))
        kept_probes=$((kept_probes + 1))
        keep_idxs+=("$i")
      elif [ "$ptr_len" -le "$avail_rem" ]; then
        spill_probe_output || return 1
        kept_normal="${kept_normal}${ptr}"
        rem=$((rem - ptr_len))
        kept_probes=$((kept_probes + 1))
        keep_idxs+=("$i")
      elif [ -n "${p_flagged[$i]}" ] || [ -n "${batch_probe_alerts[$i]}" ] ||
        { [ "${#peers[@]}" -eq 0 ] && [ "$has_blocked" -eq 0 ] && [ "$has_flagged" -eq 0 ] && [ "$has_alert" -eq 0 ] && [ "$kept_probes" -eq 0 ]; }; then
        if [ "${p_block_len[$i]}" -le "$ptr_len" ]; then
          case $nl_norm in
            *"(cut at $probe_out_max bytes; the whole output is in $p_dir/last-output)")
              spill_probe_output || return 1
              ;;
          esac
          kept_normal="${kept_normal}${block}"
          rem=$((rem - p_block_len[i]))
        else
          spill_probe_output || return 1
          kept_normal="${kept_normal}${ptr}"
          rem=$((rem - ptr_len))
        fi
        if [ "$rem" -lt 0 ]; then rem=0; fi
        kept_probes=$((kept_probes + 1))
        keep_idxs+=("$i")
      else
        if [ "${batch_probe_from_digest[$i]:-}" = 1 ]; then
          [ -z "$p_run" ] || rm -rf "$p_run"
        elif [ "${p_urgent[$i]}" -eq 0 ] && save_probe_entry_to_digest "$i" "$(date +%s)"; then
          :
        else
          restore_probe_run "$p_run" "$p_dir" "${batch_probe_prev_lasts[$i]}"
        fi
        batch_probe_runs[i]=""
        any_deferred=1
      fi
    fi
    i=$((i + 1))
  done
  if [ "$any_deferred" -eq 1 ]; then
    compact_batch_probes ${keep_idxs[@]+"${keep_idxs[@]}"}
  fi
  if [ "$has_flagged" -eq 0 ] && [ -z "$kept_normal" ]; then
    probe_header=""
  fi

  notice_body=""
  i=0
  while [ "$i" -lt "${#peer_blocks[@]}" ]; do
    if [ "$i" -gt 0 ]; then
      notice_body="${notice_body}
"
    fi
    notice_body="${notice_body}${peer_blocks[$i]}
"
    i=$((i + 1))
  done
  if [ "${#peer_blocks[@]}" -gt 0 ] && [ -n "${blocked_section}${probe_header}${alert_section}" ]; then
    notice_body="${notice_body}
"
  fi
  notice_body="${notice_body}${blocked_section}${probe_header}${flagged_section}${kept_normal}${alert_section}"
}

# Drains ready messages oldest-first from the role's mailbox into peers[] and peer_files[], up to ANDERTON_MAX_BATCH_PEERS
# and ANDERTON_NOTICE_MAX_BYTES (always taking at least one peer so an oversized message cannot wedge the queue). One an
# earlier version's sender left in the claim's peerMessage moves into the mailbox first, ahead of the rest, from one read
# of the slot so its id and text are one message's, and only once: not while a file or a finished delivery already has its id.
next_peers() {
  local mode=${1:-} slot slot_id f id found="" total_bytes=0 block blen LC_ALL=C
  peers=() peer_files=()
  slot=$(jq -c '.peerMessage // empty' "$record" 2>/dev/null)
  slot_id=$(printf '%s' "$slot" | jq -r '.id // empty' 2>/dev/null)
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
  for f in "$mailbox"/[0-9]*.json; do
    [ -f "$f" ] || continue
    [ -r "$f" ] || break
    id=$(jq -r '.id // empty' "$f" 2>/dev/null)
    case $id in
      '' | *[!A-Za-z0-9-]*)
        # Unreadable, it would hold every message behind it; it is kept aside, not deleted.
        mv -f "$f" "$mailbox/.unreadable-${f##*/}"
        continue
        ;;
    esac
    if [ "$mode" = urgent-only ] && ! peer_is_urgent "$f"; then continue; fi
    if [ "$runtime" = claude ] && ! claude_peer_ready "$id"; then continue; fi
    if [ "${#peers[@]}" -ge "$max_batch_peers" ]; then break; fi
    if ! block=$(format_peer_block "$id" "$f"); then break; fi
    blen=$(byte_len "$block")
    if [ "${#peers[@]}" -gt 0 ] && [ "$((total_bytes + blen))" -gt "$notice_max_bytes" ]; then break; fi
    peers+=("$id")
    peer_files+=("$f")
    total_bytes=$((total_bytes + blen))
  done
}
mailbox_has_urgent_peer() {
  local f id LC_ALL=C
  for f in "$mailbox"/[0-9]*.json; do
    [ -f "$f" ] && [ -r "$f" ] || continue
    id=$(jq -r '.id // empty' "$f" 2>/dev/null)
    case $id in '' | *[!A-Za-z0-9-]*) continue ;; esac
    peer_is_urgent "$f" || continue
    if [ "$runtime" = claude ] && ! claude_peer_ready "$id"; then continue; fi
    return 0
  done
  return 1
}

# finish_peer <id> [locked]: its delivery is done. The file goes only now; the claim's copy is cleared under the
# repository lock, which a caller holding it says, and when the lock cannot be had the next pass tries again.
finish_peer() {
  local f rc=0
  for f in "$mailbox"/[0-9]*-"$1".json; do
    if [ -f "$f" ]; then mv -f "$f" "$mailbox/.delivered-$1" || return 1; fi
  done
  rm -f "$mailbox/.attempt-$1" || return 1
  if jq -e --arg id "$1" '.peerMessage.id == $id' "$record" >/dev/null 2>&1; then
    if [ -n "${2:-}" ]; then
      clear_slot "$1" || rc=1
    else
      (take_repository_lock "$(project_root "$cwd")" && clear_slot "$1") 2>/dev/null || true
    fi
  fi
  jq -e --arg id "$1" '.peerMessage.id == $id' "$record" >/dev/null 2>&1 || rm -f "$mailbox/.delivered-$1" || return 1
  return "$rc"
}

clear_slot() {
  local updated
  jq -e --arg id "$1" '.peerMessage.id == $id' "$record" >/dev/null 2>&1 || return 0
  updated=$(mktemp "$record.XXXXXX") || return 1
  jq 'del(.peerMessage)' "$record" > "$updated" && mv -f "$updated" "$record"
}

# True when peer $1 is to be delivered now. Its receipt in the transcript finishes it, whoever delivered it, an earlier
# version's watch included; one sent a minute ago with no receipt is sent again.
claude_peer_ready() {
  local pid_msg=$1 attempt status=0
  case $claude_transcript in "$home"/projects/*/"$sid.jsonl") ;; *) return 1 ;; esac
  [ -r "$claude_transcript" ] || return 1
  attempt=$(cat "$mailbox/.attempt-$pid_msg" 2>/dev/null)
  case $attempt in '' | *[!0-9]*) attempt=0 ;; esac
  "$scripts/claude-worker.py" peer-received "$claude_transcript" "$sid" "$pid_msg" || status=$?
  if [ "$status" = 0 ]; then
    finish_peer "$pid_msg"
    return 1
  fi
  [ "$attempt" != 0 ] || return 0
  [ "$status" = 3 ] && [ "$(( $(date +%s) - attempt ))" -ge 60 ]
}

mark_peer_attempt() {
  date +%s > "$mailbox/.attempt-$1"
}

commit_blocked() {
  [ -n "$new" ] || return 0
  printf '%s\n' "$new" >> "$reported"
  tail -n "$reported_keep" "$reported" > "$reported.tmp" && mv "$reported.tmp" "$reported"
}

stage_delivery() {
  local staged id p_id i=0 source pdir
  staged=$(mktemp -d "$holders/.notice.XXXXXX") || return 1
  if [ "$runtime" = agy ]; then
    id=$(new_claim_id) || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
    printf '%s\n' "$id" > "$staged/id" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
    { printf 'Anderton notice %s.\n\n' "$id"; printf '%s' "$notice_body"; } > "$staged/message" ||
      { rm -rf "$staged"; cleanup_batch_probes; return 1; }
  else
    printf '%s' "$notice_body" > "$staged/message" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
  fi
  if ! python3 -c 'import sys; open(sys.argv[1], "rb").read().decode("utf-8")' "$staged/message" 2>/dev/null; then
    rm -rf "$staged"
    cleanup_batch_probes
    return 1
  fi
  : > "$staged/peers" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
  for p_id in ${peers[@]+"${peers[@]}"}; do
    printf '%s\n' "$p_id" >> "$staged/peers" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
  done
  printf '%s' "$new" > "$staged/blocked" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
  if [ "${#batch_probe_sources[@]}" -gt 0 ]; then
    mkdir -p "$staged/probes" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
    while [ "$i" -lt "${#batch_probe_sources[@]}" ]; do
      source=${batch_probe_sources[$i]}
      pdir="$staged/probes/$source"
      mkdir -p "$pdir" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      printf '%s' "${batch_probe_dirs[$i]}" > "$pdir/probe-dir" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      printf '%s' "${batch_probe_news[$i]}" > "$pdir/news" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      printf '%s' "${batch_probe_tolds[$i]}" > "$pdir/told" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      printf '%s' "${batch_probe_flaggeds[$i]}" > "$pdir/flagged" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      printf '%s' "${batch_probe_flagged_sets[$i]}" > "$pdir/flagged-set" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      printf '%s' "${batch_probe_alerts[$i]}" > "$pdir/alert" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      printf '%s' "${batch_probe_whys[$i]}" > "$pdir/why" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      printf '%s' "${batch_probe_commits[$i]}" > "$pdir/commit" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      printf '%s' "${batch_probe_commands[$i]}" > "$pdir/probe-cmd" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      mv "${batch_probe_runs[$i]}" "$pdir/run" || { rm -rf "$staged"; cleanup_batch_probes; return 1; }
      batch_probe_runs[i]=""
      i=$((i + 1))
    done
  fi
  if ! mv "$staged" "$pending"; then
    rm -rf "$staged"
    cleanup_batch_probes
    return 1
  fi
  reset_batch_probes
}

commit_staged_probe() {
  local pdir=$1 run_path=$2 expected_cmd="" current_cmd=""
  if [ -s "$pdir/probe-cmd" ]; then
    expected_cmd=$(cat "$pdir/probe-cmd") || return 1
    current_cmd=$(jq -r '.probe.command // empty' "$record" 2>/dev/null) || return 1
    if [ "$current_cmd" != "$expected_cmd" ]; then
      rm -rf "$run_path" || return 1
      return 0
    fi
  fi
  probe_run=$run_path
  probe_dir=$(cat "$pdir/probe-dir") || return 1
  probe_news=$(cat "$pdir/news") || return 1
  probe_flagged=$(cat "$pdir/flagged" 2>/dev/null) || probe_flagged=""
  probe_flagged_set=$(cat "$pdir/flagged-set" 2>/dev/null) || probe_flagged_set=""
  # A notice staged before routing has no told file: its own words are what was told.
  probe_told=$(cat "$pdir/told" 2>/dev/null) || probe_told=""
  if [ -z "$probe_told" ] && [ -n "$probe_news" ]; then probe_told=$(printf '%s' "$probe_news" | cksum); fi
  probe_alert=$(cat "$pdir/alert") || return 1
  probe_why=$(cat "$pdir/why") || return 1
  probe_commit=$(cat "$pdir/commit") || return 1
  commit_probe
}

deliver_pending() {
  local p_id pdir
  (
    take_repository_lock "$(project_root "$cwd")"
    if claim_lost || handoff_ready; then exit 1; fi
    if [ ! -e "$pending/acked" ]; then
      if [ "$runtime" = agy ]; then agy_hand_over || exit 1; else "$scripts/codex-worker.py" notice "$record" "$pending" || exit 1; fi
      : > "$pending/acked" || exit 1
    fi
    if [ -s "$pending/peers" ]; then
      while IFS= read -r p_id; do
        [ -z "$p_id" ] || finish_peer "$p_id" locked || exit 1
      done < "$pending/peers"
    fi
    # Backward-compat fallback for single-peer pending notices staged before upgrade.
    if [ -s "$pending/peer" ]; then finish_peer "$(cat "$pending/peer")" locked || exit 1; fi
  ) || return 1
  new=$(cat "$pending/blocked" 2>/dev/null || true)
  commit_blocked || return 1
  if [ -d "$pending/probes" ]; then
    for pdir in "$pending/probes"/*; do
      [ -d "$pdir/run" ] || continue
      commit_staged_probe "$pdir" "$pdir/run" || return 1
      rm -rf "$digest_dir/probes/$(basename "$pdir")" 2>/dev/null || true
    done
  fi
  # Backward-compat fallback for single-probe pending notices staged before upgrade.
  if [ -d "$pending/probe" ]; then
    commit_staged_probe "$pending" "$pending/probe" || return 1
  fi
  if [ -s "$pending/peers" ] || [ -s "$pending/peer" ]; then
    rm -f "$digest_dir/peers-waiting" 2>/dev/null || true
  fi
  if [ -d "$digest_dir" ] && ! digest_has_items; then
    rm -rf "$digest_dir" 2>/dev/null || true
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
emit_statuses() {
  local claim scope w name wsid st last now_s=""
  [ -n "${ANDERTON_EVENT_COMMAND:-}" ] || return 0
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
    now_s="$now_s$name ${st:-none}
"
  done
  printf '%s' "$now_s" > "$status_seen.tmp" 2>/dev/null && mv -f "$status_seen.tmp" "$status_seen"
}

# Sleeps between ticks, waking within ~1s for daemon watches (agy/codex) when a verified replacement is ready on
# .watch.next or the role is lost, so handoff completes promptly without abandoning the role if replacement launch fails.
watch_sleep() {
  local secs=$1 whole end
  if [ "$runtime" = claude ]; then
    sleep "$secs"
    return 0
  fi
  whole=${secs%%.*}
  case $whole in '' | *[!0-9]*) whole=0 ;; esac
  if [ "$whole" -le 1 ]; then
    sleep "$secs"
    return 0
  fi
  end=$(( $(date +%s) + whole ))
  while [ "$(date +%s)" -lt "$end" ]; do
    sleep 1
    if claim_lost || ! holds_lock || handoff_ready; then return 1; fi
  done
  return 0
}

# The blocked background sessions are listed once for every watch that looks within this many seconds.
export ANDERTON_AGENTS_MAX_AGE="${ANDERTON_AGENTS_MAX_AGE:-20}"
while ! claim_lost; do
  if orphaned "$$" "$parent_pid"; then exit 0; fi
  if handoff_ready; then exit 0; fi
  # A restart in place can write its new start time after this watch began.
  if [ "$runtime" = claude ] && claim_restarted "$record"; then rebind "$record" "$pid" || true; fi
  if [ "$runtime" != claude ] && [ "$(( $(date +%s) - last_liveness_check ))" -ge 60 ]; then
    last_liveness_check=$(date +%s)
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
      if legacy_ours "$named" "$named_for"; then stop_legacy "$named" "$named_start" "$named_for"; else watch_sleep "$tick" || exit 0; fi
      continue
    fi
    publish_watch
  fi
  if { [ "$runtime" = agy ] || [ "$runtime" = codex ]; } && [ ! -d "$pending" ] && watch_script_changed; then
    if [ -r "$watch_script_path" ] && [ -x "$watch_script_path" ] && bash -n "$watch_script_path" 2>/dev/null; then
      # Start the replacement while still holding .watch.flock and .watch so a transient file disappearance or failed
      # launch never leaves the role unwatched. Hand off only once the replacement is live and queued on .watch.next.
      reload_pid=$(python3 -c 'import subprocess, sys
try:
    p = subprocess.Popen(sys.argv[1:], start_new_session=True, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(p.pid)
except OSError:
    sys.exit(1)' "$watch_script_path" "--$runtime" "$record" 2>/dev/null) || reload_pid=""
      if [ -n "$reload_pid" ]; then
        reload_ready=0
        for _ in $(seq 1 30); do
          kill -0 "$reload_pid" 2>/dev/null || break
          if [ "$(cut -d' ' -f1 "$watcher.next" 2>/dev/null)" = "$reload_pid" ]; then
            reload_ready=1
            break
          fi
          sleep 0.1
        done
        if [ "$reload_ready" -eq 1 ]; then
          exit 0
        fi
        kill -TERM "$reload_pid" 2>/dev/null || true
      fi
    fi
  fi
  emit_statuses
  if { [ "$runtime" = codex ] || [ "$runtime" = agy ]; } && [ -d "$pending" ]; then
    pending_codex_stage="$pending/probes/codex/run/stage"
    if [ ! -d "$pending_codex_stage" ] && [ -d "$pending/probe/stage" ]; then
      pending_codex_stage="$pending/probe/stage"
    fi
    now=$(cd "$cwd" 2>/dev/null &&
      ANDERTON_PENDING_PROBE_STAGE="$pending_codex_stage" ANDERTON_BLOCKER_BOOKMARKS="$holders/$key.codex-probe/bookmarks" \
        ANDERTON_WATCH_CLAIM="$record" "$scripts/waiting.sh" --blocked 2>/dev/null | grep '^=== ')
    # What a watch that lost the role, its lock or its file while waiting.sh ran found is not its to tell: waiting.sh,
    # unable to confirm the role, says only that. The loop's top names this watch again in its file, or ends it.
    if claim_lost || ! holds_lock; then exit 0; fi
    named_now=""; { read -r named_now _ <"$watcher"; } 2>/dev/null
    [ "$named_now" = "$$" ] || continue
    # The receipt stays with the message already submitted. Keep later blockers for the next message,
    # even if the user answers them in their pane while this receipt is still pending.
    new=$(printf '%s\n' "$now" | grep -vxF -f "$reported" -f "$pending/blocked" | grep .)
    if [ -n "$new" ]; then
      { cat "$blocked_backlog" 2>/dev/null; printf '%s\n' "$new"; } |
        sort -u > "$blocked_backlog.tmp" && mv -f "$blocked_backlog.tmp" "$blocked_backlog"
    fi
    if ! handoff_ready; then
      deliver_pending
    fi
    if handoff_ready; then exit 0; fi
    watch_sleep "$tick" || exit 0
    continue
  fi
  now=$(cd "$cwd" 2>/dev/null && ANDERTON_WATCH_CLAIM="$record" "$scripts/waiting.sh" --blocked 2>/dev/null | grep '^=== ')
  if claim_lost || ! holds_lock; then exit 0; fi
  # A scan run while the file named another watch was not this one's to tell: waiting.sh confirms a watch by it.
  named_now=""; { read -r named_now _ <"$watcher"; } 2>/dev/null
  [ "$named_now" = "$$" ] || continue
  new=$( { printf '%s\n' "$now"; cat "$blocked_backlog" 2>/dev/null; } | grep -vxF -f "$reported" | sort -u | grep .)
  next_peers
  reset_batch_probes
  # Recover any interrupted digest replacement before running probes so a due quiet sweep cannot commit ahead of it.
  revalidate_digest
  custom_elapsed=0
  # Run all due fast local probes first (even when peers or blocked sessions are present) with fast_probe_timeout,
  # then run a due slow custom probe only when neither waiting.sh nor a fast probe reported a human blocker.
  fast_order="$(probe_last "$holders/$key.codex-probe") codex"
  if [ -n "$subagent_probe" ] && [ -d "$subagent_dir" ]; then
    fast_order="$fast_order
$(probe_last "$holders/$key.subagent-probe") subagents"
  fi
  fast_order="$fast_order
$(probe_last "$holders/$key.finished-probe") finished"
  if grep -qE '"mode"[[:space:]]*:[[:space:]]*"cloud"' "$holders"/workers/*.json 2>/dev/null; then
    fast_order="$fast_order
$(probe_last "$holders/$key.cloud-probe") cloud"
  fi
  sources=()
  while read -r _ source; do sources+=("$source"); done <<EOF
$(printf '%s\n' "$fast_order" | sort -s -n -k1,1)
EOF
  run_source() {
    local source=$1 run_cmd="" this_timeout=$fast_probe_timeout
    if [ "$source" = subagents ]; then
      probe=$subagent_probe every=60 probe_dir="$holders/$key.subagent-probe"
    elif [ "$source" = finished ]; then
      probe=$finished_probe every=60 probe_dir="$holders/$key.finished-probe"
    elif [ "$source" = cloud ]; then
      probe=$cloud_probe every=$cloud_every probe_dir="$holders/$key.cloud-probe"
    elif [ "$source" = codex ]; then
      every=${tick%%.*} probe_dir="$holders/$key.codex-probe"
    else
      probe=$(jq -r '.probe.command // empty' "$record" 2>/dev/null)
      [ -n "$probe" ] || return 0
      run_cmd=$probe
      this_timeout=$probe_timeout
      every=$(jq -r '.probe.every // 60 | floor' "$record" 2>/dev/null)
      probe_dir="$holders/$key.probe"
    fi
    last=$(probe_last "$probe_dir")
    # The interval holds across watches, so a busy source wakes the holder at most once per interval.
    if [ "$(( $(date +%s) - last ))" -ge "${every:-60}" ] && { [ "$source" != codex ] || select_worker_probe; }; then
      if [ "$source" = custom ]; then custom_began=$(date +%s); fi
      if [ "$source" = codex ]; then
        run_probe "$probe" "$this_timeout" || return 0
      else
        ANDERTON_AGY_WATCH_CLAIM="" run_probe "$probe" "$this_timeout" || return 0
      fi
      if [ "$source" = custom ]; then custom_elapsed=$(( $(date +%s) - custom_began )); fi
      # A run can take minutes: discard only if the role was actually lost (or lock/parent gone). If the same holder
      # merely re-claimed (watchGeneration changed), preserve the completed output so nothing is lost before handoff.
      if ! still_owns_claim || ! holds_lock || orphaned "$$" "$parent_pid"; then
        restore_probe_run "$probe_run" "$probe_dir" "$probe_prev_last"
        cleanup_batch_probes
        exit 0
      fi
      # And only if it is still the role's probe: a run of the one just replaced or removed tells nothing.
      if [ "$source" = custom ] && [ "$(jq -r '.probe.command // empty' "$record" 2>/dev/null)" != "$probe" ]; then
        rm -rf "$probe_run"
        rm -f "$probe_dir/failures" "$probe_dir/told"
        probe_news="" probe_alert="" probe_told=""
      fi
      if [ -n "$probe_news" ] || [ -n "$probe_repeat" ]; then
        if [ -n "$probe_news" ]; then
          route_probe || return 0
        else
          route_probe check || return 0
        fi
        # Routing can wait on other roles' locks: a probe replaced meanwhile tells nothing, and its bookmarks stay put.
        if [ "$source" = custom ] && [ "$(jq -r '.probe.command // empty' "$record" 2>/dev/null)" != "$probe" ]; then
          rm -rf "$probe_run"
          rm -f "$probe_dir/failures" "$probe_dir/told"
          probe_news="" probe_alert="" probe_told=""
        fi
      fi
      # Reporting probes join the same wake; quiet ones commit immediately unless a deferred digest entry
      # for this source still holds undelivered items whose bookmarks must not advance ahead of delivery.
      if [ -n "$probe_news" ] || [ -n "$probe_alert" ]; then
        if [ "$source" = codex ]; then
          merge_deferred_codex_probe
        fi
        merge_bookmarkless_deferred "$source" "$run_cmd"
        append_batch_probe "$source" "$run_cmd"
      elif [ -d "$digest_dir/probes/$source/run" ]; then
        rm -rf "$probe_run"
        probe_run=""
      else
        commit_probe || true
        probe_run=""
      fi
    fi
  }
  for source in ${sources[@]+"${sources[@]}"}; do
    if handoff_ready; then break; fi
    run_source "$source"
  done
  # With an already-reported blocker, deliver queued news and due digests before starting a potentially slow custom probe.
  # Quiet ticks still run the probe even if the blocker persists.
  if ! handoff_ready && [ -z "$new" ] && ! has_fast_human_block &&
    { [ -z "$now" ] || { [ "${#peers[@]}" -eq 0 ] && [ "${#batch_probe_sources[@]}" -eq 0 ] &&
      ! { digest_has_items && digest_is_due "$(date +%s)" "$(digest_every_sec)"; }; }; }; then
    run_source custom
  fi
  revalidate_digest
  has_urgent_peers=0 has_routine_peers=0 has_urgent_probe=0 is_urgent=0 digest_wake=0
  for pf in ${peer_files[@]+"${peer_files[@]}"}; do
    if peer_is_urgent "$pf"; then has_urgent_peers=1; break; fi
  done
  # Never starve an urgent peer sitting behind routine forwarded probe messages (count or byte cap).
  if [ "$has_urgent_peers" -eq 0 ] && [ "${#peers[@]}" -gt 0 ] && mailbox_has_urgent_peer; then
    next_peers urgent-only
    if [ "${#peers[@]}" -gt 0 ]; then has_urgent_peers=1; fi
  fi
  if [ "${#peers[@]}" -gt 0 ] && [ "$has_urgent_peers" -eq 0 ]; then has_routine_peers=1; fi
  i_u=0
  while [ "$i_u" -lt "${#batch_probe_sources[@]}" ]; do
    if batch_probe_is_urgent "$i_u"; then has_urgent_probe=1; break; fi
    i_u=$((i_u + 1))
  done
  if [ -n "$new" ] || [ "$has_urgent_peers" -eq 1 ] || [ "$has_urgent_probe" -eq 1 ]; then
    is_urgent=1
  fi
  d_every=$(digest_every_sec)
  now_ts=$(date +%s)
  if [ "$is_urgent" -eq 0 ] && { [ "${#batch_probe_sources[@]}" -gt 0 ] || [ "$has_routine_peers" -eq 1 ] || digest_has_items; }; then
    if [ "$d_every" -gt 0 ] && ! digest_is_due "$now_ts" "$d_every"; then
      if [ "${#batch_probe_sources[@]}" -gt 0 ] || [ "$has_routine_peers" -eq 1 ]; then
        if ! save_batch_to_digest "$now_ts" "$has_routine_peers"; then
          cleanup_batch_probes
        fi
        peers=() peer_files=()
      fi
    else
      digest_wake=1
      if [ "$d_every" -eq 0 ]; then digest_wake=0; fi
      load_deferred_probes
      # Drop stale peers-waiting marker if no mailbox peers remain when digest flushes.
      if [ "${#peers[@]}" -eq 0 ] && [ -e "$digest_dir/peers-waiting" ]; then
        rm -f "$digest_dir/peers-waiting"
        digest_has_items || rm -rf "$digest_dir"
      fi
    fi
  elif [ "$is_urgent" -eq 1 ]; then
    # Optional short burst debounce when a fast urgent trigger fired without a slow custom probe already running longer.
    if ! handoff_ready && coalesce_enabled && awk -v e="$custom_elapsed" -v c="$coalesce_sec" 'BEGIN { exit !(e + 0 <= c + 0) }'; then
      sleep "$coalesce_sec"
      if claim_lost || ! holds_lock || orphaned "$$" "$parent_pid"; then
        cleanup_batch_probes
        exit 0
      fi
      named_now=""; { read -r named_now _ <"$watcher"; } 2>/dev/null
      if [ "$named_now" != "$$" ]; then
        cleanup_batch_probes
        continue
      fi
      now=$(cd "$cwd" 2>/dev/null && ANDERTON_WATCH_CLAIM="$record" "$scripts/waiting.sh" --blocked 2>/dev/null | grep '^=== ')
      if claim_lost || ! holds_lock; then
        cleanup_batch_probes
        exit 0
      fi
      named_now=""; { read -r named_now _ <"$watcher"; } 2>/dev/null
      if [ "$named_now" != "$$" ]; then
        cleanup_batch_probes
        continue
      fi
      new=$( { printf '%s\n' "$new"; printf '%s\n' "$now"; cat "$blocked_backlog" 2>/dev/null; } | grep -vxF -f "$reported" | sort -u | grep .)
      next_peers
      if [ "$has_urgent_peers" -eq 1 ]; then
        co_has_urg=0
        for pf in ${peer_files[@]+"${peer_files[@]}"}; do
          if peer_is_urgent "$pf"; then co_has_urg=1; break; fi
        done
        if [ "$co_has_urg" -eq 0 ] && mailbox_has_urgent_peer; then
          next_peers urgent-only
        fi
      fi
      filter_replaced_custom_probes
    fi
    load_deferred_probes
  fi
  if [ -n "$new" ] || [ "${#peers[@]}" -gt 0 ] || [ "${#batch_probe_sources[@]}" -gt 0 ]; then
    # Pack urgent probes ahead of routine probes so urgent output always gets byte-cap priority.
    if [ "${#batch_probe_sources[@]}" -gt 1 ]; then
      urg_idxs=() rtn_idxs=()
      i_p=0
      while [ "$i_p" -lt "${#batch_probe_sources[@]}" ]; do
        if [ "${batch_probe_from_digest[$i_p]:-}" != 1 ] && batch_probe_is_urgent "$i_p"; then
          urg_idxs+=("$i_p")
        else
          rtn_idxs+=("$i_p")
        fi
        i_p=$((i_p + 1))
      done
      if [ "${#urg_idxs[@]}" -gt 0 ] && [ "${#rtn_idxs[@]}" -gt 0 ]; then
        compact_batch_probes ${urg_idxs[@]+"${urg_idxs[@]}"} ${rtn_idxs[@]+"${rtn_idxs[@]}"}
      fi
    fi
    if ! prepare_notice; then
      cleanup_batch_probes
      watch_sleep "$tick" || exit 0
      continue
    fi
    if [ "$runtime" = codex ] || [ "$runtime" = agy ]; then
      # Staged once, then committed under the repository lock for the claim this watch serves once it has the notice;
      # the block and probe bookmarks advance only then, and until then it stays staged for the next pass.
      staged_sources=(${batch_probe_sources[@]+"${batch_probe_sources[@]}"})
      staged_had_peers=0
      [ "${#peers[@]}" -eq 0 ] || staged_had_peers=1
      if stage_delivery; then
        prune_digest "$staged_had_peers" ${staged_sources[@]+"${staged_sources[@]}"}
        rm -f "$blocked_backlog"
        if ! handoff_ready; then
          deliver_pending || true
        fi
      fi
    else
      # No lock: the mailbox is this watch's alone to take from, so a busy repository only delays the next pass.
      still_holds_role || { cleanup_batch_probes; exit 0; }
      trap 'exit 143' TERM
      if ! printf '%s' "$notice_body" >&2; then
        cleanup_batch_probes
        exit 0
      fi
      trap - TERM
      for p_id in ${peers[@]+"${peers[@]}"}; do
        mark_peer_attempt "$p_id"
      done
      commit_blocked
      committed_sources=(${batch_probe_sources[@]+"${batch_probe_sources[@]}"})
      committed_had_peers=0
      [ "${#peers[@]}" -eq 0 ] || committed_had_peers=1
      if commit_batch_probes; then
        prune_digest "$committed_had_peers" ${committed_sources[@]+"${committed_sources[@]}"}
      fi
      exit 2
    fi
  fi
  if [ "$runtime" = claude ] && [ "$(( $(date +%s) - started ))" -ge "$renew" ]; then
    echo "Anderton watch: renewing before Claude Code's time limit on this watch. Nothing is new; end your turn and it starts again." >&2
    exit 2
  fi
  if handoff_ready; then exit 0; fi
  watch_sleep "$tick" || exit 0
done
exit 0
