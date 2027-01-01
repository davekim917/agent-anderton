#!/usr/bin/env bash
# Claim the Anderton role for the calling Claude Code or Codex session, in that session's repository, or with
# --project <name> the role for one named project within it, which has its own Anderton. --scope is the
# earlier name of --project and still works. --rebind, which watch.sh runs, only takes back a role this
# session already had: it refuses unless the record names this process, or names this session's id and a
# holder that is no longer live (a resumed session runs as a new process; a restarted one has a new start time), or this
# session is where Claude Code moved the holder's conversation (continues_holder in session-lib.sh).
# --probe <command> names a script watch.sh runs every --probe-every seconds (default 60) for this role, waking
# the holder when it prints something; --no-probe removes it. A claim that names neither keeps the role's probe.
# Each claim has a claimId, kept by the same session and new for any other; a project role's claim emits a start
# event to ANDERTON_EVENT_COMMAND when the host sets one (see emit_event in session-lib.sh).
# The role's SQLite handoff DB (handoff_db_path in session-lib.sh) is opened when absent, never clears existing rows,
# preserves any legacy .md read-only, and prints its status line.
# Exit 0: claimed (or already held by this session). Exit 10: --rebind moved the role here from the session this
# conversation was moved from. Exit 3: held by another live session, or this
# session already holds another role in the repository.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

require_tools claim.sh

agy_relaunch="quit agy and reopen it in this pane with: agy --dangerously-skip-permissions --conversation=${ANTIGRAVITY_CONVERSATION_ID:-<the id agy prints as it quits>}, which keeps this conversation"
if [ -n "${ANDERTON_AGY_SANDBOXED:-}" ]; then
  echo "This agy session runs its commands in agy's terminal sandbox (its auto mode), which hides herdr and the agy process from them, so it cannot hold an Anderton role. To make it an Anderton, $agy_relaunch, then run /anderton again." >&2
  exit 1
fi
sid=$(invoking_session)
[ -n "$sid" ] || { echo "Run claim.sh from the designated Claude Code, Codex or agy session." >&2; exit 1; }
usage="usage: claim.sh [--project <name>] [--take-over | --rebind] [--probe <command> [--probe-every <seconds>] | --no-probe] [--digest-every <seconds>]"
force="" scope="" rebind="" probe="" every="" probe_set="" digest_every="" digest_set=""
while [ $# -gt 0 ]; do
  case $1 in
    --take-over) force=1 ;;
    --rebind) rebind=1 ;;
    --project | --scope | --probe | --probe-every | --digest-every)
      if [ -z "${2:-}" ]; then echo "$usage" >&2; exit 2; fi
      case $1 in
        --probe) probe=$2 probe_set=1 ;;
        --probe-every) every=$2 ;;
        --digest-every) digest_every=$2 digest_set=1 ;;
        *) scope=$2 ;;
      esac
      shift
      ;;
    --no-probe) probe="" probe_set=1 ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
  shift
done
# Every reader takes a name back through command substitution, which drops a trailing newline: such a name would be
# one name when claimed and another when read. The bytes are listed, since [[:cntrl:]] follows the locale.
ascii_controls=$(printf '\001\002\003\004\005\006\007\010\011\012\013\014\015\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037\177')
case $scope in
  *["$ascii_controls"]*) echo "A project name cannot contain a newline or other ASCII control character." >&2; exit 2 ;;
esac
if [ -n "$every" ]; then
  case $every in
    *[!0-9]*) every=0 ;;
  esac
  if [ "$every" -lt 10 ] || [ -z "$probe" ]; then
    echo "--probe-every takes whole seconds, 10 or more, with --probe." >&2
    exit 2
  fi
fi
if [ -n "$digest_set" ]; then
  case $digest_every in
    '' | *[!0-9]*)
      echo "--digest-every takes whole seconds, 0 or more." >&2
      exit 2
      ;;
  esac
fi

