#!/usr/bin/env bash
# The plugin's hook on SendMessage. Before a send (PreToolUse) it holds a message to an Anderton from its worker or
# from a session holding no role unless the message opens with a kind and text after it (claude-worker.py report-kind,
# the parser the retirement scan uses), and holds any message to an Anderton that repeats, word for word, what the
# sender last sent that Anderton within $ANDERTON_REPEAT_WINDOW seconds (default 1800). Each message wakes that session
# and re-reads its whole context, so an acknowledgement or a "still waiting" costs as much as a result. After a send
# succeeds (PostToolUse) it records the message, so a send that failed or was denied is never counted as sent.
# It judges a message from a worker spawn.sh started to the session that started it, and a message from any session
# in a repository to that repository's live Anderton. A worker's report needs its kind because the milestone event and
# a Codex or agy Anderton's transcript sweep read it. One Anderton writing to another live Anderton, in any repository,
# needs none, and may send any: whether it should write at all is the skill's instruction, since a label cannot tell a
# warranted message from chatter.
# It blocks (exit 2, the reason on stderr) and never prints a decision, so it cannot approve anything. The body runs in
# a subshell that reports a block as 10, so a crash, which bash may report as 2, is read as allow. On any failure it
# exits 0 and prints nothing. hooks.json sets onFailure to "continue" for the one failure this script cannot answer, its
# own timeout: Claude Code otherwise refuses the send in a session that has run code.

input=$(cat)

