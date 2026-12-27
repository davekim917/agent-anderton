#!/usr/bin/env bash
# List the live Claude Code sessions in the caller's repository (every repository with --all) that are
# waiting on a person: their turn ended with Claude talking, or it is blocked on a prompt. The
# sessions holding an Anderton role in the caller's repository, its own or a named project's, are always left
# out: each is a tab the user answers directly. So are the workers spawn.sh started, which report to them,
# unless one is blocked on a prompt: a session held there cannot send a report. Called from a session holding
# a role, it lists only the sessions that role answers for. With --blocked, for watch.sh,
# it prints one header line per session blocked on a person. Then come the You Should Know notes not yet
# reported.
# It also keeps the caller's role's asks: what only the user can answer, each with what it is, what a yes does and what the
# Anderton recommends. --ask adds one, --answered and --moot close one, and a listing starts with the open ones.
# Portable to macOS's bash 3.2 and BSD userland: jq does the date arithmetic, not date -d.
set -euo pipefail
# The claim the watch calling this serves, read before session-lib.sh drops an agy watch's claim it cannot confirm.
bound=${ANDERTON_WATCH_CLAIM:-${ANDERTON_AGY_WATCH_CLAIM:-}}
bound_agy=${ANDERTON_AGY_WATCH_CLAIM:-} bound_holder=${ANDERTON_AGY_WATCH_HOLDER:-}
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

require_tools waiting.sh
# prompt.sh answers only under a Claude Code Anderton; under Codex or agy the user answers in the session's tab.
if [ "$(invoking_provider)" = claude ]; then prompt_hint=prompt; else prompt_hint=tab; fi

# One ask is added or closed per call: --ask with its fields in any order, or a number and the words that close it.
ask_usage() {
  echo "usage: waiting.sh --ask '<what it is>' --yes '<what a yes does>' --recommend '<what you recommend>' [--where '<where to answer, if not in this tab>']
       waiting.sh --answered <number> '<the user's own words>'
       waiting.sh --moot <number> '<why nobody needs the answer any more>'" >&2
  exit 2
}
ask_op="" ask_number=0 ask_text="" ask_yes="" ask_recommend="" ask_where=""
case ${1:-} in
  --ask)
    ask_op=ask
    while [ $# -gt 0 ]; do
      # A flag where a field's words belong is a field left out.
      if [ $# -lt 2 ] || option_only "$2"; then ask_usage; fi
      case $1 in
        --ask) ask_text=$2 ;;
        --yes) ask_yes=$2 ;;
        --recommend) ask_recommend=$2 ;;
        --where) [ -n "${2//[[:space:]]/}" ] || ask_usage; ask_where=$2 ;;
        *) ask_usage ;;
      esac
      shift 2
    done
    ;;
  --answered | --moot)
    if [ $# -ne 3 ] || option_only "$3"; then ask_usage; fi
    case $2 in '' | *[!0-9]*) ask_usage ;; esac
    ask_op=${1#--} ask_number=$2 ask_text=$3
    set --
    ;;
esac

all=""
blocked=""
worker_list=""
handoff=""
finished_probe=""
for arg in "$@"; do
  case $arg in
    --all) all=1 ;;
    --blocked) blocked=1 ;;
    --codex-workers) worker_list=codex ;;
    --transcript-workers) worker_list=transcript ;;
    --agy-workers) worker_list=agy ;;
    --workers) worker_list=all ;;
    --handoff) handoff=1 ;;
    --finished-probe) finished_probe=1 ;;
    *) echo "usage: waiting.sh [--all] [--blocked | --workers | --codex-workers | --handoff | --finished-probe], or --ask, --answered or --moot" >&2; exit 2 ;;
  esac
done

judged=""
root=$(invoking_root)
records=$(project_holders "$root")