provider=$(invoking_provider)
pid=$(invoking_pid)
codex_home="" codex_dir="" name="" agy_pane="" agy_socket="" agy_dir="" agy_pid="" agy_start="" agy_home="" agy_conv="" agy_dirs=()
root=$(invoking_root)
if [ "$provider" = agy ]; then
  agy_pane=${HERDR_PANE_ID:-} agy_socket=${HERDR_SOCKET_PATH:+$(resolve_path "$HERDR_SOCKET_PATH")} agy_dir=${ANDERTON_AGY_DIR:-}
  if [ -z "$agy_pane" ] || [ -z "$agy_socket" ] || [ -z "$agy_dir" ]; then
    echo "An agy Anderton claims only from an agy session inside herdr." >&2
    exit 1
  fi
  name=${ANDERTON_AGY_NAME:-agy-$(basename "$agy_dir")${scope:+-$scope}}
  name=$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '-')
  if [ "$(project_root "$agy_dir")" != "$root" ]; then
    echo "agy session $sid runs in another repository: $agy_dir." >&2
    exit 1
  fi
  agy_pid=${ANDERTON_AGY_PID:-}
  case $agy_pid in '' | *[!0-9]*) agy_start="" ;; *) agy_start=$(proc_start "$agy_pid") ;; esac
  if [ -z "$agy_start" ]; then
    echo "An agy Anderton claims only from an agy session inside herdr, while it runs." >&2
    exit 1
  fi
  if ! descends_from "$agy_pid"; then
    echo "This shell does not run under agy process $agy_pid, so it cannot claim for that session." >&2
    exit 1
  fi
  # What agy loads comes from its own home, whatever this shell's HOME says.
  agy_home=$(proc_home "$agy_pid")
  if [ -z "$agy_home" ] || [ ! -d "$agy_home" ]; then
    echo "Could not read the home agy process $agy_pid runs with, so the configuration it loads could not be checked." >&2
    exit 1
  fi
  HOME=$agy_home require_registered_agy_copy
  # agy loads workspace hooks from each directory between its working directory and the top of the checkout.
  agy_cwd=$(proc_cwd "$agy_pid")
  case $agy_cwd in
    "$agy_dir" | "$agy_dir"/*) ;;
    *)
      echo "Could not place agy process $agy_pid's working directory (${agy_cwd:-unreadable}) in $agy_dir, so the hooks it loads could not be checked." >&2
      exit 1
      ;;
  esac
  agy_dirs=("$agy_cwd")
  while [ "$agy_cwd" != "$agy_dir" ]; do
    agy_cwd=$(dirname "$agy_cwd")
    agy_dirs+=("$agy_cwd")
  done
  workspaces=()
  for d in "${agy_dirs[@]}"; do workspaces+=(--workspace "$d"); done
  # The claim is live only while herdr shows this agy in this pane and checkout, so one it would read as gone is refused.
  probe_record=$(mktemp "${TMPDIR:-/tmp}/anderton-agy.XXXXXX") || exit 1
  jq -nc --arg socket "$agy_socket" --arg pane "$agy_pane" --arg dir "$agy_dir" --arg pid "$agy_pid" --arg start "$agy_start" \
    '{socket: $socket, pane: $pane, dir: $dir, agyPid: ($pid | tonumber), agyStart: $start}' > "$probe_record"
  agy_check "$probe_record"
  rm -f "$probe_record"
  if [ "$agy_state" = unknown ]; then
    echo "herdr gave no readable answer about the process in pane $agy_pane (herdr pane process-info, which herdr 0.9.5 has), so whether this agy holds the role could never be told: update herdr, then claim again." >&2
    exit 1
  elif [ "$agy_state" != running ]; then
    echo "herdr does not show this agy in pane $agy_pane, in $agy_dir (it shows ${agy_agent:-no agent}${agy_cwd:+ in $agy_cwd}), so the claim could not be held." >&2
    exit 1
  fi
  if ! out=$(HOME=$agy_home "$anderton_scripts/agy-hooks.sh" check "${workspaces[@]}" 2>&1); then
    echo "$out
agy would run unguarded, so this session cannot hold an Anderton role." >&2
    exit 1
  fi
  # How agy was started: without this flag it asks before commands it does not auto-approve.
  case $(ps -o args= -p "$agy_pid" 2>/dev/null) in
    *--dangerously-skip-permissions*) agy_prompts="" ;;
    *) agy_prompts=1 ;;
  esac
elif [ "$provider" = codex ]; then
  codex_home=$(invoking_codex_home) || { echo "Could not resolve the Codex home." >&2; exit 1; }
  identity=$("$anderton_scripts/codex-worker.py" identity "$codex_home" "$sid") || exit 1
  codex_dir=$(printf '%s' "$identity" | jq -r .dir)
  name=$(printf '%s' "$identity" | jq -r .name)
  if [ "$(project_root "$codex_dir")" != "$root" ]; then
    echo "Codex thread $sid belongs to another repository: $codex_dir." >&2
    exit 1
  fi
elif [ -z "$pid" ]; then
  echo "Cannot find the pid of session $sid under $sessions." >&2
  exit 1
fi
role="Anderton for $root"
if [ -n "$scope" ]; then role="$role, project $scope"; fi
state=$(holder_path "$root" "$scope")
mkdir -p "$holders"
take_repository_lock "$root"
worker=$(managed_invoker "$root" "$provider" "$sid" "${codex_home:-$pid}" "$codex_dir")
if [ -n "$worker" ]; then
  echo "This session is managed as worker '$(jq -r .name "$worker")'. Its Anderton must release it before it can claim a role."
  exit 3
fi

record=$(holder_record "$root" "$scope")
# Read the claim and open locks under the repository lock. The holder's turn end can move the claim after /clear.
if [ "$provider" = agy ]; then
  agy_open_conversations=$(agy_presence_ids "$agy_pid" "$agy_home" | sort -u)
  prev_conv=$(jq -r --arg pid "$agy_pid" --arg start "$agy_start" '
    select(.provider == "agy" and (.agyPid | tostring) == $pid and .agyStart == $start) |
    .agyConversation // empty' "${record:-/dev/null}" 2>/dev/null || true)
  tool_conv=${ANTIGRAVITY_CONVERSATION_ID:-}
  if [ -n "$prev_conv" ] && [[ "$prev_conv" != *$'\n'* ]] &&
    grep -Fxq -- "$prev_conv" <<< "$agy_open_conversations"; then
    if [ -n "$tool_conv" ] && [ "$tool_conv" != "$prev_conv" ]; then
      echo "$role is held by another conversation in this agy process."
      exit 3
    fi
    agy_conv=$prev_conv
  else
    case $agy_open_conversations in
      *$'\n'*)
        if [ -z "$tool_conv" ] || [[ "$tool_conv" == *$'\n'* ]] ||
          ! grep -Fxq -- "$tool_conv" <<< "$agy_open_conversations"; then
          echo "This agy process has multiple conversations open and this shell does not identify a held conversation, so no role was claimed."
          exit 1
        fi
        agy_conv=$tool_conv
        ;;
      *) agy_conv=$agy_open_conversations ;;
    esac
  fi
fi
# One session holding two roles is the one control session doing two jobs again. A Codex thread is one session on
# whichever account's home it runs.
while IFS= read -r other; do
  if [ -n "$other" ] && [ "$other" != "$state" ] && [ "$other" != "$record" ] &&
    { caller_matches_claim "$other" || { [ "$provider" = codex ] && [ "$(record_provider "$other")" = codex ] &&
      [ "$(jq -r '.sessionId // empty' "$other")" = "$sid" ]; }; }; then
    held=$(jq -r 'if .scope then "project \(.scope)" else "the repository role" end' "$other" 2>/dev/null || true)
    echo "This session already holds ${held:-another role} in $root. One session holds one role."
    exit 3
  fi
done <<EOF
$(project_holders "$root")
EOF
# A claim whose move to another account stopped before handing it over follows its thread to the home that last ran
# it, once no other role is this session's.
if [ "$provider" = codex ] && [ -n "$record" ] && [ "$(record_provider "$record")" = codex ] &&
  [ "$(jq -r '.sessionId // empty' "$record")" = "$sid" ] && [ "$(jq -r '.codexHome // empty' "$record")" != "$codex_home" ] &&
  [ "$(codex_thread_home "$sid" || true)" = "$codex_home" ]; then
  # The old home's watch would keep the job this claim's new watch needs.
  stop_codex_watch "$record"
  set_codex_home "$record" "$codex_home" || exit 1
fi

followed="" moved_at=""
if [ -n "$rebind" ]; then
  if [ -z "$record" ]; then
    exit 3
  elif caller_matches_claim "$record"; then
    :
  elif [ "$provider" = claude ] && continues_holder "$record" "$sid" "$pid"; then
    followed=1
  elif [ "$provider" != claude ] || [ "$(record_provider "$record")" != claude ] ||
    [ "$(jq -r '.sessionId // empty' "$record" 2>/dev/null || true)" != "$sid" ] ||
    [ "$(claim_state "$record")" != gone ]; then
    exit 3
  fi
fi

# Its own Claude session, resumed in another process, re-claims; anyone else only a role with no holder, judged once, as
# release.sh does: a holder that cannot be ruled out is not displaced without --take-over.
if [ -n "$record" ] && [ -z "$force$followed" ] && ! caller_matches_claim "$record" &&
  ! { [ "$provider" = claude ] && [ "$(record_provider "$record")" = claude ] &&
    [ "$(jq -r '.sessionId // empty' "$record" 2>/dev/null || true)" = "$sid" ]; }; then
  health=$(role_liveness "$record")
  if [ "$health" != vacant ]; then
    hname=$(claim_name "$record")
    if [ "$(record_provider "$record")" = claude ]; then
      hpid=$(jq -r '.pid // empty' "$record")
      hsid=$(jq -r '.sessionId // empty' "$sessions/$hpid.json" 2>/dev/null || true)
      if [ "$health" = live ]; then
        echo "$role is held by live session '${hname:-unknown}' (pid $hpid, session ${hsid:-unknown})."
      else
        echo "$role is held by session '${hname:-unknown}' (pid $hpid, session ${hsid:-unknown}), whose end cannot be confirmed (liveness: $health)."
      fi
    else
      hsid=$(jq -r '.sessionId // empty' "$record" 2>/dev/null || true)
      echo "$role is held by $(record_provider "$record") session ${hsid:-unknown} (${hname:-unknown}, liveness: $health)."
    fi
    case $health in
      "unknown: "*) echo "Whether that holder has ended cannot be told: ${health#unknown: }. Resolve that, then claim again; or rerun with --take-over only if the user says the holder has ended." ;;
      *) echo "Rerun with --take-over only if the user says so." ;;
    esac
    exit 3
  fi
fi

# The probe belongs to the role, not the session: a rebind, a take-over and a plain re-claim keep it.
old_probe=$(jq -r '.probe.command // empty' "${record:-/dev/null}" 2>/dev/null || true)
if [ -n "$probe_set" ]; then
  kept=$(jq -nc --arg c "$probe" --arg e "${every:-60}" 'if $c == "" then null else {command: $c, every: ($e | tonumber)} end')
else
  kept=$(jq -c '.probe // null' "${record:-/dev/null}" 2>/dev/null || true)
fi
# A probed agy role requires the schedule PreToolUse timer-gate hook in hooks.json; validate before mutating probe state.
if [ "$provider" = agy ] && [ "$kept" != null ] && [ -n "$kept" ]; then
  if ! out=$(HOME=$agy_home "$anderton_scripts/agy-hooks.sh" check --require-timer-gate "${workspaces[@]}" 2>&1); then
    echo "$out
A probed agy role requires the schedule timer-gate hook; upgrade hooks.json and restart agy, or claim with --no-probe." >&2
    exit 1
  fi
fi
# A different probe starts with no failures or alerts of the old one's to inherit.
if [ -n "$probe_set" ] && [ "$probe" != "$old_probe" ]; then
  rm -f "${state%.json}.probe/failures" "${state%.json}.probe/alerted" "${state%.json}.probe/told" "${state%.json}.probe/last"
fi
# Digest pacing belongs to the role too: a rebind, take-over or plain re-claim keeps any explicit setting.
old_digest=$(jq -r 'if has("digestEvery") and (.digestEvery | type) == "number" then (.digestEvery | floor | tostring) else "" end' "${record:-/dev/null}" 2>/dev/null || true)
if [ -n "$digest_set" ]; then
  kept_digest=$(jq -nc --arg d "$digest_every" '($d | tonumber)')
elif [ -n "$old_digest" ]; then
  kept_digest=$(jq -nc --arg d "$old_digest" '($d | tonumber)')
else
  kept_digest=null
fi
started=$(jq -r '.startedAt // empty | floor' "$sessions/$pid.json" 2>/dev/null || true)
proc_started=""
if [ "$provider" = claude ]; then proc_started=$(proc_start "$pid"); fi
peer=null
claude_report_since=""
previous_claude=null
if [ "$provider" = codex ] || [ "$provider" = agy ]; then
  if [ -n "$record" ]; then
    if [ "$(record_provider "$record")" != claude ]; then
      claude_report_since=$(jq -r '.claudeReportSince // .claimedAt // empty' "$record")
      previous_claude=$(jq -c '.claudeReportPreviousHolder // null' "$record")
    else
      previous_claude=$(jq -c '{sessionId,pid}' "$record")
    fi
  fi
  claude_report_since=${claude_report_since:-$(python3 -c 'from datetime import datetime, timezone; print(datetime.now(timezone.utc).isoformat())')}
fi
# The same holder: its session id, the session its conversation was moved into, or for agy the same agy process, whatever
# session id an earlier version recorded.
same_holder=$followed
if [ -n "$record" ] && { [ "$(jq -r '.sessionId // empty' "$record")" = "$sid" ] ||
  { [ "$provider" = agy ] && [ "$(record_provider "$record")" = agy ] && caller_matches_claim "$record"; }; }; then
  same_holder=1
fi
if [ -n "$same_holder" ] && { [ -n "$rebind" ] || caller_matches_claim "$record"; }; then
  peer=$(jq -c '.peerMessage // null' "$record")
fi
# The same holder keeps its claim's id through a re-claim, a rebind and a resume; any other session gets a new one.
claim_id=""
if [ -n "$same_holder" ]; then
  claim_id=$(jq -r '.claimId // empty' "$record" 2>/dev/null || true)
fi
claim_id=${claim_id:-$(new_claim_id)} || { echo "Could not make a claim id." >&2; exit 1; }
watch_gen=""
if [ "$provider" = agy ] || [ "$provider" = codex ]; then
  watch_gen=$(new_claim_id) || { echo "Could not make a watch generation id." >&2; exit 1; }
fi
if [ -n "$same_holder" ] && [ -z "$agy_conv" ]; then agy_conv=$(jq -r '.agyConversation // empty' "$record" 2>/dev/null || true); fi
# An agy that resumed the claim's conversation keeps the claim's session id too: what was staged for it is kept under it.
if [ -n "$same_holder" ] && [ "$provider" = agy ] && [ "$(record_provider "$record")" = agy ]; then
  sid=$(jq -r '.sessionId // empty' "$record" 2>/dev/null || true)
  sid=${sid:-$(invoking_session)}
fi
# A take-over from another holder, whether or not it still runs, is logged once the claim has changed, so a mistaken
# one is seen and handed back; so is a role that followed its conversation, marked as that. The displaced
# holder is the one the claim names: by now the registry may give its pid to another session.
displaced="" dprovider="" dsid="" dname=""
if [ -n "$record" ] && { [ -n "$followed" ] || { [ -n "$force" ] && [ -z "$same_holder" ]; }; }; then
  displaced=1
  dprovider=$(record_provider "$record" || true)
  dprovider=${dprovider:-unknown}
  dsid=$(jq -r '.sessionId // empty' "$record" 2>/dev/null || true)
  dname=$(jq -r '.name // empty' "$record" 2>/dev/null || true)
  dfrom=$(jq -c --arg provider "$dprovider" '{provider: $provider, sessionId, pid, name, claimId} | with_entries(select(.value != null))' \
    "$record" 2>/dev/null) || dfrom="{\"provider\":\"$dprovider\"}"
  taker_name=$name
  if [ "$provider" = claude ]; then taker_name=$(jq -r '.name // empty' "$sessions/$pid.json" 2>/dev/null || true); fi
  hand_back="$(printf '%q' "$anderton_scripts/claim.sh")${scope:+ --project $(printf '%q' "$scope")} --take-over"
fi
# A claim is taken along only by a move later than its movesAfter: when it was made, or for one that followed a move, that
# move, so that the next one counts however late this one was followed. A rebind keeps it, since it claims nothing new.
moves_after=$moved_at
if [ -n "$rebind" ] && [ -z "$followed" ] && [ "$provider" = claude ]; then
  moves_after=$(jq -r '.movesAfter // (.claimedAt | fromdateiso8601 + 1 | todate)' "$record" 2>/dev/null || true)
fi
jq -nc --arg root "$root" --arg scope "$scope" --arg pid "$pid" --arg started "$started" --arg proc_started "$proc_started" --arg sid "$sid" \
  --arg provider "$provider" --arg codex_home "$codex_home" --arg codex_dir "$codex_dir" --arg name "$name" \
  --arg claude_report_since "$claude_report_since" --argjson previous_claude "$previous_claude" \
  --arg agy_pane "$agy_pane" --arg agy_socket "$agy_socket" --arg agy_dir "$agy_dir" --arg agy_pid "$agy_pid" --arg agy_start "$agy_start" \
  --arg agy_home "$agy_home" --arg agy_conv "$agy_conv" --argjson agy_dirs "$(jq -nc '$ARGS.positional' --args ${agy_dirs[@]+"${agy_dirs[@]}"})" \
  --arg claude_name "$(if [ "$provider" = claude ]; then jq -r '.name // empty' "$sessions/$pid.json" 2>/dev/null || true; fi)" \
  --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson probe "${kept:-null}" --argjson digest_every "${kept_digest:-null}" --argjson peer "$peer" --arg claim_id "$claim_id" \
  --arg watch_gen "$watch_gen" --arg moves_after "$moves_after" \
  'def stamp: (. * 1000 | floor) as $ms | ($ms / 1000 | floor | todate | rtrimstr("Z")) + "." + ("00\($ms % 1000)" | .[-3:]) + "Z";
  {root: $root, scope: (if $scope == "" then null else $scope end), provider: $provider,
    sessionId: $sid, claimId: $claim_id, claimedAt: $at, inbox: "mailbox-1"}
   + (if $provider == "codex" then {codexHome: $codex_home, dir: $codex_dir, name: $name, watchGeneration: $watch_gen,
                                    claudeReportSince: $claude_report_since, claudeReportPreviousHolder: $previous_claude}
      elif $provider == "agy" then {dir: $agy_dir, name: $name, pane: $agy_pane, socket: $agy_socket, agyPid: ($agy_pid | tonumber), agyStart: $agy_start,
                                    agyHome: $agy_home, agyWorkspaces: $agy_dirs, watchGeneration: $watch_gen,
                                    claudeReportSince: $claude_report_since, claudeReportPreviousHolder: $previous_claude}
                                   + (if $agy_conv == "" then {} else {agyConversation: $agy_conv} end)
      else {pid: ($pid | tonumber), startedAt: ($started | tonumber? // null)}
           + (if $proc_started == "" then {} else {procStart: $proc_started} end)
           + (if $claude_name == "" then {} else {name: $claude_name} end)
           + {movesAfter: (if $moves_after == "" then now | stamp else $moves_after end)} end)
   + (if $probe == null then {} else {probe: $probe} end)
   + (if $digest_every == null then {} else {digestEvery: $digest_every} end)
   + (if $peer == null then {} else {peerMessage: $peer} end)' > "$state.tmp"
# Once more, now that nothing is left but to write it: the old session may have been used while this ran.
if [ -n "$followed" ] && ! continues_holder "$record" "$sid" "$pid"; then
  rm -f "$state.tmp"
  exit 3
fi
mv "$state.tmp" "$state"
logged=""
if [ -n "$displaced" ]; then
  if jq -nc --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg key "$(basename "$state" .json)" --arg role "$role" \
    --argjson from "$dfrom" --arg provider "$provider" --arg sid "$sid" --arg name "$taker_name" --arg claim_id "$claim_id" \
    --arg followed "$followed" \
    '{at: $at, key: $key, role: $role, from: $from,
      to: ({provider: $provider, sessionId: $sid, name: $name, claimId: $claim_id} | with_entries(select(.value != "")))}
     + (if $followed == "" then {} else {followed: true} end)' \
    >> "$holders/takeovers.log" 2>/dev/null; then
    logged=1
  else
    # A reader that has gone makes the write fail rather than end the script: the take-over is made.
    trap '' PIPE
    echo "Warning: could not log the take-over in $holders/takeovers.log." >&2 || true
    trap - PIPE
  fi
fi
# The machine-wide file now speaks for no project, so nothing reads a stale holder from it.
if [ "$record" = "$legacy_holder" ]; then mv "$legacy_holder" "$legacy_holder.migrated"; fi
# A rebind runs on every turn's end; only a claim starts the role's thread on the host.
if [ -z "$rebind" ]; then emit_event "$claim_id" "$scope" start; fi
# The claim is made by now: a handoff DB that cannot be opened is a warning.
init_handoff_db() {
  local handoff_db handoff_legacy
  handoff_db=$(handoff_db_path "$state")
  handoff_legacy=$(handoff_path "$state")
  if ! (
    umask 077
    python3 -B "$anderton_scripts/handoff.py" init --db="$handoff_db" --role="$role" --root="$root" \
      --scope="$scope" --legacy-md="$handoff_legacy" --claim-id="$claim_id" >/dev/null
  ) 2>/dev/null; then
    echo "Warning: could not open the handoff DB $handoff_db. Make its directory writable, or set ANDERTON_HANDOFF_DIR, and claim again." >&2
  else
    echo "$(handoff_line "$state") Run handoff.sh show."
  fi
}
# The workers of a claim that moved report to its new session from here on, and to it alone. The new holder hears so from
# the call that made the move, and which records it could not change: the move stands without them.
if [ -n "$followed" ]; then
  to=$(reports_to "$taker_name" "$sid" claude "$scope" "$claim_id")
  told="" left=""
  # shellcheck disable=SC2016 # jq expands the filter variables.
  theirs=$(jq_files -r --arg root "$root" --arg claim "$claim_id" --arg sid "$dsid" 'select(.root == $root and
    (if .spawnerClaimId then .spawnerClaimId == $claim else .spawnerSession == $sid end)) | "\(if .mode == "cloud" then .mode else .provider // "claude" end)\t\(input_filename)"' \
    -- "$holders"/workers/*.json)
  while IFS=$'\t' read -r w_provider w; do
    [ -n "$w" ] || continue
    w_name=$(basename "$w" .json)
    if ! redirect_worker "$w" "$to"; then left="$left${left:+, }$w_name"
    elif [ "$w_provider" = claude ]; then told="$told${told:+, }$w_name"; fi
  done <<< "$theirs"
  echo "This conversation was moved here from Claude Code session $dsid, and its role ($role) came with it: the same claim, workers, probe and mailbox. There is nothing to claim. The earlier session holds no role now: if its tab is still open, tell the user it can be closed."
  [ -z "$told" ] || echo "These workers now report to this session: $told. Tell each of them so once by SendMessage, so that it answers this session's address: the name in its brief can still reach the earlier tab."
  [ -z "$left" ] || echo "The records of these workers could not be changed, so they still name the earlier session: $left. For each, run $(printf '%q' "$anderton_scripts/adopt.sh") <name>."
  init_handoff_db
  # The caller announces a move only when this call made it.
  exit 10
fi
# Waits briefly for the newly launched replacement watch (serving $watch_gen) to prove it opened .watch.flock and
# queued on .watch.next.gen (or already published .watch/.watch.gen). Never stops a prior holder or waiter unless the
# replacement is confirmed live.
wait_replacement_ready() {
  local state_file=$1 mode=$2 gen=$3 old_pid=${4:-} gp="" gv="" wp="" _f="" _p="" ws=""
  for _ in $(seq 1 50); do
    gp="" gv=""
    if { read -r gp gv < "${state_file%.json}.watch.next.gen"; } 2>/dev/null &&
      [ -n "$gp" ] && [ "$gv" = "$gen" ] && kill -0 "$gp" 2>/dev/null; then
      return 0
    fi
    wp="" ws=""
    if { read -r wp _f _p ws < "${state_file%.json}.watch"; } 2>/dev/null &&
      [ -n "$wp" ] && [ "$wp" != "$old_pid" ] &&
      [ "$(cat "${state_file%.json}.watch.gen" 2>/dev/null)" = "$wp" ] &&
      watch_pid_matches_claim "$wp" "$ws" "$state_file" "$mode"; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}
stop_prior_waiter() {
  local state_file=$1 mode=$2 next_pid=$3 next_start=$4 target=""
  [ -n "$next_pid" ] && [ -n "$next_start" ] || return 0
  watch_pid_matches_claim "$next_pid" "$next_start" "$state_file" "$mode" || return 0
  if [ "$mode" = agy ] && kill -0 -- "-$next_pid" 2>/dev/null; then target=-$next_pid; else target=$next_pid; fi
  kill -TERM -- "$target" 2>/dev/null || true
  for _ in $(seq 1 50); do
    kill -0 -- "$target" 2>/dev/null || break
    sleep 0.1
  done
  if watch_pid_matches_claim "$next_pid" "$next_start" "$state_file" "$mode"; then
    kill -KILL -- "$target" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 -- "$target" 2>/dev/null || break
      sleep 0.1
    done
  fi
  drop_watch_next_token "${state_file%.json}.watch" "$next_pid $next_start"
}
is_legacy_holder() {
  local state_file=$1 mode=$2 old_watch="" _for="" _parent="" old_start=""
  { read -r old_watch _for _parent old_start < "${state_file%.json}.watch"; } 2>/dev/null || return 1
  case $old_watch in '' | *[!0-9]*) return 1 ;; esac
  if [ "$mode" = agy ]; then
    if [ "$(cat "${state_file%.json}.watch.agy-inbox" 2>/dev/null)" = "$old_watch" ] &&
      [ "$(cat "${state_file%.json}.watch.gen" 2>/dev/null)" = "$old_watch" ]; then
      return 1
    fi
  elif [ "$(cat "${state_file%.json}.watch.gen" 2>/dev/null)" = "$old_watch" ]; then
    return 1
  fi
  watch_pid_matches_claim "$old_watch" "$old_start" "$state_file" "$mode"
}
stop_legacy_holder() {
  local state_file=$1 mode=$2 old_watch="" _for="" _parent="" old_start="" target=""
  { read -r old_watch _for _parent old_start < "${state_file%.json}.watch"; } 2>/dev/null || return 1
  case $old_watch in '' | *[!0-9]*) return 1 ;; esac
  if [ "$mode" = agy ]; then
    if [ "$(cat "${state_file%.json}.watch.agy-inbox" 2>/dev/null)" = "$old_watch" ] &&
      [ "$(cat "${state_file%.json}.watch.gen" 2>/dev/null)" = "$old_watch" ]; then
      return 1
    fi
  elif [ "$(cat "${state_file%.json}.watch.gen" 2>/dev/null)" = "$old_watch" ]; then
    return 1
  fi
  watch_pid_matches_claim "$old_watch" "$old_start" "$state_file" "$mode" || return 1
  if [ "$mode" = agy ] && kill -0 -- "-$old_watch" 2>/dev/null; then target=-$old_watch; else target=$old_watch; fi
  process_start_matches "$old_watch" "$old_start" || return 1
  kill -TERM -- "$target" 2>/dev/null || true
  for _ in $(seq 1 50); do
    kill -0 -- "$target" 2>/dev/null || break
    sleep 0.1
  done
  if watch_pid_matches_claim "$old_watch" "$old_start" "$state_file" "$mode"; then
    kill -KILL -- "$target" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 -- "$target" 2>/dev/null || break
      sleep 0.1
    done
  fi
  return 0
}
if [ "$provider" = codex ]; then
  # Record any pre-existing legacy waiter/holder, launch the new replacement FIRST, and only stop legacy processes
  # once the replacement has opened .watch.flock and published readiness so a failed launch never leaves the role unwatched.
  prior_w_pid="" prior_w_start="" prior_h_pid=""
  { read -r prior_w_pid prior_w_start < "${state%.json}.watch.next"; } 2>/dev/null || true
  { read -r prior_h_pid _ < "${state%.json}.watch"; } 2>/dev/null || true
  prior_waiter_legacy=""
  if [ -n "$prior_w_pid" ] && [ "$(awk '{print $1}' "${state%.json}.watch.next.gen" 2>/dev/null || true)" != "$prior_w_pid" ]; then
    prior_waiter_legacy=1
  fi
  prior_holder_legacy=""
  if is_legacy_holder "$state" codex; then prior_holder_legacy=1; fi
  "$anderton_scripts/codex-worker.py" start-watch "$anderton_scripts/watch.sh" "$state"
  if { [ -n "$prior_waiter_legacy" ] || [ -n "$prior_holder_legacy" ]; } &&
    wait_replacement_ready "$state" codex "$watch_gen" "$prior_h_pid"; then
    [ -z "$prior_waiter_legacy" ] || stop_prior_waiter "$state" codex "$prior_w_pid" "$prior_w_start"
    for _ in 1 2; do
      stop_legacy_holder "$state" codex || break
    done
  fi
  echo "$role claimed by Codex thread $sid."
elif [ "$provider" = agy ]; then
  # What agy loads hooks and agents from for this checkout, as the role is claimed: waiting.sh reports changes from it.
  HOME=$agy_home agy_config_state "${agy_dirs[@]}" > "${state%.json}.agy-config"
  # Record any pre-existing legacy waiter/holder, launch the new replacement FIRST, and only stop legacy processes
  # once the replacement has opened .watch.flock and published readiness so a failed launch never leaves the role unwatched.
  prior_w_pid="" prior_w_start="" prior_h_pid=""
  { read -r prior_w_pid prior_w_start < "${state%.json}.watch.next"; } 2>/dev/null || true
  { read -r prior_h_pid _ < "${state%.json}.watch"; } 2>/dev/null || true
  prior_waiter_legacy=""
  if [ -n "$prior_w_pid" ] && [ "$(awk '{print $1}' "${state%.json}.watch.next.gen" 2>/dev/null || true)" != "$prior_w_pid" ]; then
    prior_waiter_legacy=1
  fi
  prior_holder_legacy=""
  if is_legacy_holder "$state" agy; then prior_holder_legacy=1; fi
  start_agy_watch "$state"
  if { [ -n "$prior_waiter_legacy" ] || [ -n "$prior_holder_legacy" ]; } &&
    wait_replacement_ready "$state" agy "$watch_gen" "$prior_h_pid"; then
    [ -z "$prior_waiter_legacy" ] || stop_prior_waiter "$state" agy "$prior_w_pid" "$prior_w_start"
    for _ in 1 2; do
      stop_legacy_holder "$state" agy || break
    done
  fi
  echo "$role claimed by agy session $sid ($name, herdr pane $agy_pane)."
  echo "Start the role's inbox listener now: $(agy_listener_start "$state"). It ends with the watch's next message, which agy then hands you, and its output says how to start it again. Nothing is typed into this pane: while no listener runs, messages wait, and agy's Stop hook says to start one at the end of your next turn."
  if ! jq -e 'has("agent-anderton-agy-inbox")' "$agy_home/.gemini/config/hooks.json" >/dev/null 2>&1; then
    echo "agy's Stop hook for the Anderton inbox is not registered, so no turn's end restarts a listener that stopped. Register it: $anderton_scripts/agy-hooks.sh register --guard <bootstrap checkout>, then restart agy."
  fi
  if [ -n "${agy_prompts:-}" ] && [ -z "$rebind" ]; then
    echo "This agy was started without --dangerously-skip-permissions, so it stops for your approval on commands it does not auto-approve, and workers' reports and its watch's messages wait behind those prompts. To run as agy workers do, with the guard as the gate, $agy_relaunch."
  fi
else
  echo "$role claimed by session $sid (pid $pid)."
fi
# A Codex Anderton's pane is found by the thread id in its title (mux_context), which Codex shows only when its
# terminal_title includes "thread-id", read when it starts or resumes. The operator's config is theirs to change.
if [ "$provider" = codex ] && [ -z "$rebind" ] && ! mux_context "$sid" codex "$name" "$codex_dir"; then
  echo "spawn.sh cannot find this Codex Anderton's pane ($mux_why), so it cannot start workers beside it. Codex titles a pane with its thread id only when terminal_title includes \"thread-id\": add this line under [tui] in $codex_home/config.toml, or add \"thread-id\" to the terminal_title already there:
terminal_title = [\"activity\", \"thread-name\", \"project-name\", \"thread-id\"]
Then reopen this thread in its pane with: CODEX_HOME=$(printf '%q' "$codex_home") $(printf '%q' "$anderton_scripts/codex-anderton.sh") resume $sid"
fi
if [ -n "$displaced" ]; then
  trap '' PIPE
  echo "Took it over from $dprovider session ${dsid:-unknown}${dname:+ ($dname)}.${logged:+ Logged it in $holders/takeovers.log.} To hand it back, that session runs $hand_back once the user says so." || true
  trap - PIPE
fi
if [ -n "$probe_set" ] && [ -n "$probe" ]; then
  echo "Probe set: the watch runs it every ${every:-60} seconds and wakes you when it prints."
elif [ -n "$probe_set" ]; then
  echo "Probe removed."
elif [ -n "$old_probe" ] && [ -z "$rebind" ]; then
  echo "Probe kept: $old_probe, every $(jq -r '.probe.every' "$state") seconds. --no-probe removes it."
fi
if [ -n "$digest_set" ] && [ -z "$rebind" ]; then
  if [ "$digest_every" -eq 0 ]; then
    echo "Digest pacing disabled (--digest-every 0): routine items wake immediately."
  else
    echo "Digest cadence set: routine items batch every $digest_every seconds (or flush with the next urgent wake)."
  fi
elif [ -n "$old_digest" ] && [ -z "$rebind" ]; then
  if [ "$old_digest" -eq 0 ]; then
    echo "Digest pacing kept: disabled (0 seconds)."
  else
    echo "Digest cadence kept: every $old_digest seconds."
  fi
fi
init_handoff_db
# Codex's sandbox lets commands write the handoff DB only where its config.toml says so, which is the operator's to change.
if [ "$provider" = codex ] && [ -z "$rebind" ]; then
  handoff_dir=${ANDERTON_HANDOFF_DIR:-$HOME/.local/state/anderton}
  handoff_why="" handoff_listed=0
  handoff_entry=$(python3 -B "$anderton_scripts/codex_config.py" listed "$codex_home/config.toml" "$handoff_dir") || handoff_listed=$?
  if [ "$handoff_listed" = 3 ]; then
    handoff_why="is in writable_roots in $codex_home/config.toml but not writable here: Codex reads that file when it starts, so restart it if the entry is newer, or fix the directory's permissions"
  elif [ "$handoff_listed" -gt 1 ]; then
    handoff_why="could not be looked up in writable_roots in $codex_home/config.toml, which takes Python 3.11 or later and a file that parses; unless it is there, each handoff update under Codex's workspace-write sandbox needs an approval"
  elif [ "$handoff_listed" = 1 ]; then
    handoff_why="is not in writable_roots in $codex_home/config.toml, so under Codex's workspace-write sandbox each handoff update needs an approval"
  fi
  if [ -z "$handoff_entry" ]; then
    echo "The handoff directory $handoff_dir could not be looked up for Codex's sandbox, for the reason above."
  elif [ -n "$handoff_why" ]; then
    echo "The handoff directory $handoff_dir $handoff_why. The entry, next to any writable_roots already there:
$handoff_entry
To have it added, the user runs this in their own terminal, then restarts Codex: CODEX_HOME=$(printf '%q' "$codex_home")${ANDERTON_HANDOFF_DIR:+ ANDERTON_HANDOFF_DIR=$(printf '%q' "$ANDERTON_HANDOFF_DIR")} $(printf '%q' "$anderton_scripts/codex-hooks.sh") setup"
  fi
fi