main() {
  # shellcheck source=SCRIPTDIR/session-lib.sh
  . "$(dirname "$0")/session-lib.sh" || exit 0
  local fields event sid cwd to id first hash
  fields=$(printf '%s' "$input" | jq -r '[.hook_event_name // "", .session_id // "", .cwd // "",
    (.tool_input.to // "" | tostring), .tool_use_id // "",
    (.tool_input.message | if type == "string" then . else "" end | split("\n") | map(select(test("\\S"))) | first // "")]
    | join("\u001f")' 2>/dev/null) || exit 0
  IFS=$'\x1f' read -r event sid cwd to id first <<EOF
$fields
EOF
  pending="$holders/reports/pending"
  case $id in */* | .*) id="" ;; esac
  case $sid in */* | .*) exit 0 ;; esac

  if [ "$event" = PostToolUse ]; then
    local target sum
    [ -n "$id" ] && [ -f "$pending/$id" ] || exit 0
    { read -r target && read -r sum; } < "$pending/$id" 2>/dev/null || exit 0
    milestone=$(sed -n 3p "$pending/$id" 2>/dev/null)
    rm -f "$pending/$id"
    [ -n "$target" ] && [ -n "$sum" ] || exit 0
    # SendMessage reports a failed delivery as a normal result whose body says "success": false, so PostToolUse runs
    # for it too. That body comes as an object, or as JSON inside the result's text.
    if printf '%s' "$input" | jq -e '.tool_response | if type == "object" and has("success") then .success == false
      else tostring | test("\\\\*\"success\\\\*\"\\s*:\\s*false") end' >/dev/null 2>&1; then exit 0; fi
    printf '%s %s\n' "$(date +%s)" "$sum" >| "$target" 2>/dev/null
    if [ -n "$milestone" ]; then emit_milestone "$milestone"; fi
    exit 0
  fi

  # A pure notify_when_idle subscription and the structured protocol replies carry no text to judge.
  if [ -z "$sid" ] || [ -z "$to" ] || [ -z "$first" ]; then exit 0; fi

  local pid reg name home_dir root project r scope="" hpid hname recipient="" rkey="" worker="" spawner wrec to_repo=""
  pid=$(sender_pid)
  [ -n "$pid" ] || exit 0
  reg="$sessions/$pid.json"
  name=$(jq -r '.name // empty' "$reg" 2>/dev/null)
  # The directory the session started in, not one it has moved to since.
  home_dir=$(jq -r '.cwd // empty' "$reg" 2>/dev/null)
  [ -z "$home_dir" ] || cwd=$home_dir
  [ -n "$cwd" ] || exit 0

  # Who the sender is comes first. A role holder writing to another live role holder, in any repository, is held only
  # for a kind with nothing after it or a word-for-word repeat; the repository's Anderton is held nowhere else.
  local own="" kind="" kinds="ANSWER" report="" required="" mine=()
  root=$(project_root "$cwd")
  project=$(holder_record "$root")
  while IFS= read -r r; do mine+=("$r"); done <<EOF
$(project_holders "$root")
EOF
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    own=$r
    if [ "$r" != "$project" ]; then scope=1; fi
  done <<EOF
$(names_sender "${mine[@]}")
EOF
  # A send made while the sender holds a role is one Anderton's message to another, never a worker's report, whatever
  # the sender holds by the time the retirement scan reads it (claude-worker.py scan_inbound). It is recorded before the
  # send: a record for a send that then failed only keeps a worker held, never lets one go.
  # Outside reports/, whose age prune an earlier version runs too.
  if [ -n "$own" ] && [ -n "$id" ] && mkdir -p "$holders/role-sends/$sid" 2>/dev/null; then
    : >| "$holders/role-sends/$sid/$id" 2>/dev/null
  fi
  if [ -n "$own" ] && to_role_holder "$own"; then
    peer_gate
    if [ "$own" = "$project" ]; then exit 0; fi
    recipient=$peer_name rkey="session:$(jq -r '.sessionId // empty' "$sessions/$peer_pid.json" 2>/dev/null)"
  else
    worker_gate
  fi

  # Two answers can be the same short word to different questions.
  [ "$kind" != ANSWER ] || exit 0
  local state at sum window=${ANDERTON_REPEAT_WINDOW:-1800} keep=1440
  case $window in '' | *[!0-9]*) exit 0 ;; esac
  [ $((window / 60 + 1)) -le "$keep" ] || keep=$((window / 60 + 1))
  mkdir -p "$pending" 2>/dev/null || exit 0
  find "$holders/reports" -name routes -type d -prune -o -type f -mmin +"$keep" -exec rm -f {} + 2>/dev/null
  hash=$(printf '%s' "$input" | jq -j '.tool_input.message' 2>/dev/null | cksum | tr -s ' ' '-')
  state="$holders/reports/$(printf '%s\n%s' "$sid" "$rkey" | cksum | cut -d' ' -f1)"
  if [ -f "$state" ] && read -r at sum 2>/dev/null < "$state" && [ "$sum" = "$hash" ] && [ $(($(date +%s) - at)) -lt "$window" ]; then
    echo "Not sent: it repeats, word for word, your last message to \"$recipient\". Send again only when something changed, and say what." >&2
    exit 10
  fi
  local milestone=""
  # A milestone carries its kind and the PR and issue links in it, each rebuilt from its parts; nothing else of the text.
  if [ -n "${ANDERTON_EVENT_COMMAND:-}" ] && [ -n "$report" ]; then
    milestone=$(printf '%s' "$input" | jq -c --slurpfile w "$wrec" --arg kind "$kind" '
      (.tool_input.message // "" | tostring) as $msg
      | $w[0] | {claim: (.spawnerClaimId // ""), scope: (.spawnerScope // ""), worker: (.name // ""), kind: $kind,
        links: ([$msg | scan("https://github\\.com/([A-Za-z0-9-]{1,39})/([A-Za-z0-9._-]{1,100})/(pull|issues)/([0-9]{1,9})(?![0-9A-Za-z_])")
          | "https://github.com/\(.[0])/\(.[1])/\(.[2])/\(.[3])"] | unique | .[0:10])}' 2>/dev/null) || milestone=""
  fi
  [ -z "$id" ] || printf '%s\n%s\n%s\n' "$state" "$hash" "$milestone" >| "$pending/$id" 2>/dev/null
  exit 0
}

# Anyone else's message, to its repository's live Anderton or a worker's to the session that started it. Shares main's
# locals: it sets recipient, rkey, kind and report, or exits.
worker_gate() {
  if [ -n "$own" ] && [ "$own" = "$project" ]; then exit 0; fi
  wrec=$(worker_record "$name" "$cwd" "$sid" "$pid" "$(jq -r '.startedAt // empty | floor' "$reg" 2>/dev/null)")
  if [ -n "$wrec" ]; then
    worker=1
    gate_stale_worker_report "$wrec" "$root"
  fi

  # The project's holder, only while it is the live process its record names; when that is uncertain, allow.
  if [ -n "$project" ]; then
    hpid=$(jq -r '.pid // empty' "$project" 2>/dev/null)
    if [ -n "$hpid" ]; then
      hname=$(jq -r '.name // empty' "$sessions/$hpid.json" 2>/dev/null)
      if addresses "$hpid" "$hname" && is_holder "$sessions/$hpid.json" "$project"; then
        recipient=${hname:-the Anderton}
        rkey="session:$(jq -r '.sessionId // empty' "$sessions/$hpid.json" 2>/dev/null)"
        to_repo=1
      fi
    fi
  fi
  if [ -z "$recipient" ] && [ -n "$worker" ]; then
    spawner=$(jq -r '.spawner // empty' "$wrec" 2>/dev/null)
    if [ -n "$spawner" ] && addresses "" "$spawner"; then
      recipient=$spawner
      rkey="name:$spawner"
    fi
  fi
  [ -n "$recipient" ] || exit 0

  # A worker's report needs its kind. A project's Anderton writing to the repository's Anderton is not reporting, even
  # when it is recorded as a worker; reporting to the session that started it, it is a worker like any other.
  # A session that holds no role and no Anderton started learns the kinds only from this hold: nothing else reaches it.
  if [ -n "$worker" ] && { [ -z "$scope" ] || [ -z "$to_repo" ]; }; then
    report=1 required=1
    kinds="RESULT|QUESTION|BLOCKED|ANSWER"
  elif [ -z "$worker" ] && [ -z "$scope" ]; then
    required=1
    kinds="RESULT|QUESTION|BLOCKED|ANSWER|DIRECTION"
  fi
  warn_no_parser
  kind=$(printf '%s' "$input" | jq -j '.tool_input.message // ""' 2>/dev/null | "$anderton_scripts/claude-worker.py" report-kind "$kinds") ||
    case $? in 3 | 4) ;; *) exit 0 ;; esac
  if [ -n "$required" ] && [ -z "$kind" ]; then
    {
      echo "Not sent. Message \"$recipient\" only when it changes what they do, with the kind as the first word:"
      echo "  RESULT: a milestone done (PR ready, task finished), with its link and what you verified"
      echo "  QUESTION: a decision you need, with your recommendation"
      echo "  BLOCKED: what stops you and what would unblock it"
      echo "  ANSWER: a reply to something \"$recipient\" asked you"
      [ -n "$report" ] || echo "  DIRECTION: a person's instruction you are passing on, in their words"
      echo "Acknowledgements, \"still waiting\", restated instructions and FYIs that change nothing are not sent: each one"
      echo "wakes \"$recipient\" for nothing. If none of these fits, keep working and report at the next milestone."
    } >&2
    exit 10
  fi
}

# True when $to addresses the live holder of a role, in any repository on this host, other than holder record $1. Sets
# peer_pid and peer_name to that holder's.
to_role_holder() {
  local r held
  # shellcheck disable=SC2016 # jq expands the filter variables.
  held='(.pid // "" | tostring) as $p | select($p != "" and ($pids | contains(" \($p) "))) | [$p, input_filename] | join("\u001f")'
  # Whom $to can address is read from the files at once; only that holder's process is looked up.
  while IFS=$'\x1f' read -r peer_pid r; do
    if [ -z "$peer_pid" ] || [ "$r" = "$1" ]; then continue; fi
    peer_name=$(jq -r '.name // empty' "$sessions/$peer_pid.json" 2>/dev/null)
    if addresses "$peer_pid" "$peer_name" && is_holder "$sessions/$peer_pid.json" "$r"; then
      peer_name=${peer_name:-the Anderton}
      return 0
    fi
  done <<EOF
$(jq_files -r --arg pids " $(addressed_pids) " "$held" -- "$holders"/*.json "$legacy_holder")
EOF
  return 1
}

# After /reload-plugins a running session can load this hook without claim.sh's preflight. With no python3 the parser
# cannot run: the send passes, Claude is told in the call's context (it never sees a passing hook's stderr), and, for
# a project role's worker, the host's event command hears it once per session.
warn_no_parser() {
  command -v python3 >/dev/null 2>&1 && return 0
  local line="anderton: python3 is missing, so this report was not recorded as a milestone. Install python3."
  echo "$line" >&2
  jq -nc --arg line "$line" '{hookSpecificOutput: {hookEventName: "PreToolUse", additionalContext: $line}}'
  if [ -n "${wrec:-}" ] && mkdir -p "$holders/warned" 2>/dev/null && (set -C; : > "$holders/warned/no-python3.$sid") 2>/dev/null; then
    emit_event "$(jq -r '.spawnerClaimId // empty' "$wrec")" "$(jq -r '.spawnerScope // empty' "$wrec")" warning \
      status=python3-missing "worker=$(jq -r '.name // empty' "$wrec")"
  fi
  exit 0
}

# One Anderton writing to another: any kind or none, only never a kind with nothing after it. Sets kind for the repeat
# check. A parser that cannot answer passes.
peer_gate() {
  local status=0
  warn_no_parser
  kind=$(printf '%s' "$input" | jq -j '.tool_input.message // ""' 2>/dev/null |
    "$anderton_scripts/claude-worker.py" report-kind "RESULT|QUESTION|BLOCKED|ANSWER|DIRECTION|DEPLOY|LOOKUP" 2>/dev/null) || status=$?
  if [ "$status" = 4 ]; then
    echo "Not sent: a kind with nothing after it says nothing. Say after it what you need." >&2
    exit 10
  fi
}

# A worker's RESULT:, QUESTION: or BLOCKED: that was sent, to the host as a milestone: its kind and the GitHub links in
# it, never its text.
emit_milestone() {
  local claim scope worker kind links=()
  claim=$(printf '%s' "$1" | jq -r '.claim // empty') || return 0
  scope=$(printf '%s' "$1" | jq -r '.scope // empty') || return 0
  worker=$(printf '%s' "$1" | jq -r '.worker // empty') || return 0
  kind=$(printf '%s' "$1" | jq -r '.kind // empty') || return 0
  while IFS= read -r link; do
    if [ -n "$link" ]; then links+=("link=$link"); fi
  done <<EOF
$(printf '%s' "$1" | jq -r '.links[]?')
EOF
  emit_event "$claim" "$scope" milestone "milestoneKind=$kind" "worker=$worker" ${links[@]+"${links[@]}"}
}

gate_stale_worker_report() {
  local wrec=$1 root=$2 old old_sid old_pid owner owner_provider transcript
  old=$(jq -r '.spawner // empty' "$wrec")
  old_sid=$(jq -r '.spawnerSession // empty' "$wrec")
  [ -n "$old$old_sid" ] || return 0
  case $to in "$old" | "$old ["* | uds:*.sock) ;; *) return 0 ;; esac
  owner=$(answering_claim "$wrec" "$root")
  owner_provider=$(record_provider "${owner:-/dev/null}")
  old_pid=""
  if [ -n "$old_sid" ]; then
    old_pid=$(session_pid "$old_sid")
  elif [ "$owner_provider" = claude ] && [ "$to" = "$old" ]; then
    old_pid=$(jq -r '.pid // empty' "$owner")
    old_sid=$(jq -r '.sessionId // empty' "$sessions/$old_pid.json" 2>/dev/null)
  fi
  if { [ "$owner_provider" = codex ] || [ "$owner_provider" = agy ]; } && [ -n "$old_sid" ] && [ -z "$old_pid" ]; then
    old_pid=$(jq -r --arg sid "$old_sid" '.claudeReportPreviousHolder | select(.sessionId == $sid) | .pid // empty' "$owner")
  fi
  case $to in
    "$old" | "$old ["*) [ -n "$old" ] || return 0 ;;
    uds:*.sock) [ -n "$old_pid" ] && [[ $to == uds:*/"$old_pid.sock" ]] || return 0 ;;
    *) return 0 ;;
  esac

  if [ -n "$old_pid" ] &&
    { [ -z "$owner" ] || { [ "$owner_provider" = claude ] &&
      { is_holder "$sessions/$old_pid.json" "$owner" ||
        jq -e 'has("spawnerScope") | not' "$wrec" >/dev/null; }; }; } &&
    original_report_target "$old" "$old_pid" "$old_sid"; then
    return 0
  fi
  # A listing reference can deliberately address somebody else who now uses the old display name.
  case $to in "$old ["*) exit 0 ;; esac
  local label=0
  warn_no_parser
  printf '%s' "$input" | jq -j '.tool_input.message // ""' 2>/dev/null | "$anderton_scripts/claude-worker.py" report-kind >/dev/null || label=$?
  case $label in
    0) ;;
    4)
      echo "Not sent: a kind with nothing after it is no report. Say after it what is done, decided or in the way." >&2
      exit 10
      ;;
    *) exit 0 ;;
  esac

  if [ "$owner_provider" = codex ] || [ "$owner_provider" = agy ]; then
    if ! claude_worker_identity_matches "$wrec" "$sid" "$pid" "$(jq -r '.startedAt // empty | floor' "$reg")"; then
      transcript=$(printf '%s' "$input" | jq -r '.transcript_path // empty')
      case $transcript in "$home"/projects/*/"$sid.jsonl")
        "$anderton_scripts/claude-worker.py" legacy-launch-matches "$wrec" "$transcript" >/dev/null 2>&1 || transcript="" ;;
        *) transcript="" ;;
      esac
    else
      transcript=verified
    fi
    if [ -n "${transcript:-}" ] &&
      printf '%s' "$input" | "$anderton_scripts/claude-worker.py" record-native-route "$wrec" "$owner" >/dev/null 2>&1; then
      if [ "$owner_provider" = codex ]; then owner_label=Codex; else owner_label=agy; fi
      echo "The native SendMessage was held. Your $owner_label Anderton will read this milestone from your transcript." >&2
    else
      echo "This recipient is no longer your Anderton. Put the milestone in your final reply." >&2
    fi
  else
    echo "This recipient is no longer your Anderton. Use the current Claude Anderton's verified listing entry." >&2
  fi
  exit 10
}

original_report_target() {
  local name=$1 original_pid=$2 original_sid=$3 file other started start sid_now name_now
  file="$sessions/$original_pid.json"
  IFS=$'\x1f' read -r sid_now started start name_now <<EOF
$(jq -r '[.sessionId // "", (.startedAt | if . == null then "" else floor end), .procStart // "", .name // ""]
  | map(tostring) | join("\u001f")' "$file" 2>/dev/null)
EOF
  [ "$sid_now" = "$original_sid" ] && registered_alive "$original_pid" "$started" "$start" || return 1
  case $to in uds:*.sock) return 0 ;; esac
  [ "$name_now" = "$name" ] || return 1
  while IFS=$'\x1f' read -r other started start; do
    if [ -n "$other" ] && [ "$other" != "$original_pid" ] && registered_alive "$other" "$started" "$start"; then return 1; fi
  done <<EOF
$(registered_sessions name "$name")
EOF
  return 0
}

# The pid of the session running this hook. Its registry entry names its session id; when two entries name it, the
# one this hook runs under.
sender_pid() {
  local p first="" others="" a=$$ n=0
  while IFS=$'\x1f' read -r p _; do
    [ -n "$p" ] || continue
    if [ -z "$first" ]; then first=$p; else others="$others $p "; fi
  done <<EOF
$(registered_sessions sessionId "$sid")
EOF
  while [ -n "$others" ] && [ -n "$a" ] && [ "$a" -gt 1 ] 2>/dev/null && [ "$n" -lt 20 ]; do
    case " $first $others" in *" $a "*)
      printf '%s\n' "$a"
      return
      ;;
    esac
    a=$(ps -o ppid= -p "$a" 2>/dev/null | tr -d ' ')
    n=$((n + 1))
  done
  printf '%s\n' "$first"
}

# Those of the holder records given that name the sender's registry entry, one path per line. The sender is the live
# process running this hook, so only its pid and its session or start time are compared (an exec keeps the session and
# writes a new start time); a record or entry without a start time counts as a match.
names_sender() {
  # shellcheck disable=SC2016 # jq expands the filter variables.
  jq_files -r --slurpfile s "$reg" '. as $r | $s[0] as $s | select($s.pid == $r.pid
    and (($r.sessionId // "") != "" and $s.sessionId == $r.sessionId
      or $s.startedAt == null or $r.startedAt == null or ($s.startedAt | floor) == ($r.startedAt | floor)))
    | input_filename' -- "$@"
}

# The pids of the sessions $to can address, space-separated. addresses() then judges the one a holder record names.
addressed_pids() {
  local sock
  case $to in
    uds:*.sock)
      sock=${to##*/}
      printf '%s' "${sock%.sock}"
      ;;
    *)
      # shellcheck disable=SC2016 # jq expands the filter variables.
      jq_files -r --arg to "$to" '(.name // "") as $n | select($n != "" and ($to == $n or ($to | startswith($n + " ["))))
        | .pid // empty' -- "$sessions"/*.json | tr '\n' ' '
      ;;
  esac
}

# True when $to addresses the session with pid $1 or, when no pid is given, the one named $2: by name, by name with
# its listing ref, or by the socket address a reply copies from its message, which names the session's pid.
addresses() {
  local sock
  case $to in
    uds:*.sock)
      sock=${to##*/}
      sock=${sock%.sock}
      if [ -n "$1" ]; then
        [ "$sock" = "$1" ]
      else
        [ -n "$2" ] && [ "$(jq -r '.name // empty' "$sessions/$sock.json" 2>/dev/null)" = "$2" ]
      fi
      return
      ;;
  esac
  [ -n "$2" ] || return 1
  case $to in
    "$2" | "$2 ["*) return 0 ;;
  esac
  return 1
}

(main)
[ $? -eq 10 ] && exit 2
exit 0