# The role the caller holds, if any. Each Anderton answers only for the workers it started, and the repository's also
# for a project's workers once that project's Anderton is gone. A session nobody started is a tab the user opened and
# reads, so it reports to no Anderton; only its permission prompt reaches the repository's, under --blocked.
anderton_watch_reads=1
# The role is looked up under the lock a take-over needs, so a session just displaced can't close its successor's ask.
[ -z "$ask_op" ] || take_repository_lock "$root"
mine=$(caller_claim "$root")
if [ -n "$ask_op" ]; then
  if [ -z "$mine" ]; then
    echo "Nothing kept: this session holds no Anderton role in $root." >&2
    exit 1
  fi
  # An earlier version's claim has no id, and can be in a file claim.sh moves, whose asks would stay behind.
  if ! claim=$(jq -er '.claimId | select(. != "")' "$mine"); then
    echo "Nothing kept: an earlier version made this session's claim. Run claim.sh again, then repeat this." >&2
    exit 1
  fi
  asks=$(asks_path "$mine")
  # An answer counts only for the claim it was given to, so a successor may put the same words to the user again.
  if ! result=$(if asks_absent "$asks"; then echo '[]'; else cat "$asks"; fi | jq -sc --arg op "$ask_op" --arg number "$ask_number" --arg text "$ask_text" \
    --arg yes "$ask_yes" --arg recommend "$ask_recommend" --arg where "$ask_where" \
    --arg claim "$claim" "$ask_list"'
    def clean: gsub("[[:space:][:cntrl:]]+"; " ") | sub("^ "; "") | sub(" $"; "");
    ask_list as $asks | ($number | tonumber) as $n | ($text | clean) as $text | ($yes | clean) as $yes | ($recommend | clean) as $recommend
    | ($where | clean) as $where | (now | floor | todate) as $at
    | if $op == "ask" then
        [(if $text == "" then "what it is (--ask)" else empty end), (if $yes == "" then "what a yes does (--yes)" else empty end),
          (if $recommend == "" then "what you recommend (--recommend)" else empty end)] as $missing
        | ([$asks[] | select((.what | ascii_downcase) == ($text | ascii_downcase)
            and (.closed == null or (.closed.said != null and .closed.claimId == $claim)))] | last) as $same
        | if ($missing | length) > 0 then {refused: "Not kept: the ask lacks \($missing | join(" and "))."}
          elif ($text | length) < 40 then
            {refused: "Not kept: \"\($text)\" is a label. Say what it is in a full sentence, for a reader who has forgotten everything."}
          elif $same == null then
            {asks: ($asks + [{number: (([$asks[].number] | max // 0) + 1), what: $text, yes: $yes, recommend: $recommend,
              where: (if $where == "" then null else $where end), openedAt: $at}])}
          elif $same.closed == null then {refused: "Not kept: it is open already, as ask \($same.number)."}
          else {refused: "Not kept: the user answered this, ask \($same.number), at \($same.closed.at): \"\($same.closed.said)\". If that does not settle it, say in --ask what is new."} end
      else
        ([$asks[] | select(.number == $n)] | first) as $ask
        | if $text == "" then {refused: "Not closed: say \(if $op == "answered" then "what the user said, in their words" else "why nobody needs the answer" end)."}
          elif $ask == null then {refused: "Not closed: there is no ask \($n)."}
          elif $ask.closed != null then {refused: "Ask \($n) was closed at \($ask.closed.at): \"\($ask.closed.said // $ask.closed.why)\"."}
          else {asks: ($asks | map(if .number == $n then .closed = {at: $at, claimId: $claim, (if $op == "answered" then "said" else "why" end): $text} else . end))} end
      end' 2>/dev/null); then
    echo "Nothing kept: $asks is not a list of asks. Repair it; it is the only copy." >&2
    exit 1
  fi
  if refused=$(printf '%s' "$result" | jq -er .refused); then
    echo "$refused" >&2
    exit 1
  fi
  staged=""
  if ! mkdir -p "$(dirname "$asks")" || ! staged=$(mktemp "$asks.XXXXXX") ||
    ! printf '%s' "$result" | jq -e '.asks | select(type == "array")' > "$staged" || ! mv -f "$staged" "$asks"; then
    [ -z "$staged" ] || rm -f "$staged"
    echo "Nothing kept: $asks could not be written." >&2
    exit 1
  fi
  if [ "$ask_op" != ask ]; then echo "Closed ask $ask_number."; fi
  open_asks "$mine"
  exit 0
fi
# A watch names the claim it serves: ANDERTON_WATCH_CLAIM, or for agy ANDERTON_AGY_WATCH_CLAIM, which every agy watch has
# exported. Called from a watch, this reports for that claim or for no session at all. A watch that cannot be confirmed as
# its claim's, as one an earlier version started cannot, would otherwise read as a caller holding no role and be told
# about every session in the repository. One unchanging line says so instead, which the watch tells once.
if [ -n "$bound" ] && { [ -z "$mine" ] || ! [ "$mine" -ef "$bound" ]; }; then
  [ -z "$handoff$worker_list$finished_probe" ] || exit 0
  scope=$(jq -r '.scope // empty' "$bound" 2>/dev/null || true)
  printf -v reclaim '%q%s' "$anderton_scripts/claim.sh" "${scope:+ --project $(printf '%q' "$scope")}"
  if [ -n "$bound_agy" ] && [ -z "$bound_holder" ]; then
    why="started before these scripts were updated, so it cannot tell which role it serves and reports no session: end it, or restart this agy Anderton, then run $reclaim again"
  else
    why="cannot confirm it still serves this role, so it reports no session until it can; if this lasts, run $reclaim again, which restarts it"
  fi
  printf '=== Anderton %s (its watch %s)\n' "$(claim_name "$bound" 2>/dev/null || true)" "$why"
  exit 0
fi
# The workers the caller answers for whose work is finished, so none outlives its PR: its worktree is gone, its HEAD
# has landed on origin's default branch (as the cached remote ref has it: no fetch here), or a PR for its branch is
# merged or closed (gh, read-only, when it is installed). A busy worker is never listed; one with work retire.sh
# would keep is listed with that work named. Adopted sessions have no worktree of their own and are left out.
ago() { # ago <epoch seconds>
  local d=$(( $(date +%s) - $1 ))
  if [ "$d" -ge 86400 ]; then echo "$((d / 86400))d ago"
  elif [ "$d" -ge 3600 ]; then echo "$((d / 3600))h ago"
  elif [ "$d" -ge 60 ]; then echo "$((d / 60))m ago"
  else echo "just now"; fi
}
# Background sessions have no registry entry. Prints what `claude agents` lists, and fails when it could not list them.
listed_agents() {
  claude agents --json 2>/dev/null | jq -ec 'select(type == "array")' 2>/dev/null
}
worker_busy() { # worker_busy <record>: true when a live session that is that worker is mid-turn, matched by its recorded
  # name or id, or by working inside its worktree, since a renamed worker is still the process retire.sh stops
  local name id dir
  name=$(jq -r '.name // empty' "$1")
  id=$(jq -r '.id // empty' "$1")
  dir=$(jq -r '.dir // empty' "$1")
  local bn bc
  while IFS=$'\x1f' read -r bn bc; do
    if [ -n "$bn$bc" ] && { [ "$bn" = "$name" ] || [ "$bc" = "$dir" ] || case $bc in "$dir"/*) true ;; *) false ;; esac; }; then return 0; fi
  done <<EOF
$busy_sessions
EOF
  printf '%s' "$agents_json" | jq -e --arg n "$name" --arg id "$id" --arg d "$dir" 'any(.[]?; .state == "working"
    and (.name == $n or ($id != "" and .id == $id) or ((.cwd // "") as $c | $c == $d or ($c | startswith($d + "/")))))' >/dev/null 2>&1
}
worker_waiting() { # worker_waiting <record>: true when a live session that is that worker waits on a person (a prompt)
  local name dir id wn wc
  name=$(jq -r '.name // empty' "$1")
  id=$(jq -r '.id // empty' "$1")
  dir=$(jq -r '.dir // empty' "$1")
  while IFS=$'\x1f' read -r wn wc; do
    if [ -n "$wn$wc" ] && { [ "$wn" = "$name" ] || [ "$wc" = "$dir" ] || case $wc in "$dir"/*) true ;; *) false ;; esac; }; then return 0; fi
  done <<EOF
$waiting_sessions
EOF
  printf '%s' "$agents_json" | jq -e --arg n "$name" --arg id "$id" --arg d "$dir" 'any(.[]?; .state == "blocked"
    and (.name == $n or ($id != "" and .id == $id) or ((.cwd // "") as $c | $c == $d or ($c | startswith($d + "/")))))' >/dev/null 2>&1
}
finished() { # finished <record>: prints why the worker's work is finished, "open" when a PR for it is open, or nothing
  local dir base head ref land at branch prs
  dir=$(jq -r '.dir // empty' "$1")
  [ -n "$dir" ] || return 0
  if [ ! -d "$dir" ]; then
    echo "worktree gone"
    return
  fi
  base=$(jq -r '.base // empty' "$1")
  head=$(git -C "$dir" rev-parse -q --verify HEAD 2>/dev/null) || return 0
  for ref in "$(git -C "$dir" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || true)" origin/main origin/master; do
    if [ -n "$ref" ] && git -C "$dir" rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1; then break; fi
    ref=""
  done
  branch=$(git -C "$dir" symbolic-ref -q --short HEAD 2>/dev/null || true)
  # Any open PR for its branch, whatever it targets, means the work is not finished; only a PR whose head is the
  # worktree's HEAD settles it otherwise, since a branch reused after its PR merged holds newer work.
  prs=""
  if [ -n "$branch" ] && command -v gh >/dev/null 2>&1; then
    prs=$(cd "$dir" && gh pr list --head "$branch" --state all --limit 20 --json number,state,mergedAt,closedAt,headRefOid 2>/dev/null) || prs=""
    if printf '%s' "$prs" | jq -e 'any(.[]?; .state == "OPEN")' >/dev/null 2>&1; then
      echo open
      return 0
    fi
  fi
  # A worker still at the commit it started from has landed nothing.
  if [ -n "$ref" ] && [ "$head" != "$base" ] && git -C "$dir" merge-base --is-ancestor "$head" "$ref" 2>/dev/null; then
    # It landed in the oldest commit on the branch's first-parent line that contains it: a merge commit, or itself
    # when it was fast-forwarded or rebased in, and then the commit after it has it as first parent.
    land=$(git -C "$dir" rev-list --first-parent --ancestry-path "$head..$ref" 2>/dev/null | tail -n 1)
    if [ -z "$land" ] || [ "$(git -C "$dir" rev-parse -q --verify "$land^1" 2>/dev/null)" = "$head" ]; then land=$head; fi
    at=$(git -C "$dir" log -1 --format=%ct "$land" 2>/dev/null || true)
    echo "branch merged into $ref${at:+ $(ago "$at")}"
    return
  fi
  [ -n "$prs" ] || return 0
  printf '%s' "$prs" | jq -r --arg head "$head" 'map(select(.headRefOid == $head))
    | if length == 0 then empty
    else (map(select(.state == "MERGED")) + map(select(.state != "MERGED")))[0]
      | "PR #\(.number) \(.state | ascii_downcase)\t\((if .state == "MERGED" then .mergedAt else .closedAt end) // "" | sub("[.][0-9]+Z$"; "Z") | fromdateiso8601? // "")" end' 2>/dev/null |
    while IFS=$'\t' read -r what at; do echo "$what${at:+ $(ago "$at")}"; done
}
last_activity() { # last_activity <record>: epoch seconds of the newest transcript entry of any session that may be
  # that worker (by name, id, or a cwd inside its worktree), else of its start; nothing when neither is known
  local name id dir sids sid t at start best=""
  name=$(jq -r '.name // empty' "$1")
  id=$(jq -r '.id // empty' "$1")
  dir=$(jq -r '.dir // empty' "$1")
  sids=$( { printf '%s\n' "$registry_entries"; printf '%s' "$agents_json" | jq -c '.[]?' 2>/dev/null || true; } |
    jq -rR --arg n "$name" --arg id "$id" --arg d "$dir" 'fromjson? | objects
      | select(.name == $n or ($id != "" and .id == $id) or ((.cwd // "") as $c | $c == $d or ($c | startswith($d + "/"))))
      | .sessionId // empty' 2>/dev/null | sort -u || true)
  for sid in $sids; do
    for t in "$home"/projects/*/"$sid".jsonl; do
      [ -e "$t" ] || continue
      at=$(tail -n 200 "$t" | jq -rR 'fromjson? | .timestamp? // empty | strings' 2>/dev/null | sort | tail -n 1 |
        jq -rR 'sub("[.][0-9]+Z$"; "Z") | fromdateiso8601? // empty' 2>/dev/null || true)
      if [ -n "$at" ] && { [ -z "$best" ] || [ "$at" -gt "$best" ]; }; then best=$at; fi
    done
  done
  # A session left by an earlier worker of the same name predates this one, so activity counts from its start at most.
  start=$(jq -r '.startedAt // empty | strings | fromdateiso8601? // empty' "$1" 2>/dev/null || true)
  if [ -n "$start" ] && { [ -z "$best" ] || [ "$start" -gt "$best" ]; }; then best=$start; fi
  if [ -n "$best" ]; then echo "$best"; fi
}
# A Claude worker idle since its last RESULT: or ANSWER: to its Anderton, for ANDERTON_FINISHED_AFTER seconds (20
# minutes) with nothing sent to it since, its Anderton included, is finished but not closed: nothing else makes its
# Anderton retire it or give it more work. A transcript that cannot be read says nothing either way, so it is left out.
finished_after=${ANDERTON_FINISHED_AFTER:-1200}
span() { # span <seconds>: as 25m, 3h or 2d
  if [ "$1" -ge 86400 ]; then echo "$(($1 / 86400))d"
  elif [ "$1" -ge 3600 ]; then echo "$(($1 / 3600))h"
  else echo "$(($1 / 60))m"; fi
}
finished_not_closed() { # finished_not_closed <record>: prints "<report time><TAB><idle seconds><TAB><last line>", or nothing
  local cache=()
  # The watch's probe asks every minute: a transcript read once is reused until it changes.
  if [ -n "$finished_probe" ]; then
    cache=(--cache-in "$ANDERTON_PROBE_STATE/state-$(printf '%s' "$(jq -r '.name // empty' "$1")" | tr -c 'A-Za-z0-9._-' '_')"
      --cache-out "$ANDERTON_PROBE_STAGE/state-$(printf '%s' "$(jq -r '.name // empty' "$1")" | tr -c 'A-Za-z0-9._-' '_')")
  fi
  "$anderton_scripts/claude-worker.py" finished-state "$1" --home "$home" ${cache[@]+"${cache[@]}"} 2>/dev/null |
    jq -r --argjson after "$finished_after" 'def at: sub("[.][0-9]+Z$"; "Z") | fromdateiso8601;
      select(.report != null and (.after | length) == 0 and .latest != null)
      | (now - (.latest | at) | floor) as $idle
      | select($idle >= $after)
      | [.report.at, ($idle | tostring), .report.line] | join("\t")' 2>/dev/null || true
}
# A Claude worker whose brief is still not in its transcript ANDERTON_UNBEGUN_AFTER seconds (5 minutes) after its start is
# open but not working, and nothing it does will say so. Not past a week: Claude Code deletes old transcripts.
never_began() { # never_began <record>: prints "<start time><TAB><seconds since>", or nothing
  local since
  since=$(jq -r --argjson after "${ANDERTON_UNBEGUN_AFTER:-300}" 'select(.claudeLaunchId != null and .dir != null)
    | (now - (.startedAt | fromdateiso8601) | floor) as $s | select($s >= $after and $s < 604800)
    | [.startedAt, ($s | tostring)] | join("\t")' "$1" 2>/dev/null) || return 0
  [ -n "$since" ] || return 0
  "$anderton_scripts/claude-worker.py" brief-taken "$1" --home "$home" >/dev/null 2>&1 || [ $? -ne 3 ] || printf '%s\n' "$since"
}
ready_to_retire() {
  local r f name dir why at pid start pstart bname bcwd provider lines="" claude_ready=1 state idle line pr told key notice
  local finished_lines="" unbegun_lines="" open_lines="" notices="" left
  # Without the list of background sessions, which have no registry entry, a busy one would read as idle.
  if ! agents_json=$(listed_agents); then
    claude_ready=""
    echo "waiting.sh: claude agents failed, so no Claude worker is judged ready to retire" >&2
  fi
  # Every registry entry on one line each, for last_activity: Claude Code writes each file as one line.
  registry_entries=$(for f in "$sessions"/*.json; do if [ -e "$f" ]; then cat "$f"; echo; fi; done)
  # Only the few registry files that say busy, or waiting on a person, are read in full.
  waiting_sessions=$({ grep -lE '"status"[[:space:]]*:[[:space:]]*"waiting"' "$sessions"/*.json 2>/dev/null || true; } | while IFS= read -r f; do
    IFS=$'\x1f' read -r pid start pstart bname bcwd <<EOF2
$(jq -r '[(.pid // "" | tostring), (.startedAt // "" | if type == "number" then floor | tostring else . end), .procStart // "", .name // "", .cwd // ""] | join("\u001f")' "$f" 2>/dev/null || true)
EOF2
    # Only a live session: an entry a crashed one left says nothing about the worker now.
    if [ -n "$pid" ] && registered_alive "$pid" "$start" "$pstart"; then printf '%s\037%s\n' "$bname" "$bcwd"; fi
  done || true)
  busy_sessions=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    IFS=$'\x1f' read -r pid start pstart bname bcwd <<EOF
$(jq -r '[(.pid // "" | tostring), (.startedAt // "" | if type == "number" then floor | tostring else . end), .procStart // "", .name // "", .cwd // ""] | join("\u001f")' "$f" 2>/dev/null || true)
EOF
    if [ -n "$pid" ] && registered_alive "$pid" "$start" "$pstart"; then busy_sessions="$busy_sessions$bname$(printf '\037')$bcwd
"; fi
  done <<EOF
$(grep -lE '"status"[[:space:]]*:[[:space:]]*"busy"' "$sessions"/*.json 2>/dev/null || true)
EOF
  for r in "$holders"/workers/*.json; do
    [ -f "$r" ] || continue
    [ "$(jq -r '.worktree == true and (.adopted // false) == false' "$r" 2>/dev/null)" = true ] || continue
    name=$(jq -r '.name // empty' "$r")
    dir=$(jq -r '.dir // empty' "$r")
    if [ -z "$name" ] || [ -z "$dir" ]; then continue; fi
    if [ -z "$all" ] && [ "$(jq -r '.root // empty' "$r")" != "$root" ]; then continue; fi
    [ -z "$mine" ] || worker_belongs "$r" "$root" "$mine" || continue
    provider=$(jq -r '.provider // "claude"' "$r")
    # The probe tells only of Claude workers finished by their own report; it reads nothing else.
    if [ -n "$finished_probe" ] && [ "$provider" != claude ]; then continue; fi
    if [ "$provider" = codex ]; then
      "$(dirname "$0")/codex-worker.py" inactive "$r" || continue
    elif [ "$provider" = agy ]; then
      # Listed only when its pane is gone, or herdr shows it idle: a read that fails must not look like readiness.
      agy_check "$r"
      case $agy_state:$agy_status in
        gone:* | running:idle | running:done) ;;
        *) continue ;;
      esac
    elif [ -z "$claude_ready" ] || worker_busy "$r"; then
      continue
    fi
    # Finished by its own last report, though nothing else says so: its watch told until it is closed, and listed here
    # unless Ready to retire already lists it. Not one waiting on a person: that is a block, told as one.
    state=""
    if [ "$provider" = claude ] && ! worker_waiting "$r"; then
      state=$(finished_not_closed "$r")
      [ -n "$state" ] || state=$(never_began "$r")
    fi
    # The probe asks GitHub only of a worker it may tell of.
    if [ -n "$finished_probe" ] && [ -z "$state" ]; then continue; fi
    why=$(finished "$r" || true)
    if [ -n "$state" ]; then
      IFS=$'\t' read -r at idle line <<EOF
$state
EOF
      pr=""
      if [ "$why" = open ]; then pr=", PR open"; fi
      if [ -z "$line" ]; then
        unbegun_lines="$unbegun_lines- $name: started $(span "$idle") ago
"
      elif [ -z "$why" ] || [ "$why" = open ]; then
        finished_lines="$finished_lines- finished, not closed: $name ($(span "$idle")$pr), last line: $line
"
      fi
      # Told once when it enters this state, and again each hour it stays.
      if [ -n "$finished_probe" ]; then
        key=$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '_')
        f="" told=""
        { read -r f told < "$ANDERTON_PROBE_STATE/finished-$key"; } 2>/dev/null || true
        case $told in '' | *[!0-9]*) told=0 ;; esac
        notice="Worker $name has been idle $(span "$idle") since its last report and is not closed$pr. Its last line: $line Retire it (retire.sh $name) once its work is done, or send it its next task."
        if [ -z "$line" ]; then
          notice="Worker $name was started $(span "$idle") ago and has not begun its brief. Look in its tab: if the brief is still in the input box, press Enter there; otherwise retire it (retire.sh $name) and start it again."
        fi
        # Only what fits the watch's wake is told, and bookmarked; the rest is told on a later run.
        if { [ "$f" != "$at" ] || [ $(( $(date +%s) - told )) -ge 3600 ]; } &&
          [ "$(printf '%s%s\n' "$notices" "$notice" | wc -c)" -le 5000 ]; then
          notices="$notices$notice
"
          printf '%s %s\n' "$at" "$(date +%s)" > "$ANDERTON_PROBE_STAGE/finished-$key"
        fi
      fi
      if [ -z "$why" ] || [ "$why" = open ]; then continue; fi
    fi
    # A PR still open is work in flight, however long it waits on review.
    if [ "$why" = open ]; then continue; fi
    # Work done in some other worktree leaves this one at its base, so a worker idle a day is listed too.
    if [ -z "$why" ] && [ "$provider" = claude ]; then
      at=$(last_activity "$r" || true)
      if [ -n "$at" ] && [ $(( $(date +%s) - at )) -ge 86400 ]; then
        why="idle $(( ($(date +%s) - at) / 86400 ))d, no finished work found — check its PR"
      fi
    fi
    [ -n "$why" ] || continue
    if [ -f "${r%.json}.held" ]; then why="$why, but retire.sh held it for messages since its last report (listed above)"; fi
    if [ -d "$dir" ]; then
      case $(worktree_work "$dir" "$(jq -r '.base // empty' "$r")") in
        uncommitted) why="$why, but has uncommitted work" ;;
        unpushed) why="$why, but has commits no remote branch has" ;;
        flagged) why="$why, but git marks files in it assume-unchanged or skip-worktree, so retire.sh will keep it" ;;
        unreadable) why="$why, but git could not read its worktree, so retire.sh will keep it" ;;
      esac
    fi
    # The probe prints neither list.
    [ -z "$finished_probe" ] || continue
    left=$(worker_open_items "$r") || left="its last RESULT: could not be read"
    if [ -n "$left" ]; then
      open_lines="$open_lines- $name: $why
$(printf '%s\n' "$left" | open_item_lines '    ')
"
    else
      lines="$lines- $name: $why
"
    fi
  done
  if [ -n "$finished_probe" ]; then
    printf '%s' "$notices"
    return
  fi
  if [ -n "$lines" ]; then printf '=== Ready to retire (run retire.sh <name>)\n%s' "$lines"; fi
  if [ -n "$open_lines" ]; then
    printf '=== Finished, open items (end each one, then retire.sh <name> --ended "<how each ended>")\n%s' "$open_lines"
  fi
  if [ -n "$unbegun_lines" ]; then
    printf '=== Never began its brief (press Enter in its tab if the brief is in the input box, else retire.sh <name> and start it again)\n%s' "$unbegun_lines"
  fi
  if [ -n "$finished_lines" ]; then
    printf '=== Finished, not closed (retire.sh <name> once its work is done, or send it its next task)\n%s' "$finished_lines"
  fi
}
# For watch.sh's probe: the caller's finished workers to tell now, each bookmarked in ANDERTON_PROBE_STATE.
if [ -n "$finished_probe" ]; then
  [ -n "$mine" ] && [ -n "${ANDERTON_PROBE_STATE:-}" ] && [ -n "${ANDERTON_PROBE_STAGE:-}" ] || exit 0
  ready_to_retire
  exit 0
fi
answering_role() {
  local worker
  worker=$(worker_record "$@")
  if [ -n "$worker" ]; then answering_claim "$worker" "$root"; fi
}
held_by() { # held_by <session id>: true when an Anderton's record names that session
  local r
  while IFS= read -r r; do
    if [ -n "$r" ] && [ "$(jq -r '.sessionId // empty' "$r" 2>/dev/null)" = "$1" ]; then return 0; fi
  done <<EOF
$records
EOF
  return 1
}
answers_for() { # answers_for <name> <cwd> [session id] [pid] [start]: true when the caller's role answers for that session
  [ -z "$mine" ] || [ "$(answering_role "$@")" = "$mine" ]
}
# With --blocked, the repository's Anderton also hears about a session in its repository that is blocked on a
# permission prompt and that no Anderton answers for: prompt.sh lets it answer that one. Reads the entry in $src.
unanswered_prompt() { # unanswered_prompt <name> <cwd> [session id] [pid] [start]
  if [ -z "$blocked" ] || [ -z "$mine" ] || [ "$mine" != "$(holder_record "$root")" ]; then return 1; fi
  if [ "$(project_root "$2")" != "$root" ] || [ -n "$(answering_role "$@")" ]; then return 1; fi
  local r
  while IFS= read -r r; do
    if [ -n "$r" ] && holds_process "$src" "$r"; then return 1; fi
  done <<EOF
$records
EOF
  [ "$(jq -r '.waitingFor // empty' "$src" 2>/dev/null)" = "permission prompt" ]
}

# The handoff file and the open asks of the role the caller holds, and nothing else.
if [ -n "$handoff" ]; then
  if [ -n "$mine" ]; then
    handoff_line "$mine"
    open_asks "$mine"
  fi
  exit 0
fi
if [ -n "$worker_list" ]; then
  [ -n "$mine" ] || exit 0
  for r in "$holders"/workers/*.json; do
    [ -f "$r" ] || continue
    case $worker_list in
      codex | agy) [ "$(record_provider "$r")" = "$worker_list" ] || continue ;;
      transcript) uses_claude_transcript "$r" "$(invoking_provider)" || continue ;;
    esac
    worker_belongs "$r" "$root" "$mine" || continue
    # The other lists are read as bare record paths by the scripts that call them.
    if [ "$worker_list" = all ]; then
      jq -r --arg r "$r" '"\($r)\t\(.provider // "claude"), model \(.model // "not recorded"), effort \(.effort // if .provider == "agy" and (.model // "default") != "default" then "named by the model id" else "not recorded" end)"' "$r" 2>/dev/null ||
        printf '%s\tunreadable record\n' "$r"
    else
      printf '%s\n' "$r"
    fi
  done
  exit 0
fi

if [ -n "$mine" ] && [ -z "$blocked" ]; then open_asks "$mine"; fi

held_worker() { # held_worker <worker_record args...>: true when retire.sh holds that worker, whose hold line stands for it
  local r
  r=$(worker_record "$@")
  [ -n "$r" ] && [ -f "${r%.json}.held" ]
}
# A retirement retire.sh held for messages since the worker's last report stays listed until the worker is retired, so
# the worker is never left idle and unread. Under --blocked, the header alone, which the watch tells once.
for h in "$holders"/workers/*.held; do
  [ -f "$h" ] || continue
  r="${h%.held}.json"
  [ -f "$r" ] || continue
  if [ -z "$all" ] && [ "$(jq -r '.root // empty' "$r" 2>/dev/null)" != "$root" ]; then continue; fi
  [ -z "$mine" ] || worker_belongs "$r" "$root" "$mine" || continue
  jq -r --arg blocked "$blocked" '
    (.messages // []) as $m
    | "=== \(.name) (retire held: "
      + (if ($m | length) > 0 then
           "\($m | length) message(s) since its last report, at \([$m[].at] | join(", ")); read them, then retire.sh \(.name) --reviewed-through \([$m[].at] | max))"
         else "\(.why) Read it, then retire.sh \(.name) --reviewed-through <the current time>)" end)
      + (if $blocked != "" or ($m | length) == 0 then "" else "\n" + ([$m[] | "  \(.at)  \(.from): \(.line)"] | join("\n")) + "\n" end)' \
    "$h" 2>/dev/null || echo "waiting.sh: could not read $h" >&2
done

# The roles on the machine with no live holder, until each is claimed again or released: nothing reaches them, and what
# is sent to them waits in their mailboxes. Not under --blocked: the repository Anderton's probe tells of a role newly
# vacant, once (nanoclaw's scripts/anderton-probe, its roles source).
if [ -z "$blocked" ]; then
  for r in "$holders"/*.json; do
    if [ ! -f "$r" ] || [ "$(role_liveness "$r")" != vacant ]; then continue; fi
    waiting_mail=0
    for f in "$(mailbox_dir "$(jq -r '.root // empty' "$r")" "$(jq -r '.scope // empty' "$r")")"/[0-9]*.json; do
      if [ -f "$f" ]; then waiting_mail=$((waiting_mail + 1)); fi
    done
    printf '=== %s\n' "$(vacant_role_line "$r")"
    if [ "$waiting_mail" -gt 0 ]; then printf '%s message(s) to it wait in its mailbox for its next holder.\n' "$waiting_mail"; fi
    printf 'Or retire it on purpose: %s\n' "$(role_release_command "$r")"
  done
  for r in "$holders"/*.json; do
    if [ ! -f "$r" ] || { [ -n "$mine" ] && [ "$r" -ef "$mine" ]; } || ! unwatched_role "$r"; then continue; fi
    printf '=== Anderton %s in %s is idle and has no running watch: messages, its probe and its workers do not reach it until its next turn. Any prompt in its tab starts one.\n' \
      "$(claim_name "$r")" "$(jq -r '.root // empty' "$r")"
  done
fi

# agy reloads hook and agent configuration mid-session, so a change to any of it since an agy worker started can turn its
# guard off or start an unhooked subagent. Nothing here undoes it; each distinct changed state is one header, which the
# watch tells once. A worker herdr shows blocked waits on a person in its pane.
while IFS= read -r r <&8; do
  [ -n "$r" ] || continue
  if [ -z "$all" ] && [ "$(jq -r '.root // empty' "$r" 2>/dev/null)" != "$root" ]; then continue; fi
  [ -z "$mine" ] || worker_belongs "$r" "$root" "$mine" || continue
  name=$(jq -r '.name // empty' "$r")
  if [ -f "${r%.json}.agy-config" ]; then
    now=$(agy_config_state "$(jq -r '.dir // empty' "$r")")
    changed=$(printf '%s\n' "$now" | grep -vxF -f "${r%.json}.agy-config" | cut -f1 | tr '\n' ' ' || true)
    if [ -n "$changed" ]; then
      printf '=== %s (agy hook or agent configuration changed since it started, so its guard may be off: %sstate %s. Inspect them; nothing was undone)\n' \
        "$name" "$changed" "$(printf '%s' "$now" | sha256_stdin | cut -c1-12)"
    fi
  fi
  agy_check "$r"
  if [ "$agy_state:$agy_status" = running:blocked ]; then
    # The watch tells each distinct line once, and drops what follows the tab: a later block is a line of its own.
    printf '=== %s (agy, blocked on a person in herdr pane %s; open it to respond, or read it with worker.sh output %s)%s\n' "$name" \
      "$(jq -r '.pane // empty' "$r")" "$name" "${blocked:+${agy_change:+$(printf '\t%s' "$agy_change")}}"
  fi
done 8<<EOF
$(jq_files -r 'select(.provider == "agy") | input_filename' -- "$holders"/workers/*.json)
EOF
# The same for an agy Anderton's own checkout, against what it loaded when it claimed the role. It is told in its own
# pane, which the user reads.
while IFS= read -r r; do
  [ -n "$r" ] && { [ -z "$mine" ] || [ "$r" = "$mine" ]; } && [ -f "${r%.json}.agy-config" ] || continue
  [ "$(record_provider "$r")" = agy ] || continue
  # A watch an earlier version started records no start time, and these scripts cannot tell its children from anyone's.
  if [ -s "${r%.json}.watch" ] && [ "$(wc -w < "${r%.json}.watch" | tr -d ' ')" -lt 4 ]; then
    printf '=== Anderton %s (its watch started before these scripts were updated, so it hears no worker reports: run claim.sh again, which restarts it)\n' \
      "$(claim_name "$r")"
  fi
  # From the home and the workspace directories the claim recorded agy loading, as claim.sh fingerprinted them.
  dirs=()
  while IFS= read -r d; do [ -z "$d" ] || dirs+=("$d"); done <<EOF
$(jq -r '(.agyWorkspaces // [.dir])[]' "$r" 2>/dev/null)
EOF
  now=$(HOME=$(jq -r --arg home "$HOME" '.agyHome // $home' "$r") agy_config_state ${dirs[@]+"${dirs[@]}"})
  changed=$(printf '%s\n' "$now" | grep -vxF -f "${r%.json}.agy-config" | cut -f1 | tr '\n' ' ' || true)
  if [ -n "$changed" ]; then
    printf '=== Anderton %s (agy hook or agent configuration changed since it claimed the role, so its guard may be off: %sstate %s. Inspect them; nothing was undone)\n' \
      "$(claim_name "$r")" "$changed" "$(printf '%s' "$now" | sha256_stdin | cut -c1-12)"
  fi
done <<EOF
$records
EOF

# Each entry is judged on one copy: Claude Code rewrites it as the session's status changes, and a session selected
# as blocked but rendered from a newer entry reads as a call unanswered for over a minute, a header the watch never
# reported. Without a temporary file it reads the entry in place, as before.
# The copy sits in this user's own Claude home, never a shared temporary directory another user could reach.
snapdir=$(mktemp -d "$holders/.waiting.XXXXXX" 2>/dev/null) || snapdir=""
entry=""
if [ -n "$snapdir" ]; then
  entry="$snapdir/entry"
  trap 'rm -rf "$snapdir" 2>/dev/null || true' EXIT
fi
pids=$(claim_pids <<< "$records")
# Under --blocked, only an entry that waits on a person decides anything below; and, against a background session blocked
# under the same id, one whose process a claim names.
if [ -n "$blocked" ]; then
  blocked_agents='[]' agents_listed=1
  if command -v claude >/dev/null 2>&1; then list_blocked_agents || agents_listed=""; fi
  claimed=$pids
  if [ -z "$agents_listed" ] || [ "$blocked_agents" = '[]' ]; then claimed=""; fi
  # shellcheck disable=SC2016 # jq expands the filter variables.
  entries=$(jq_files -r --arg pids "$claimed" '($pids | split("\n") | map(split("\t")[0])) as $claimed
    | select(.status == "waiting" or ((.pid | tostring) as $p | any($claimed[]; . == $p))) | input_filename' -- "$sessions"/*.json)
else
  entries=$(printf '%s\n' "$sessions"/*.json)
fi
while IFS= read -r s <&8; do
  [ -e "$s" ] || continue
  src=$s
  if [ -n "$entry" ] && { cat <"$s" >|"$entry"; } 2>/dev/null; then src=$entry; fi
  fields=$(jq -r '[(.pid // "" | tostring), (.startedAt // "" | if type == "number" then floor | tostring else . end), .sessionId // "", .cwd // "", .name // "", .procStart // ""] | join("\u001f")' "$src" 2>/dev/null) || continue
  IFS=$'\x1f' read -r pid start sid cwd name pstart <<EOF
$fields
EOF
  if [ -z "$pid" ] || [ -z "$sid" ]; then continue; fi
  status=$(jq -r '.status // ""' "$src" 2>/dev/null) || continue
  held=""
  while IFS= read -r r; do
    if [ -n "$r" ] && is_holder "$s" "$r"; then held=$r; fi
  done <<EOF
$(claims_of "$pid" <<< "$pids")
EOF
  if [ -n "$held" ]; then
    judged="$judged $sid"
    continue
  fi
  if [ -n "$blocked" ] && [ "$status" != waiting ]; then continue; fi
  tag=""
  if is_worker "$name" "$cwd" "$sid" "$pid" "$start"; then
    if [ -n "$blocked" ] && held_worker "$name" "$cwd" "$sid" "$pid" "$start"; then continue; fi
    [ "$status" = waiting ] || continue
    tag=" (worker)"
  fi
  if [ -z "$all" ] && { [ -z "$cwd" ] || [ "$(project_root "$cwd")" != "$root" ]; }; then
    continue
  fi
  registered_alive "$pid" "$start" "$pstart" || continue
  judged="$judged $sid"
  answers_for "$name" "$cwd" "$sid" "$pid" "$start" || unanswered_prompt "$name" "$cwd" "$sid" "$pid" "$start" || continue

  transcript=""
  for t in "$home"/projects/*/"$sid".jsonl; do
    if [ -e "$t" ]; then
      transcript=$t
      break
    fi
  done
  [ -n "$transcript" ] || continue

  # The registry's status is Claude Code's own record that the session is blocked on a person (a
  # permission prompt, AskUserQuestion), in its main thread or in a sub-agent, whose transcripts sit
  # under <session>/subagents/. Without that status, a main-thread tool call left unanswered for over
  # a minute is probably a permission prompt. Otherwise a turn that ended with Claude's text is waiting.
  # A registry that says busy rules out both: Claude writes each block as it finishes, so a turn
  # that is still running can end in text for a while. Reading only the tails is safe: tool results
  # alternate with assistant entries, so the entries that decide this are within the final few lines.
  {
    tail -n 1000 "$transcript"
    if [ -d "${transcript%.jsonl}/subagents" ]; then
      find "${transcript%.jsonl}/subagents" -name '*.jsonl' -mmin -2880 2>/dev/null | while read -r f; do
        printf '\n{"subagent":"%s"}\n' "$(basename "$f" .jsonl)"
        tail -n 200 "$f"
      done
    fi
  } | jq -nrR --slurpfile reg "$src" --arg name "${name:-${sid%%-*}}${tag}" --arg named "${name:-}" --arg hint "$prompt_hint" --arg cwd "$cwd" --arg blocked "$blocked" '
    def blocks: .message.content | if type == "string" then [{type: "text", text: .}] elif type == "array" then . else [] end;
    def human: .type == "user" and (.isMeta | not)
      and (blocks | all(.[]; .type != "tool_result"))
      and (blocks | any(.[]; .type == "image")
           or ([.[] | select(.type == "text") | .text // ""] | join("\n")
               | gsub("<(?<t>task-notification|system|system-reminder|local-command-stdout|local-command-caveat)>[\\s\\S]*?</\\k<t>>"; "")
               | test("\\S")));
    def said: [.message.content[]? | select(.type == "text") | .text] | join("\n");
    def answers: [.message.content[]? | objects | select(.type == "tool_result")] | length > 0;
    def track($e): reduce ($e.message.content[]? | objects) as $c (.;
        if $c.type == "tool_use" and $e.type == "assistant" then
          .open[$c.id // "?"] = {name: $c.name, input: $c.input, at: $e.timestamp, agent: .agent}
        elif $c.type == "tool_result" then del(.open[$c.tool_use_id // "?"])
        else . end);
    def seconds: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    def calls: map((if .agent then "[sub-agent \(.agent)] " else "" end)
      + "\(.name) (pending \(.pending)s): \(.input | tojson | .[0:200])") | join("\n");
    $reg[0] as $r
    | now as $now
    | ($now - 2 * 86400 | todate) as $since
    | reduce (inputs | fromjson? | objects) as $e ({last: null, said: "", open: {}, agent: null};
        if $e.subagent then .agent = $e.subagent
        elif ($e.timestamp // "") <= $since then .
        elif .agent != null then track($e)
        elif $e.isSidechain then .
        elif $e.type == "assistant" then
          .last = $e | (if ($e | said) != "" then .said = ($e | said) else . end) | track($e)
        elif $e | human then .last = $e | .said = ""
        elif $e | answers then .last = $e | track($e)
        else . end)
    | ([.open[] | . + {pending: ($now - (.at | seconds) | floor)}] | sort_by(-.pending)) as $open
    | ([$open[] | select(.agent == null and .pending > 60)]) as $stuck
    | if $r.status == "waiting" then
        ([$open[] | select(.name == "AskUserQuestion") | .input.questions[]?
          | "\(.question) [\([.options[]?.label] | join(" / "))]"] | join("\n")) as $ask
        | (if $r.statusUpdatedAt then ", since \($r.statusUpdatedAt / 1000 | floor | todate)" else "" end) as $when
        | "=== \($name)  \($cwd)  (waiting: \($r.waitingFor // "input")\($when))"
          + (if $blocked != "" then "" elif $ask != "" then "\n\($ask)\n"
             else "\n" + ([(if $r.waitingFor == "permission prompt" and $named != "" then (if $hint == "prompt" then "Read it with prompt.sh \($named) and put it to the user." else "The user answers it in its tab." end) else "" end),
                ($open | calls), .said[-900:]] | map(select(. != "")) | join("\n")) + "\n" end)
      elif $r.status != "busy" and ($stuck | length) > 0 then
        "=== \($name)  \($cwd)  PERMISSION PROMPT? (pending \($stuck[0].pending)s)\n\($stuck | calls)\n"
      elif $r.status != "busy" and .last.type == "assistant" and (.last | said) != ""
           and all(.last.message.content[]; .type != "tool_use") then
        "=== \($name)  \($cwd)  (last reply \(.last.timestamp))\n\(.said[-900:])\n"
      else empty end' ||
    echo "waiting.sh: could not read $transcript" >&2
done 8<<EOF
$entries
EOF

# A permission request a session's hook holds for the caller while the session's registry doesn't show the block, as
# a sub-agent's can while its session reads busy: one header a request, which the watch tells once.
if [ -n "$mine" ]; then
  owned=" " foreign=" "
  while IFS= read -r f <&8; do
    [ -n "$f" ] || continue
    process_start_matches "$(jq -r '.hookPid // empty' "$f" 2>/dev/null)" "$(jq -r '.hookStart // empty' "$f" 2>/dev/null)" || continue
    r_pid=$(jq -r '.pid // empty' "$f" 2>/dev/null) || continue
    r_reg="$sessions/$r_pid.json"
    [ -f "$r_reg" ] || continue
    [ "$(jq -r '"\(.status // "") \(.waitingFor // "")"' "$r_reg" 2>/dev/null)" != "waiting permission prompt" ] || continue
    # Who answers for a session is decided once a pass, however many requests it holds.
    case $foreign in *" $r_pid "*) continue ;; esac
    case $owned in *" $r_pid "*) ;; *)
      if [ "$(request_owner "$r_reg")" = "$mine" ]; then owned="$owned$r_pid "; else foreign="$foreign$r_pid "; continue; fi ;;
    esac
    jq -r '"=== \(.name)  \(.cwd)  (permission request \(.id[0:8]) from its \(if .agentId then "sub-agent \(.agentType // "agent")" else "main conversation" end); read it with prompt.sh \(.name))"' "$f" 2>/dev/null || true
  done 8<<EOF
$(jq_files -r --arg root "$root" "select(.root == \$root) | input_filename" -- "$holders"/requests/*.json)
EOF
fi

[ -n "$blocked" ] || ready_to_retire

if [ -n "$mine" ] && { [ -z "$blocked" ] || [ -n "${ANDERTON_PENDING_PROBE_STAGE:-}" ]; }; then
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    name=$(jq -r .name "$r")
    id=$(jq -r '.id // empty' "$r")
    if [ -z "$id" ]; then
      [ -n "$blocked" ] || printf '=== %s (Codex, waiting for thread registration)\n' "$name"
      continue
    fi
    if [ -n "$blocked" ]; then
      "$anderton_scripts/codex-worker.py" blocker-during-notice "$r" "$ANDERTON_PENDING_PROBE_STAGE" "$ANDERTON_BLOCKER_BOOKMARKS" || true
      continue
    fi
    if ! state=$("$anderton_scripts/codex-worker.py" state "$r" 2>/dev/null); then
      printf '=== %s (Codex %s, status unavailable)\n' "$name" "$id"
      continue
    fi
    flags=$(printf '%s' "$state" | jq -r '[.activeFlags[]? |
      if . == "waitingOnApproval" then "approval" elif . == "waitingOnUserInput" then "user input" else empty end] | join(" and ")')
    if [ -n "$flags" ]; then
      printf '=== %s (Codex %s, waiting on %s)\nOpen its worker pane to respond.\n' "$name" "$id" "$flags"
    fi
  done <<EOF
$("$anderton_scripts/waiting.sh" --codex-workers)
EOF
fi

# The You Should Know plugin's notes it has seen and not marked known. Its store is a private format, so a store
# of any other shape makes jq fail, and prints nothing.
you_should_know() {
  local f notes
  notes=$(for f in "$home"/plugins/store/cc-plugin-you-should-know_builtin-*.json; do
    [ -f "$f" ] || continue
    jq -r '(.seen - .known)[] | strings | "- " + gsub("\\s+"; " ")' "$f" 2>/dev/null || true
  done)
  if [ -n "$notes" ]; then printf '=== You Should Know, not yet reported\n%s\n' "$notes"; fi
}
[ -n "$blocked" ] || you_should_know

# `claude agents` reports each background session with a state. A blocked one waits on a person however long ago it
# stopped; a done one is listed while its turn is recent.
command -v claude >/dev/null 2>&1 || exit 0
if [ -n "$blocked" ]; then agents_json=$blocked_agents; else agents_json=$(listed_agents) || agents_listed=""; fi
if [ -z "${agents_listed-1}" ]; then
  # One unchanging line, which the watch tells once.
  echo "=== Background sessions could not be listed: claude agents failed, so one blocked on a person is not shown here"
  exit 0
fi
printf '%s' "$agents_json" |
  jq -r '.[]? | select(.kind == "background" and (.state == "blocked" or .state == "done"))
    | [.name // "", .sessionId // "", .cwd // "", .state] | join("\u001f")' 2>/dev/null |
  while IFS=$'\x1f' read -r name sid cwd state; do
    [ -n "$sid" ] || continue
    case "$judged " in *" $sid "*) continue ;; esac
    if held_by "$sid"; then continue; fi
    tag=""
    if is_worker "$name" "$cwd" "$sid"; then
      if [ -n "$blocked" ] && held_worker "$name" "$cwd" "$sid"; then continue; fi
      [ "$state" = blocked ] || continue
      tag=" (worker)"
    fi
    if [ -n "$blocked" ] && [ "$state" != blocked ]; then continue; fi
    if [ -z "$all" ] && { [ -z "$cwd" ] || [ "$(project_root "$cwd")" != "$root" ]; }; then
      continue
    fi
    answers_for "$name" "$cwd" "$sid" || continue
    for t in "$home"/projects/*/"$sid".jsonl; do
      [ -e "$t" ] || continue
      tail -n 400 "$t" | jq -nrR --arg name "${name:-${sid%%-*}}${tag}" --arg cwd "$cwd" --arg state "$state" --arg blocked "$blocked" '
        [inputs | fromjson? | objects] as $e
        | ([$e[] | select(.type == "assistant")
            | [.message.content[]? | objects | select(.type == "text") | .text] | join("\n")
            | select(. != "")] | last // "") as $said
        | ([$e[] | .timestamp // empty] | last // "") as $at
        | (reduce $e[] as $x ({}; reduce ($x.message.content[]? | objects) as $c (.;
            if $c.type == "tool_use" and $x.type == "assistant" then .[$c.id // "?"] = {name: $c.name, input: $c.input}
            elif $c.type == "tool_result" then del(.[$c.tool_use_id // "?"])
            else . end))) as $open
        | ([$open[] | select(.name == "AskUserQuestion") | .input.questions[]?
            | "\(.question) [\([.options[]?.label] | join(" / "))]"] | join("\n")) as $ask
        | ([$open[] | select(.name != "AskUserQuestion") | "\(.name) (pending): \(.input | tojson | .[0:200])"]
            | join("\n")) as $calls
        | if $state == "done" and $at < (now - 2 * 86400 | todate) then empty
          else "=== \($name)  \($cwd)  (background, \($state)\(if $at != "" then " since \($at)" else "" end))"
            + (if $blocked != "" then "" elif $ask != "" then "\n\($ask)\n"
               else "\n" + ([$calls, $said[-900:]] | map(select(. != "")) | join("\n")) + "\n" end)
          end' || echo "waiting.sh: could not read $t" >&2
      break
    done
  done
