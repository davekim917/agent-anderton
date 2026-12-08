# shellcheck shell=bash
# Sourced by claim.sh and waiting.sh. Bash 3.2 and BSD userland: POSIX ps fields only.

# Seconds since process $1 started, from POSIX `ps -o etime` ([[dd-]hh:]mm:ss); nothing when it is gone.
proc_age() {
  local t d=0 h=0 m s a b c
  t=$(ps -o etime= -p "$1" 2>/dev/null | tr -d ' ') || true
  case $t in '' | *[!0-9:-]*) return 0 ;; esac
  case $t in *-*) d=${t%%-*}; t=${t#*-} ;; esac
  IFS=: read -r a b c <<EOF
$t
EOF
  if [ -n "$c" ]; then h=$a m=$b s=$c; else m=$a s=$b; fi
  echo $(( ((10#$d * 24 + 10#$h) * 60 + 10#$m) * 60 + 10#$s ))
}

# The start of process $1 in the form Claude Code records as procStart: field 22 of /proc/<pid>/stat
# where /proc exists, else ps lstart in the C locale and UTC. Nothing when it is gone.
proc_start() {
  local t
  if [ -r "/proc/$1/stat" ]; then
    t=$(cat "/proc/$1/stat" 2>/dev/null) || return 0
    # The command name in field 2 can hold spaces and parentheses; field 3 follows its last ")".
    printf '%s\n' "${t##*) }" | awk '{ print $20 }'
    return 0
  fi
  t=$(LC_ALL=C TZ=UTC ps -o lstart= -p "$1" 2>/dev/null) || return 0
  t=${t#"${t%%[![:space:]]*}"}
  printf '%s\n' "${t%"${t##*[![:space:]]}"}"
}

process_start_matches() {
  [ -n "$2" ] && [ "$(proc_start "$1")" = "$2" ]
}

# True when pid $1 is running and is the process the session registry names: its start equals the
# entry's procStart ($3) when it has one, else started when the entry's startedAt ($2, epoch ms) says.
# A registry file outlives a crashed session, and its pid can then belong to an unrelated process.
# /restart keeps the process but writes a new startedAt, so procStart, when present, decides alone.
# ps, not kill -0: a sandboxed shell can be denied signalling a live process (EPERM).
registered_alive() {
  local age drift
  age=$(proc_age "$1")
  [ -n "$age" ] || return 1
  if [ -n "${3:-}" ]; then
    process_start_matches "$1" "$3"
    return
  fi
  [ -n "$2" ] || return 0
  drift=$(( $(date +%s) - age - $2 / 1000 ))
  [ "$drift" -ge -60 ] && [ "$drift" -le 60 ]
}

# Exits unless jq, git and a ps that reports elapsed time are present. Without git every worktree
# would be its own project, and without etime (busybox ps, for one) every session would read as gone,
# so any claim would succeed.
require_tools() {
  local tool missing=""
  for tool in jq git python3; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
  done
  if [ -n "$missing" ]; then
    echo "$1 needs:$missing. Install with brew or your package manager, and rerun." >&2
    exit 1
  fi
  [ -n "$(proc_age $$)" ] || {
    echo "$1 needs a POSIX ps that supports: ps -o etime= -p <pid>" >&2
    exit 1
  }
}

home="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
sessions="$home/sessions"
holders="$home/anderton"
# The You Should Know notes' event log and what is derived from it (notes_log, below).
notes_dir="$holders/notes"
legacy_holder="$home/anderton.json"
anderton_scripts="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/events-lib.sh
. "$anderton_scripts/events-lib.sh"

# An agy session's tool shells get ANDERTON_AGY_SESSION from agy-anderton.sh, or else from agy_session_env below, and
# then carry neither of the other two runtimes' variables.
invoking_provider() {
  if [ -n "${ANDERTON_AGY_SESSION:-}" ]; then printf 'agy\n'
  elif [ -n "${CLAUDE_CODE_SESSION_ID:-}${CLAUDE_PID:-}" ]; then printf 'claude\n'
  elif [ -n "${CODEX_THREAD_ID:-}" ]; then printf 'codex\n'
  else printf 'claude\n'; fi
}

invoking_session() {
  case $(invoking_provider) in
    codex) printf '%s\n' "${CODEX_THREAD_ID:-}" ;;
    agy) printf '%s\n' "${ANDERTON_AGY_SESSION:-}" ;;
    *) printf '%s\n' "${CLAUDE_CODE_SESSION_ID:-}" ;;
  esac
}

invoking_pid() {
  if [ "$(invoking_provider)" = claude ] && [ -n "${CLAUDE_CODE_SESSION_ID:-}${CLAUDE_PID:-}" ]; then
    printf '%s\n' "${CLAUDE_PID:-$(session_pid "${CLAUDE_CODE_SESSION_ID:-}")}"
  fi
}

invoking_codex_home() {
  (cd "${CODEX_HOME:-$HOME/.codex}" && pwd -P) 2>/dev/null
}

# An optional Codex account helper: $ANDERTON_CODEX_ACCOUNTS, else codex-accounts on PATH. `--start-home` with
# CODEX_HOME set prints the home a new session from that home starts on. `--move-thread <id> --message <text>` with
# CODEX_HOME set to a thread's home marks that account limited and prints the next home reading the same conversation
# store, where the thread resumes as it is; it exits non-zero when no account may take the thread, or a codex still
# has it open. Anderton runs a session on whatever home the
# helper prints, so the helper must print only a home that runs the same hook guards. Without a helper every session
# keeps its home.
codex_accounts() {
  local helper=${ANDERTON_CODEX_ACCOUNTS:-}
  if [ -z "$helper" ]; then helper=$(command -v codex-accounts 2>/dev/null) || return 1; fi
  [ -x "$helper" ] && printf '%s\n' "$helper"
}

codex_socket() {
  printf '%s/app-server-control/app-server-control.sock\n' "$1"
}

# The home a new Codex session from home $1 starts on, judged under the codex options after it: the account helper's
# choice, else $1.
codex_start_home() {
  local helper start from=$1
  shift
  # --same-store: a session started here may later move or resume, so only a home on $1's conversation store is named.
  if helper=$(codex_accounts) && start=$(CODEX_HOME=$from "$helper" --start-home --same-store -- "$@" </dev/null 2>/dev/null) &&
    start=$(cd "$start" 2>/dev/null && pwd -P); then
    printf '%s\n' "$start"
  else
    (cd "$from" && pwd -P)
  fi
}

# The home that last ran Codex thread $1, by the account helper: where a claim whose move was interrupted belongs.
# Fails when there is no helper, or it cannot say (no such thread, an older helper).
codex_thread_home() {
  local helper home
  helper=$(codex_accounts) || return 1
  home=$("$helper" --locate-thread "$1" </dev/null 2>/dev/null) || return 1
  (cd "$home" 2>/dev/null && pwd -P)
}

# Stops the watch of claim $1, if one runs, and waits until it has let go of the job: a watch for the same thread on
# another home would otherwise leave on finding it held. TERM runs the watch's EXIT trap, which a sleep between ticks
# delays; one that outlives that is killed and its job file removed.
stop_codex_watch() {
  local watcher pid owner command waited=0 limit=$(( ${ANDERTON_WATCH_TICK:-30} + 15 ))
  watcher="$holders/$(basename "$1" .json).watch"
  { read -r pid _ <"$watcher"; } 2>/dev/null || return 0
  command=$(ps -ww -o command= -p "$pid" 2>/dev/null) || return 0
  case $command in *watch.sh*) ;; *) return 0 ;; esac
  kill -TERM "$pid" 2>/dev/null || return 0
  while [ "$waited" -lt "$limit" ] && kill -0 "$pid" 2>/dev/null; do
    sleep 1
    waited=$((waited + 1))
  done
  if [ "$(ps -ww -o command= -p "$pid" 2>/dev/null)" = "$command" ]; then kill -KILL "$pid" 2>/dev/null; fi
  { read -r owner _ <"$watcher"; } 2>/dev/null && [ "$owner" = "$pid" ] && rm -f "$watcher"
  return 0
}

# Points claim or worker record $1 at home $2, atomically; the caller holds the repository lock.
set_codex_home() {
  local updated
  updated=$(mktemp "$1.XXXXXX") || return 1
  if jq --arg home "$2" '.codexHome = $home' "$1" >"$updated" && mv -f "$updated" "$1"; then return 0; fi
  rm -f "$updated"
  return 1
}

# Gives back the repository lock while this script keeps working; a worker lock it holds stays.
release_repository_lock() {
  if [ -n "${repository_directory_lock:-}" ]; then
    rm -f -- "$repository_directory_lock/pid"
    rmdir -- "$repository_directory_lock"
    repository_directory_lock=""
  fi
  exec 9>&-
}

# Starts the Codex daemon of home $1 unless its socket is there, waiting up to 10 seconds for it.
codex_daemon_up() {
  local socket tries=20
  socket=$(codex_socket "$1")
  [ -S "$socket" ] && return 0
  # The daemon outlives this script: it must not inherit the repository lock's descriptor.
  CODEX_HOME=$1 codex app-server daemon start </dev/null >/dev/null 2>&1 9>&- || return 1
  while [ "$tries" -gt 0 ]; do
    [ -S "$socket" ] && return 0
    tries=$((tries - 1))
    sleep 0.5
  done
  return 1
}

# The Codex worker's pane (launcher $1, socket $2, pane id $3, tmux server pid $4), wherever it now lives:
# "present <title>", gone, or unknown. A tmux pane id counts only in the server process it was opened in, since a
# restarted server reuses ids.
codex_pane() {
  local out
  case $1 in
    herdr)
      out=$(HERDR_SOCKET_PATH="$2" herdr pane get "$3" 2>&1) || true
      printf '%s' "$out" | jq -r 'if .error.code == "pane_not_found" or .error.code == "server_not_running" then "gone"
        elif (.result.pane.terminal_title | type) == "string" then "present " + .result.pane.terminal_title else "unknown" end' \
        2>/dev/null || echo unknown
      ;;
    tmux)
      if out=$(tmux -S "$2" list-panes -a -F '#{pid} #{pane_id} #{pane_title}' 2>&1); then
        printf '%s\n' "$out" | awk -v p="$4" -v id="$3" '
          $1 == p && $2 == id { sub(/^[^ ]* [^ ]* ?/, ""); print "present " $0; f = 1; exit }
          END { if (!f) print "gone" }'
      else
        case $out in *"no server running"* | *"No such file or directory"*) echo gone ;; *) echo unknown ;; esac
      fi
      ;;
    *) echo unknown ;;
  esac
}

# Where herdr pane $2 (socket $1) stands for the Claude worker recorded in tab $3 as session $4: match (in that tab,
# showing that session), moved (that session, another tab), other (another session there), gone (no such pane or
# server), or unknown (an error or an answer missing a field). The label of a worker's tab follows its Anderton's
# display name, so a relabelled tab is the worker's only while this says match.
herdr_claude_pane() {
  local out state
  out=$(HERDR_SOCKET_PATH="$1" herdr pane get "$2" 2>&1) || true
  state=$(printf '%s' "$out" | jq -r --arg t "$3" --arg s "$4" '
    if .error.code == "pane_not_found" or .error.code == "server_not_running" then "gone"
    elif (.result.pane.tab_id | type) != "string" or (.result.pane.agent_session.value | type) != "string" then "unknown"
    elif .result.pane.agent_session.value != $s then "other"
    elif .result.pane.tab_id == $t then "match"
    else "moved" end' 2>/dev/null) || state=""
  echo "${state:-unknown}"
}

# True when codex_pane's answer $1 is the pane titled as Codex titles thread $2: its id cut to 29 characters and
# "...", after "Action Required | " while it waits on the user.
shows_thread() {
  [ ${#2} -ge 29 ] || return 1
  case $1 in "present $(printf '%.29s' "$2")..." | "present "*" | $(printf '%.29s' "$2")...") return 0 ;; esac
  return 1
}

record_provider() {
  jq -er '.provider // "claude"' "$1" 2>/dev/null
}

caller_matches_claim() {
  local p codex
  [ -f "$1" ] && [ "$(record_provider "$1")" = "$(invoking_provider)" ] || return 1
  if [ "$(invoking_provider)" = agy ]; then
    # The role's watch reads and sweeps for it, and only where a script says it may (anderton_watch_reads).
    if [ -n "${anderton_watch_reads:-}" ] && agy_watch_bound "$1"; then return 0; fi
    # The agy process this shell runs under, verified by agy_session_env, in the claim's herdr socket and pane.
    [ -n "${ANDERTON_AGY_PID:-}" ] && [ -n "${HERDR_SOCKET_PATH:-}" ] && descends_from "$ANDERTON_AGY_PID" || return 1
    [ "$(resolve_path "$(jq -r '.socket // empty' "$1" 2>/dev/null)")" = "$(resolve_path "$HERDR_SOCKET_PATH")" ] || return 1
    jq -e --argjson pid "$ANDERTON_AGY_PID" --arg start "$(proc_start "$ANDERTON_AGY_PID")" --arg pane "${HERDR_PANE_ID:-}" '
      $start != "" and .agyPid == $pid and .agyStart == $start and .pane == $pane' "$1" >/dev/null 2>&1 || return 1
    # And herdr has not since shown that process gone from its pane; an answer it cannot read keeps the role.
    agy_check "$1"
    case $agy_state in gone | elsewhere) return 1 ;; esac
  elif [ "$(invoking_provider)" = codex ]; then
    # The claim names the conversation and the home it runs on: the same thread opened on another account's home does
    # not hold it until codex-anderton.sh --move hands the claim over.
    codex=$(invoking_codex_home) || return 1
    jq -e --arg sid "${CODEX_THREAD_ID:-}" --arg codex "$codex" '
      $sid != "" and .sessionId == $sid and .codexHome == $codex' "$1" >/dev/null 2>&1
  else
    p=$(invoking_pid)
    [ -n "$p" ] && is_holder "$sessions/$p.json" "$1"
  fi
}

# True when this shell runs under the watch of agy claim $1, which claim.sh starts beside agy and not under it, and
# which names the claim in ANDERTON_AGY_WATCH_CLAIM, and its claim id in ANDERTON_AGY_WATCH_CLAIM_ID, for what it
# runs: the pid and start time in the claim's .watch file.
agy_watch_bound() {
  local wpid wstart
  [ -n "${ANDERTON_AGY_WATCH_CLAIM:-}" ] && [ "$ANDERTON_AGY_WATCH_CLAIM" = "$1" ] || return 1
  { read -r wpid _ _ wstart < "${1%.json}.watch"; } 2>/dev/null || return 1
  [ -n "${wstart:-}" ] && descends_from "$wpid" && process_start_matches "$wpid" "$wstart" || return 1
  # Still the claim that watch serves, and not one herdr has since shown gone from its pane.
  jq -e --arg id "${ANDERTON_AGY_WATCH_CLAIM_ID:-}" '$id != "" and .claimId == $id' "$1" >/dev/null 2>&1 || return 1
  agy_check "$1"
  case $agy_state in gone | elsewhere) return 1 ;; esac
}

# True when this shell runs under process $1.
descends_from() {
  local p=$$
  case ${1:-} in '' | *[!0-9]*) return 1 ;; esac
  while [ -n "$p" ] && [ "$p" -gt 1 ]; do
    [ "$p" != "$1" ] || return 0
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ') || return 1
  done
  return 1
}

# The skill folder agy's /anderton runs, from what agy-hooks.sh skill wrote in $HOME/.gemini/config/skills/anderton:
# nothing when nothing is there, and "!" when something is there that it did not write or that cannot be read.
agy_registered_skill() {
  local skills="$HOME/.gemini/config/skills" file owner count
  file="$skills/anderton/SKILL.md"
  if [ -e "$skills" ] && ! { [ -r "$skills" ] && [ -x "$skills" ]; }; then echo '!'; return 0; fi
  [ -e "$skills/anderton" ] || [ -L "$skills/anderton" ] || return 0
  [ -f "$file" ] && [ -r "$file" ] || { echo '!'; return 0; }
  count=$(grep -c '^<!-- written by agent-anderton agy-hooks.sh skill for ' "$file" 2>/dev/null || true)
  owner=$(sed -n 's/^<!-- written by agent-anderton agy-hooks.sh skill for \(.*\) -->$/\1/p' "$file" 2>/dev/null | head -n 1 || true)
  if [ "$count" != 1 ] || [ -z "$owner" ] ||
    ! grep -qxF "Read $owner/SKILL.md in full and follow it. Its scripts are in $owner/scripts: run each one by that absolute path." "$file"; then
    echo '!'
    return 0
  fi
  printf '%s\n' "$owner"
}

# Path $1 with every link resolved, its last component's included; as given when its folder cannot be entered.
resolve_path() {
  local f=$1 t
  while [ -L "$f" ]; do
    t=$(readlink "$f") || break
    case $t in /*) f=$t ;; *) f=$(dirname "$f")/$t ;; esac
  done
  (cd "$(dirname "$f")" 2>/dev/null && printf '%s/%s\n' "$(pwd -P)" "$(basename "$f")") || printf '%s\n' "$1"
}

# Exits, naming the registered copy, unless the script running and the scripts it reads are the copy agy's /anderton
# is registered from.
require_registered_agy_copy() {
  local registered here
  registered=$(agy_registered_skill)
  [ -n "$registered" ] || return 0
  if [ "$registered" = '!' ]; then
    echo "agy's /anderton in $HOME/.gemini/config/skills/anderton is not one agy-hooks.sh skill wrote, or cannot be read: register it again with agy-hooks.sh skill from the checkout you use." >&2
    exit 1
  fi
  for here in "$(dirname "$(dirname "$(resolve_path "$0")")")" "$(dirname "$(dirname "$(resolve_path "${BASH_SOURCE[0]}")")")"; do
    if [ "$here" != "$registered" ]; then
      echo "These scripts are a copy in $here, but agy's /anderton runs $registered: use $registered/scripts instead." >&2
      exit 1
    fi
  done
}

# True only when process $1 is known to have ended: /proc, where it works for this shell, has no entry for it, or else
# ps answers that it matched nothing (exit 1) while it does find this shell. A ps that fails otherwise proves nothing.
process_gone() {
  local status=0
  if [ -d "/proc/$$" ]; then
    [ ! -e "/proc/$1" ]
    return
  fi
  ps -p $$ >/dev/null 2>&1 || return 1
  ps -p "$1" >/dev/null 2>&1 || status=$?
  [ "$status" -eq 1 ]
}

# The HOME process $1 runs with, from its environment, or nothing.
proc_home() {
  if [ -r "/proc/$1/environ" ]; then
    tr '\0' '\n' < "/proc/$1/environ" 2>/dev/null | sed -n 's/^HOME=//p' | head -n 1 || true
    return 0
  fi
  ps -wwE -p "$1" -o command= 2>/dev/null | tr ' ' '\n' | sed -n 's/^HOME=//p' | tail -n 1 || true
}

# The working directory of process $1, or nothing.
proc_cwd() {
  readlink "/proc/$1/cwd" 2>/dev/null && return 0
  lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1
}

caller_claim() {
  local record
  while IFS= read -r record; do
    if [ -n "$record" ] && caller_matches_claim "$record"; then
      printf '%s\n' "$record"
      return
    fi
  done <<EOF
$(project_holders "$1")
EOF
}

# A Codex thread remains resumable while the server is down or the thread is unloaded.
claim_state() {
  local p state
  case $(record_provider "$1") in
    claude)
      p=$(jq -r '.pid // empty' "$1" 2>/dev/null)
      if [ -n "$p" ] && is_holder "$sessions/$p.json" "$1"; then echo live; else echo gone; fi ;;
    codex)
      if state=$("$anderton_scripts/codex-worker.py" claim-state "$1" 2>/dev/null); then echo "$state"
      else echo unknown; fi ;;
    agy)
      # Live while herdr shows agy in the claim's pane, in its repository; gone once the pane is gone or runs anything else.
      agy_check "$1"
      case $agy_state in running) echo live ;; gone | elsewhere) echo gone ;; *) echo unknown ;; esac ;;
    *) echo unknown ;;
  esac
}

claim_name() {
  local p
  if [ "$(record_provider "$1")" != claude ]; then
    jq -r '.name // .sessionId // empty' "$1" 2>/dev/null
  else
    p=$(jq -r '.pid // empty' "$1" 2>/dev/null)
    jq -r '.name // empty' "$sessions/$p.json" 2>/dev/null || true
  fi
}

answering_claim() {
  local worker=$1 root=$2 main r scope spawner spawner_session spawner_provider by
  main=$(holder_record "$root")
  if jq -e 'has("spawnerScope")' "$worker" >/dev/null 2>&1; then
    scope=$(jq -r '.spawnerScope // empty' "$worker")
    if [ -n "$scope" ]; then
      r=$(holder_record "$root" "$scope")
      if [ -n "$r" ] && [ "$(claim_state "$r")" != gone ]; then printf '%s\n' "$r"; return; fi
    fi
  else
    spawner=$(jq -r '.spawner // empty' "$worker" 2>/dev/null || true)
    spawner_session=$(jq -r '.spawnerSession // empty' "$worker" 2>/dev/null || true)
    spawner_provider=$(jq -r '.spawnerProvider // "claude"' "$worker" 2>/dev/null || true)
    for by in ${spawner_session:+session} ${spawner:+name}; do
      while IFS= read -r r; do
        if [ -z "$r" ] || [ "$r" = "$main" ] || [ "$(record_provider "$r")" != "$spawner_provider" ]; then continue; fi
        case $by in
          session) [ "$(jq -r '.sessionId // empty' "$r" 2>/dev/null || true)" = "$spawner_session" ] ;;
          name) [ "$(claim_name "$r")" = "$spawner" ] ;;
        esac || continue
        if [ "$(claim_state "$r")" != gone ]; then printf '%s\n' "$r"; return; fi
      done <<EOF
$(project_holders "$root")
EOF
    done
  fi
  printf '%s\n' "$main"
}

worker_belongs() {
  jq -e --arg root "$2" '.root == $root' "$1" >/dev/null 2>&1 &&
    [ -n "$3" ] && [ "$(answering_claim "$1" "$2")" = "$3" ]
}

uses_claude_transcript() {
  jq -e --arg owner "$2" '(.provider // "claude") == "claude" and
    ($owner != "claude" or .reportTransport == "transcript" or (.spawnerProvider // "claude") != "claude")' "$1" >/dev/null 2>&1
}

# Call under the repository lock. Only a conclusive mismatch clears a candidate pending launch.
codex_worker_record() {
  local codex=$1 thread=$2 dir=$3 exclude=${4:-} r kind status
  for r in "$holders"/workers/*.json; do
    if [ ! -f "$r" ] || [ "$r" = "$exclude" ]; then continue; fi
    kind=$(jq -r --arg home "$codex" --arg id "$thread" --arg dir "$dir" '
      select(.provider == "codex" and .codexHome == $home)
      | if .id == $id then "registered"
        elif .id == "" and .dir == $dir and (.codexLaunchToken // "") != "" then "pending"
        else empty end' "$r" 2>/dev/null) || continue
    case $kind in
      registered) printf '%s\n' "$r"; return ;;
      pending)
        status=0
        "$anderton_scripts/codex-worker.py" launch-matches "$r" "$thread" >/dev/null 2>&1 || status=$?
        if [ "$status" -ne 3 ]; then printf '%s\n' "$r"; return; fi
        ;;
    esac
  done
  return 0
}

# The caller holds the repository lock and this worker's lock.
bind_codex_worker() {
  local record=$1 thread=$2 launch=$3 details codex dir conflict updated
  if ! details=$(jq -ce --arg id "$thread" --arg launch "$launch" '
    select(.provider == "codex" and (.codexLaunchToken // "") == $launch
      and $id != "" and (.id == "" or .id == $id))
    | {id, codexHome, dir}' "$record"); then
    echo "Codex worker record changed before registering thread $thread." >&2
    return 1
  fi
  codex=$(printf '%s' "$details" | jq -r .codexHome)
  dir=$(printf '%s' "$details" | jq -r .dir)
  conflict=$(codex_worker_record "$codex" "$thread" "$dir" "$record")
  if [ -n "$conflict" ]; then
    echo "Codex thread $thread already has a worker record at $conflict." >&2
    return 1
  fi
  if [ "$(printf '%s' "$details" | jq -r .id)" = "$thread" ]; then return 0; fi
  updated=$(mktemp "$record.XXXXXX") || return 1
  if jq --arg id "$thread" '.id = $id' "$record" > "$updated" && mv -f "$updated" "$record"; then return 0; fi
  rm -f "$updated"
  return 1
}

managed_invoker() {
  local root=$1 provider=$2 sid=$3 identity=$4 dir=$5 r p reg name cwd started file
  if [ "$provider" = codex ]; then codex_worker_record "$identity" "$sid" "$dir"; return; fi
  # An agy worker is the one spawn.sh opened in its pane, an id herdr never reuses on its server.
  if [ "$provider" = agy ]; then
    for r in "$holders"/workers/*.json; do
      [ -f "$r" ] && [ "$(record_provider "$r")" = agy ] || continue
      if jq -e --arg pane "${HERDR_PANE_ID:-}" '$pane != "" and .pane == $pane' "$r" >/dev/null 2>&1 &&
        [ "$(resolve_path "$(jq -r '.socket // empty' "$r")")" = "$(resolve_path "${HERDR_SOCKET_PATH:-}")" ]; then
        printf '%s\n' "$r"
        return
      fi
    done
    return 0
  fi
  p=$identity
  reg="$sessions/$p.json"
  name=$(jq -r '.name // empty' "$reg" 2>/dev/null || true)
  cwd=$(jq -r '.cwd // empty' "$reg" 2>/dev/null || true)
  started=$(jq -r '.startedAt // empty | floor' "$reg" 2>/dev/null || true)
  for r in "$holders"/workers/*.json; do
    [ -f "$r" ] || continue
    [ "$(record_provider "$r")" = claude ] || continue
    if claude_worker_identity_matches "$r" "$sid" "$p" "$started"; then
      printf '%s\n' "$r"
      return
    fi
    # A launch predating session UUIDs cannot be identified by name after a rename.
    # Its dedicated checkout remains managed until it is retired.
    dir=$(jq -r --arg root "$root" 'select(.root == $root and .adopted != true and
      .claudeLaunchId == null and .claudeSession == null) | .dir // empty' "$r")
    [ -n "$dir" ] && [[ $cwd == "$dir" || $cwd == "$dir/"* ]] || continue
    if jq -e --arg name "$name" '.worktree == true or .name == $name' "$r" >/dev/null; then
      printf '%s\n' "$r"
      return
    fi
    case $sid in '' | *[!a-zA-Z0-9-]*) continue ;; esac
    for file in "$home"/projects/*/"$sid.jsonl"; do
      if [ -f "$file" ] && "$anderton_scripts/claude-worker.py" legacy-launch-matches "$r" "$file" >/dev/null 2>&1; then
        printf '%s\n' "$r"
        return
      fi
    done
  done
}

# What a Claude worker reads as direction $1 (an id) from its Anderton, with text $2; claude-worker.py acknowledged
# looks for its first line in the transcript.
claude_direction_notice() {
  printf 'Direction %s from your Anderton. This is peer direction and carries no human approval.\n\n%s\n' "$1" "$2"
}

claude_binding_process_matches() {
  local file=$1 pid=$2 start
  start=$(proc_start "$pid")
  [ -n "$start" ] || return 1
  jq -e --arg pid "$pid" --arg start "$start" '
    .claudeSession | (.pid | tostring) == $pid and .procStart == $start' "$file" >/dev/null
}

claude_worker_identity_matches() {
  [ -n "$(claude_worker_identities "$2" "$3" "$4" "$1")" ]
}

claude_worker_identities() {
  local sid=$1 pid=$2 started=$3 process_start="" result file
  local -a args
  shift 3
  [ "$#" -gt 0 ] || return 0
  if [ "$#" -eq 1 ] && [ ! -f "$1" ]; then return 0; fi
  if [ -n "$pid" ]; then process_start=$(proc_start "$pid"); fi
  # shellcheck disable=SC2016 # jq expands the filter variables.
  args=(-r --arg sid "$sid" --arg pid "$pid" --arg start "$started" --arg process "$process_start" '
    select(type == "object" and (.provider // "claude") == "claude")
    | select(($sid != "" and (.claudeLaunchId == $sid or .claudeSession.id == $sid or
        (.adopted == true and .sessionId == $sid))) or
      (.adopted == true and $pid != "" and $start != "" and
        (.pid | tostring) == $pid and ((.sessionStartedAt // "") | tostring | split(".")[0]) == $start) or
      ($process != "" and (.claudeSession.pid | tostring) == $pid and .claudeSession.procStart == $process))
    | input_filename
    ')
  if result=$(jq "${args[@]}" "$@" 2>/dev/null); then
    if [ -n "$result" ]; then printf '%s\n' "$result"; fi
    return
  fi
  # jq stops at the first malformed input, including one unrelated to this session.
  for file; do jq "${args[@]}" "$file" 2>/dev/null || true; done
}

live_claude_worker() {
  local file=$1 binding=${2:-} transcript=${3:-} reg dir sid pid started bound worker_dir
  [ "$(record_provider "$file")" = claude ] || return 1
  worker_dir=$(jq -r '.dir // empty' "$file")
  [ -n "$worker_dir" ] || return 1
  bound=$(jq -r '.claudeSession.id // empty' "$file")
  for reg in "$sessions"/*.json; do
    [ -f "$reg" ] || continue
    dir=$(jq -r '.cwd // empty' "$reg" 2>/dev/null) || continue
    case $dir in "$worker_dir" | "$worker_dir"/*) ;; *) continue ;; esac
    sid=$(jq -r '.sessionId // empty' "$reg")
    pid=$(jq -r '.pid // empty' "$reg")
    started=$(jq -r '.startedAt // empty | floor' "$reg")
    [ -n "$sid" ] && [ -n "$pid" ] || continue
    if ! claude_worker_identity_matches "$file" "$sid" "$pid" "$started"; then
      legacy_claude_stop_matches "$file" "$sid" "$pid" "$transcript" || continue
    fi
    if [ -n "$bound" ] && [ "$sid" != "$bound" ]; then
      [ "$binding" = --allow-rebind ] || continue
      claude_binding_process_matches "$file" "$pid" || continue
    fi
    if registered_alive "$pid" "$started" "$(jq -r '.procStart // empty' "$reg")"; then
      printf '%s\n' "$reg"
    fi
  done
}

claude_stop_matches() {
  local registry="$sessions/$3.json"
  process_start_matches "$3" "$4" &&
    [ "$(live_claude_worker "$1" --allow-rebind "${5:-}")" = "$registry" ] &&
    jq -e --arg sid "$2" --arg pid "$3" '
      .sessionId == $sid and (.pid | tostring) == $pid' "$registry" >/dev/null
}

with_claude_worker_lock() {
  local root=$1 worker=$2 session_id=$3 process=$4 start=$5 transcript=$6 attempt status
  shift 6
  for attempt in 1 2 3; do
    claude_stop_matches "$worker" "$session_id" "$process" "$start" "$transcript" || return 3
    if (
      take_repository_lock "$root" 75 || exit 1
      lock_worker "$worker" || exit 75
      claude_stop_matches "$worker" "$session_id" "$process" "$start" "$transcript" || exit 3
      "$@"
    ); then
      return 0
    else
      status=$?
    fi
    [ "$status" = 75 ] || return "$status"
    if [ "$attempt" -lt 3 ]; then sleep 1; fi
  done
  return 1
}

bind_claude_worker() {
  local worker=$1 session_id=$2 process=$3 start=$4 transcript=$5 updated
  updated=$(mktemp "$worker.XXXXXX") || return 1
  if jq --arg sid "$session_id" --arg file "$transcript" --argjson pid "$process" --arg start "$start" '
    if .claudeSession.id != null and .claudeSession.id != $sid and .claudeSession.transcript != null then
      .claudeSession as $old
      | .claudePreviousSessions = ([.claudePreviousSessions[]? | select(.id != $sid and .id != $old.id)] +
        [$old | {id,transcript}])
    else . end
    | .claudeSession = {id: $sid, transcript: $file, pid: $pid, procStart: $start}
    | if .claudeDirection != null and .claudeDirection.target != $sid then del(.claudeDirection) else . end
    ' "$worker" > "$updated" && mv -f "$updated" "$worker"; then return 0; fi
  rm -f "$updated"
  return 1
}

claude_in_worker_pane() {
  local file=$1 sid=$2 pid=$3 launcher socket pane server listed pane_pid
  IFS=$'\x1f' read -r launcher socket pane server <<EOF
$(jq -r '[.launcher, .socket, .pane, .server] | map(. // "") | join("\u001f")' "$file")
EOF
  [ -n "$socket" ] && [ -n "$pane" ] || return 1
  case $launcher in
    herdr)
      listed=$(HERDR_SOCKET_PATH="$socket" herdr agent list 2>/dev/null) || return 1
      printf '%s' "$listed" | jq -e --arg sid "$sid" --arg pane "$pane" '
        [.result.agents[]? | select(.agent_session.value == $sid) | .pane_id] == [$pane]' >/dev/null ;;
    tmux)
      [ -n "$server" ] || return 1
      listed=$(tmux -S "$socket" list-panes -a -F '#{pid} #{pane_id} #{pane_pid}' 2>/dev/null) || return 1
      pane_pid=$(printf '%s\n' "$listed" | awk -v p="$server" -v id="$pane" '$1 == p && $2 == id {print $3}')
      [ -n "$pane_pid" ] && has_ancestor "$pid" "$pane_pid" ;;
    *) return 1 ;;
  esac
}

legacy_claude_stop_matches() {
  local file=$1 sid=$2 pid=$3 transcript=$4 launched age drift
  case $transcript in "$home"/projects/*/"$sid.jsonl") ;; *) return 1 ;; esac
  launched=$(jq -er 'select(.claudeLaunchId == null and .claudeSession == null and .adopted != true and
    .spawnerProvider == "codex") | .startedAt | fromdateiso8601' "$file" 2>/dev/null) || return 1
  age=$(proc_age "$pid")
  [ -n "$age" ] || return 1
  drift=$(( $(date +%s) - age - launched ))
  # The old launcher reserved the record before opening the pane and waited up to 120 seconds for readiness.
  [ "$drift" -ge -2 ] && [ "$drift" -le 120 ] && claude_in_worker_pane "$file" "$sid" "$pid" &&
    "$anderton_scripts/claude-worker.py" legacy-launch-matches "$file" "$transcript"
}

has_ancestor() {
  local p=$1
  while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null; do
    [ "$p" != "$2" ] || return 0
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
  done
  return 1
}

# The pid of the session whose id is $1, from its registration file, or nothing. A resumed session
# runs as a new process under the same id, and a crashed one's file can outlive it, so a live entry wins.
session_pid() {
  local f p first=""
  for f in "$sessions"/*.json; do
    [ -e "$f" ] || continue
    if [ "$(jq -r '.sessionId // empty' "$f" 2>/dev/null)" = "$1" ]; then
      p=$(jq -r '.pid // empty' "$f" 2>/dev/null)
      [ -n "$p" ] || continue
      if registered_alive "$p" "$(jq -r '.startedAt // empty | floor' "$f" 2>/dev/null)" "$(jq -r '.procStart // empty' "$f" 2>/dev/null)"; then
        echo "$p"
        return
      fi
      [ -n "$first" ] || first=$p
    fi
  done
  if [ -n "$first" ]; then echo "$first"; fi
}

# The project directory $1 belongs to: its repository, named by the main checkout or, for a bare
# repository or a separate git dir, by the git dir itself, so every worktree of one repository shares
# a project. Outside a repository, the directory.
project_root() {
  local common top
  if common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
    case $common in
      */.git) dirname "$common" ;;
      *) printf '%s\n' "$common" ;;
    esac
  elif top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null); then
    printf '%s\n' "$top"
  else
    (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"
  fi
}

# The project of the calling Claude Code session: the cwd its registry entry records, else this shell's.
invoking_root() {
  local pid cwd=""
  pid=$(invoking_pid)
  if [ -n "$pid" ]; then cwd=$(jq -r '.cwd // empty' "$sessions/$pid.json" 2>/dev/null || true); fi
  project_root "${cwd:-$PWD}"
}

# A fixed-length file name for project root $1: the root itself can exceed the 255-byte limit on
# one path component. The record keeps the full root.
project_key() {
  printf '%s' "$1" | git hash-object --stdin
}

# The holder file for project $1, or for named scope $2 within it.
holder_path() {
  local key=$1
  if [ -n "${2:-}" ]; then key=$(printf '%s\nscope=%s' "$1" "$2"); fi
  printf '%s/%s.json\n' "$holders" "$(project_key "$key")"
}

# True when registry entry $1 is the live process that holder record $2 names. A pid alone would
# also match a later process given the same pid, so the start times must agree; a record written by
# an earlier version has none, and then the process must have started before the claim.
is_holder() {
  if [ ! -f "$1" ] || [ ! -f "$2" ]; then return 1; fi
  jq -en --slurpfile reg "$1" --slurpfile rec "$2" '
    $reg[0] as $s | $rec[0] as $r
    | ($r.provider // "claude") == "claude" and $s.pid == $r.pid
      and (if $s.startedAt == null then true
           elif $r.startedAt != null then ($s.startedAt | floor) == ($r.startedAt | floor)
           else (($r.claimedAt // "") | fromdateiso8601? // null) as $at | $at == null or $at * 1000 >= $s.startedAt
           end)' >/dev/null 2>&1 &&
    registered_alive "$(jq -r .pid "$1")" "$(jq -r '.startedAt // empty | floor' "$1")" "$(jq -r '.procStart // empty' "$1")"
}

# The mailbox of repository $1's role, or of its scope $2's: one file per message another Anderton sent it, named
# <19-digit UTC nanoseconds>-<id>.json, so a sorted listing is oldest first. It is keyed like the role's claim file
# (holder_path), not by the file a claim is in, so a claim the machine-wide file held keeps it once claim.sh moves it.
# A message is addressed to the role, not to a session, so whoever holds the role when it is delivered receives it;
# claims and their rewrites never touch it.
mailbox_dir() {
  printf '%s/mailbox/%s\n' "$holders" "$(basename "$(holder_path "$1" "${2:-}")" .json)"
}

# The handoff file of the role whose claim file is $1: plain text its holder keeps current for whoever holds the role
# next, on any runtime, so it is keyed like the claim and kept outside any one runtime's home.
handoff_path() {
  printf '%s/%s.md\n' "${ANDERTON_HANDOFF_DIR:-$HOME/.local/state/anderton}" "$(basename "$1" .json)"
}

# handoff_line <claim file>: that path and when the file last changed.
handoff_line() {
  local f changed
  f=$(handoff_path "$1")
  changed=$(python3 -c 'import datetime, os, sys
print(datetime.datetime.fromtimestamp(os.path.getmtime(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$f" 2>/dev/null) || changed=unknown
  echo "Handoff file: $f (last changed $changed)."
}

# mailbox_head <dir>: the oldest message file in it, if any.
mailbox_head() {
  local f LC_ALL=C
  for f in "$1"/[0-9]*.json; do
    if [ -f "$f" ]; then
      printf '%s\n' "$f"
      return
    fi
  done
}

# The record of project $1's holder, or of scope $2's: its own file, else, for the project's role,
# the machine-wide file earlier versions wrote, while that holder's session belongs to this project.
# Prints the path, or nothing.
holder_record() {
  local f lpid lcwd
  f=$(holder_path "$1" "${2:-}")
  if [ -f "$f" ]; then
    printf '%s\n' "$f"
    return
  fi
  if [ -n "${2:-}" ] || [ ! -f "$legacy_holder" ]; then return 0; fi
  lpid=$(jq -r '.pid // empty' "$legacy_holder" 2>/dev/null || true)
  [ -n "$lpid" ] || return 0
  lcwd=$(jq -r '.cwd // empty' "$sessions/$lpid.json" 2>/dev/null || true)
  if [ -n "$lcwd" ] && [ "$(project_root "$lcwd")" = "$1" ]; then printf '%s\n' "$legacy_holder"; fi
}

# Every holder record in project $1: the project's role and each named scope's.
project_holders() {
  local f
  holder_record "$1"
  for f in "$holders"/*.json; do
    [ -f "$f" ] || continue
    if [ "$(jq -r 'select(.scope != null) | .root' "$f" 2>/dev/null || true)" = "$1" ]; then printf '%s\n' "$f"; fi
  done
}

# True once `claude agents` lists no session named $1, after waiting up to 5 seconds for one that is exiting.
session_gone() {
  local listed _
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if listed=$(claude agents --json 2>/dev/null) &&
      printf '%s' "$listed" | jq -e --arg n "$1" 'all(.[]; .name != $n)' >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

# Whether worker $4's tab or window stands in its server: prints present, absent, or unknown when the server's
# answer cannot be read. $1 herdr|tmux, $2 the server's socket, $3 the tab or window id, $5 the tmux server's pid.
# A restarted server reuses ids, so the tab or window must also carry the worker's name (the herdr label, the
# tmux window name) and, for tmux, belong to the same server process; an id holding anything else is absent.
place_state() {
  local out
  if [ -z "$2" ] || [ -z "$3" ]; then
    echo unknown
    return
  fi
  case $1 in
    herdr)
      if ! command -v herdr >/dev/null 2>&1; then
        echo unknown
      elif out=$(HERDR_SOCKET_PATH="$2" herdr tab get "$3" 2>&1); then
        printf '%s' "$out" | jq -r --arg n "$4" '.result.tab.label as $l
          | if $l == $n then "present" elif ($l | type) == "string" then "absent" else "unknown" end' 2>/dev/null ||
          echo unknown
      elif printf '%s' "$out" | jq -e '.error.code == "tab_not_found" or .error.code == "server_not_running"' >/dev/null 2>&1; then
        echo absent
      else
        echo unknown
      fi
      ;;
    tmux)
      if ! command -v tmux >/dev/null 2>&1; then
        echo unknown
      elif out=$(tmux -S "$2" list-windows -a -F '#{pid} #{window_id} #{window_name}' 2>&1); then
        if printf '%s\n' "$out" | awk -v p="${5:-}" -v w="$3" -v n="$4" '$2 == w && $3 == n && (p == "" || $1 == p) { f = 1 } END { exit !f }'; then
          echo present
        else
          echo absent
        fi
      else
        # A dead server leaves its socket file behind; tmux then says no server is running there.
        case $out in
          *"no server running"* | *"No such file or directory"*) echo absent ;;
          *) echo unknown ;;
        esac
      fi
      ;;
    *) echo unknown ;;
  esac
}

# Where agy record $1 (a worker or an agy Anderton's claim) stands, from one herdr snapshot of its pane. Sets:
#   agy_state: running (herdr shows agy in the recorded pane, in the worktree, as the agy session the record bound when
#     it bound one, and, for a claim, while the agy process it recorded still runs), gone (herdr says the pane is gone), elsewhere (the pane shows no agent, another one, or another
#     session) or unknown (herdr gave no answer these scripts can read);
#   agy_status: herdr's status for the pane (idle, working, blocked, done), or nothing;
#   agy_agent, agy_cwd, agy_session: what that snapshot shows in the pane, or nothing; agy_seq, agy_change: the numbers
#     herdr gave its last ended turn and its last status change, or nothing;
#   agy_why: what "elsewhere" or "gone" means here, or that a running worker's worktree was removed under it; with it,
#     agy_left: exited (no agy in the pane), replaced (the pane shows another agent or agy session) or moved (its own
#     agy session, in another directory).
# An agy whose directory is deleted is still where it was: Linux shows that directory as "<dir> (deleted)". Until a
# worker's record binds its agy session, the process spawn.sh launched is its identity.
# shellcheck disable=SC2034 # the scripts that source this file read what it sets
agy_check() {
  local socket pane dir instance apid astart launched="" out got_instance got_pane bound=yes
  agy_state=unknown agy_status="" agy_agent="" agy_cwd="" agy_session="" agy_seq="" agy_change="" agy_left="" agy_why=""
  socket=$(jq -r '.socket // empty' "$1") pane=$(jq -r '.pane // empty' "$1") dir=$(jq -r '.dir // empty' "$1")
  instance=$(jq -r '.agyInstance // empty' "$1") apid=$(jq -r '.agyPid // empty' "$1") astart=$(jq -r '.agyStart // empty' "$1")
  if [ -z "$instance$apid" ]; then
    launched=$(jq -r '.agyLaunchPid // empty' "$1")
    apid=$launched astart=$(jq -r '.agyLaunchStart // empty' "$1")
  fi
  [ -n "$socket" ] && [ -n "$pane" ] && command -v herdr >/dev/null 2>&1 || return 0
  # herdr exits non-zero, with its error on stderr, for a pane with no agent and for a missing pane.
  out=$(HERDR_SOCKET_PATH="$socket" herdr agent get "$pane" 2>&1) || true
  if printf '%s' "$out" | jq -e '.error.code == "agent_not_found"' >/dev/null 2>&1; then
    out=$(HERDR_SOCKET_PATH="$socket" herdr pane get "$pane" 2>&1) || true
    if printf '%s' "$out" | jq -e '.error.code == "pane_not_found"' >/dev/null 2>&1; then
      agy_state=gone agy_left=exited agy_why="herdr pane $pane is closed."
    elif printf '%s' "$out" | jq -e '.result.pane.pane_id' >/dev/null 2>&1; then
      agy_state=elsewhere agy_left=exited agy_why="herdr pane $pane is open, with no agy running in it."
    fi
    return 0
  fi
  # A separator that is not whitespace, so an empty field stays a field.
  IFS=$'\x1f' read -r agy_agent agy_status agy_cwd got_instance got_pane agy_seq agy_change <<EOF
$(printf '%s' "$out" | jq -r '(.result.agent // empty) | [.agent // "", .agent_status // "", .cwd // "", (.agent_session.value // "" | tostring), .pane_id // "",
  (.completion_seq // "" | tostring), (.state_change_seq // "" | tostring)] | join("\u001f")' 2>/dev/null)
EOF
  [ -n "$got_pane" ] || return 0
  agy_session=$got_instance
  # A worker's brief can have it remove the worktree it started in. A claim's checkout stays its evidence.
  if [ "${agy_cwd% (deleted)}" != "$agy_cwd" ] && jq -e 'has("worktree")' "$1" >/dev/null 2>&1; then
    agy_cwd=${agy_cwd% (deleted)} agy_why="its worktree $dir was removed while it runs."
  fi
  # A recorded agy process holds the record only while herdr shows that process, as agy, in the recorded pane. Only
  # positive evidence frees it: herdr saying the pane is gone or shows another agent, conversation, checkout or process,
  # or the process itself ended or replaced. Anything incomplete or unreadable is unknown.
  if [ -n "$apid" ]; then
    out=$(HERDR_SOCKET_PATH="$socket" herdr pane process-info --pane "$pane" 2>&1) || true
    bound=$(printf '%s' "$out" | jq -r --arg pid "$apid" '
      def listed: (.pid | type) == "number";
      if (.error.code // "") == "pane_not_found" then "gone"
      else (.result.process_info.foreground_processes // null) as $list
        | if ($list | type) != "array" or ($list | length) == 0 then "unknown"
          elif any($list[]; listed and (.pid | tostring) == $pid) then
            (if any($list[]; listed and (.pid | tostring) == $pid and .name == "agy") then "yes"
             elif any($list[]; listed and (.pid | tostring) == $pid and (.name | type) == "string" and .name != "") then "no"
             else "unknown" end)
          elif all($list[]; listed) then "no"
          else "unknown" end
      end' 2>/dev/null) || bound=unknown
    [ -n "$bound" ] || bound=unknown
    if [ "$bound" != gone ]; then
      if process_gone "$apid"; then
        bound=gone
      else
        case $(proc_start "$apid") in
          "") bound=unknown ;;
          "$astart") ;;
          *) bound=gone ;;
        esac
      fi
    fi
  fi
  # Another agy stands where the launched one did.
  if [ -n "$launched" ] && [ "$bound" = gone ]; then bound=no; fi
  if [ "$bound" = gone ]; then
    agy_state=gone agy_left=exited agy_why="its agy process has ended."
  elif [ -n "$got_pane" ] && [ "$got_pane" != "$pane" ]; then
    agy_state=unknown
  elif [ -n "$agy_agent" ] && [ "$agy_agent" != agy ]; then
    agy_state=elsewhere agy_left=replaced agy_why="herdr pane $pane now shows $agy_agent."
  elif [ -n "$instance" ] && [ -n "$got_instance" ] && [ "$got_instance" != "$instance" ]; then
    agy_state=elsewhere agy_left=replaced agy_why="herdr pane $pane now shows another agy session, $got_instance."
  elif [ -n "$agy_cwd" ] && [ "$agy_cwd" != "$dir" ] && case $agy_cwd in "$dir"/*) false ;; *) true ;; esac; then
    agy_state=elsewhere agy_left=replaced agy_why="herdr pane $pane shows an agy in $agy_cwd, not in $dir."
    if [ -n "$instance" ] && [ "$got_instance" = "$instance" ]; then
      agy_left=moved agy_why="its agy session still runs in herdr pane $pane, in $agy_cwd rather than $dir."
    fi
  elif [ "$bound" = no ]; then
    agy_state=elsewhere agy_left=replaced agy_why="herdr pane $pane now runs another agy process."
  elif [ "$agy_agent" = agy ] && [ -n "$agy_cwd" ] && { [ -z "$instance" ] || [ -n "$got_instance" ]; } && [ "$bound" = yes ]; then
    agy_state=running
  else
    agy_state=unknown
  fi
}

# The settings for an agy session that trusts folder $1: agy asks whether to trust each new folder, and extends the
# trust saved for a parent no further than home. --settings is never saved, but it replaces what settings.json says
# for each key it names, so this is the saved settings with $1 added to their trust. Prints why when it cannot.
agy_session_settings() {
  local saved="$HOME/.gemini/antigravity-cli/settings.json"
  if [ ! -e "$saved" ]; then
    jq -nc --arg dir "$1" '{trustedWorkspaces: [$dir]}'
  elif ! jq -ce --arg dir "$1" 'if type == "object" then . + {trustedWorkspaces: (((.trustedWorkspaces // []) + [$dir]) | unique)}
    else error("not an object") end' "$saved" 2>/dev/null; then
    echo "$saved is not a JSON object, so agy's own settings could not be kept for this session."
    return 1
  fi
}

# The SHA-256 of standard input, by whichever of the two common tools this system has.
sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
}

# The hook, plugin and agent configuration an agy session in worktree $1 loads: its global files and directories, and
# the same names in each of the four workspace roots agy reads, there and in each further directory named after it. agy reloads hooks mid-session, so any of these can turn
# the guard off or start an unhooked subagent while the worker runs.
agy_config_paths() {
  local g="$HOME/.gemini" root name
  for name in config/hooks.json config/hooks config/plugins config/plugins.json config/config.json config/agents hooks.json \
    antigravity-cli/hooks.json antigravity-cli/plugins antigravity-cli/plugins.json antigravity-cli/agents \
    antigravity-cli/agents.json antigravity-cli/secplugins; do
    printf '%s\n' "$g/$name"
  done
  for dir; do
    for root in .agents .agent _agents _agent; do
      for name in hooks.json plugins plugins.json agents; do printf '%s\n' "$dir/$root/$name"; done
    done
  done
}

# One line per path agy_config_paths names for worktree $1 and the directories after it: the path, a tab, and the digest of what is there now (every
# entry beneath a directory, a link's target, a file's bytes) or "absent". Of config/config.json, which also keeps agy's
# other settings, only the plugins it enables.
agy_config_state() {
  local path entry
  while IFS= read -r path; do
    # No config.json enables no plugins, as one without the key does; one jq cannot read is digested whole.
    if [ "$path" = "$HOME/.gemini/config/config.json" ]; then
      entry=null
      if [ -e "$path" ] || [ -L "$path" ]; then entry=$(jq -cS '.plugins // null' "$path" 2>/dev/null) || entry=""; fi
      if [ -n "$entry" ]; then
        printf '%s\tplugins %s\n' "$path" "$(printf '%s' "$entry" | sha256_stdin)"
        continue
      fi
    fi
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
      printf '%s\tabsent\n' "$path"
      continue
    fi
    printf '%s\t%s\n' "$path" "$(
      find "$path" -print 2>/dev/null | LC_ALL=C sort | while IFS= read -r entry; do
        if [ -L "$entry" ]; then printf 'L %s %s\n' "$entry" "$(readlink "$entry")"
        elif [ -d "$entry" ]; then printf 'D %s\n' "$entry"
        elif [ -f "$entry" ]; then printf 'F %s %s\n' "$entry" "$(sha256_stdin < "$entry" 2>/dev/null || echo unreadable)"
        else printf 'O %s\n' "$entry"; fi
      done | sha256_stdin)"
  done <<EOF
$(agy_config_paths "$@")
EOF
}

# True once worker $4's tab or window ($1 herdr|tmux, socket $2, id $3, tmux server pid $5) is absent from its
# server, waiting up to 5 seconds, and no session named $4 is listed. A worker held at a startup prompt never
# registers, so the session list alone would call it gone while its tab or window still runs.
worker_gone() { # worker_gone <launcher> <socket> <tab> <name> [server] [label]: the label defaults to the name
  local _ label="${6:-$4}"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if [ "$(place_state "$1" "$2" "$3" "$label" "${5:-}")" = absent ]; then break; fi
    sleep 0.5
  done
  [ "$(place_state "$1" "$2" "$3" "$label" "${5:-}")" = absent ] && session_gone "$4"
}

# Native identity survives display renames. A launch without an identity can only be found by its old name
# and directory, which lets its Stop hook recheck the original pane before assigning identity.
worker_record() {
  local f dir
  if [ -n "${3:-}${4:-}" ]; then
    f=$(claude_worker_identities "${3:-}" "${4:-}" "${5:-}" "$holders"/workers/*.json)
    if [ -n "$f" ]; then printf '%s\n' "${f%%$'\n'*}"; return; fi
  fi
  f="$holders/workers/$1.json"
  if [ -n "$1" ] && [ -f "$f" ]; then
    case $(record_provider "$f") in codex | agy) return 0 ;; esac
    dir=$(jq -r '.dir // empty' "$f" 2>/dev/null || true)
    case $2 in
      "$dir" | "$dir"/*)
        if [ -n "$dir" ] && jq -e '
          .adopted != true and .claudeLaunchId == null and .claudeSession == null' "$f" >/dev/null 2>&1; then
          printf '%s\n' "$f"
          return
        fi
        ;;
    esac
  fi
}

# True when that session is a worker: it reports to its spawner, not the user.
is_worker() {
  [ -n "$(worker_record "$@")" ]
}

# What in worktree $1, started at commit $2, retire.sh must keep: prints uncommitted, flagged (files git marks
# assume-unchanged or skip-worktree), unpushed (commits no remote branch has) or unreadable, or nothing. Untracked files
# count whatever status.showUntrackedFiles says, since git worktree remove deletes the ones status leaves out, and a git
# command that fails is never read as "nothing to keep".
worktree_work() {
  local out
  out=$(git -C "$1" status --porcelain --untracked-files=normal 2>/dev/null) || { echo unreadable; return; }
  if [ -n "$out" ]; then echo uncommitted; return; fi
  # Status hides edits to a file tagged assume-unchanged (lower case in ls-files -v) or skip-worktree (S), and removal
  # deletes them. Only the tags are read, never the paths, and every reader takes its whole input.
  out=$(set -o pipefail; git -C "$1" ls-files -v 2>/dev/null | cut -c1 | LC_ALL=C sort -u) || { echo unreadable; return; }
  case $out in *[abcdefghijklmnopqrstuvwxyzS]*) echo flagged; return ;; esac
  out=$(git -C "$1" rev-list -1 HEAD --not --remotes "$2" 2>/dev/null) || { echo unreadable; return; }
  if [ -n "$out" ]; then echo unpushed; fi
}

cleanup_anderton_locks() {
  if [ -n "${worker_lock:-}" ]; then rmdir -- "$worker_lock"; fi
  if [ -n "${repository_directory_lock:-}" ]; then
    rm -f -- "$repository_directory_lock/pid"
    rmdir -- "$repository_directory_lock"
  fi
}

lock_worker() {
  codex_worker_lock="$1.lock"
  if ! mkdir -- "$codex_worker_lock" 2>/dev/null; then
    echo "A worker operation already holds $codex_worker_lock." >&2
    return 1
  fi
  worker_lock=$codex_worker_lock
  trap 'cleanup_anderton_locks' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# The claim lock is flock where the system has it: the kernel releases it when the claim exits, so it
# cannot go stale, and it holds on filesystems where two concurrent mkdirs can both succeed (seen on
# a CI runner). macOS has no flock, so there it is a directory. Only the claim that made that removes
# it: deleting one whose owner looks dead races a concurrent claim that has just made a fresh one.
take_repository_lock() {
  mkdir -p "$holders" || exit 1
  repository_lock="$(holder_path "$1").lock"
  local tries=0 owner status timeout_status=${2:-1}
  if command -v flock >/dev/null 2>&1; then
    exec 9>>"$repository_lock.flock" || exit 1
    if flock -w 10 9; then return; else status=$?; fi
    if [ "$status" = 1 ]; then
      echo "Could not take $repository_lock.flock within 10 seconds: another claim in this repository is running." >&2
      exit "$timeout_status"
    fi
    exit 1
  fi
  until mkdir "$repository_lock" 2>/dev/null; do
    # Not there, so mkdir failed for another reason: retry once and let it say why.
    if [ ! -e "$repository_lock" ]; then
      mkdir "$repository_lock" && break
      exit 1
    fi
    owner=$(cat "$repository_lock/pid" 2>/dev/null || true)
    if [ -n "$owner" ] && [ -z "$(proc_age "$owner")" ]; then
      echo "$repository_lock was left by claim process $owner, which is gone. Remove it and rerun." >&2
      exit 1
    fi
    tries=$((tries + 1))
    if [ "$tries" -ge 50 ]; then
      echo "Could not take $repository_lock within 10 seconds. If no other claim is running, remove it and rerun." >&2
      if [ -n "$owner" ]; then exit "$timeout_status"; fi
      exit 1
    fi
    sleep 0.2
  done
  repository_directory_lock=$repository_lock
  trap 'cleanup_anderton_locks' EXIT
  trap 'exit 1' INT TERM HUP
  echo $$ > "$repository_lock/pid"
}

# One event about this role or one of its workers, for the host: ANDERTON_EVENT_COMMAND, when the host sets it, runs
# in the background with the event as JSON on stdin. It never delays a hook: it is detached, killed after
# ANDERTON_EVENT_TIMEOUT seconds (default 3), and its output and exit status are ignored. Unset, nothing runs.
# emit_event <claim id> <scope> <kind> [field=value ...], fields being status, milestoneKind and worker, plus
# link=<url> repeated. Nothing is sent without a claim id, for the repository's role, which has no scope, or for a
# scope that is not <id>[/<id>].
event_scope_re='^[a-z0-9][a-z0-9.:-]{0,127}(/[a-z0-9][a-z0-9.-]{0,63})?$'
event_link_re='^https://github\.com/[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}/(pull|issues)/[0-9]{1,9}$'
emit_event() {
  local claim=$1 scope=$2 kind=$3 json field cmd=${ANDERTON_EVENT_COMMAND:-} timeout=${ANDERTON_EVENT_TIMEOUT:-3}
  shift 3
  [ -n "$cmd" ] && [ -n "$claim" ] || return 0
  # Only a scope of plain ids is passed on: the host gets no text a session wrote.
  [[ $scope =~ $event_scope_re ]] || return 0
  case $timeout in '' | *[!0-9]*) timeout=3 ;; esac
  # Base 10: a leading zero would make bash read 08 as a bad octal number and the watchdog would never fire.
  timeout=$((10#$timeout))
  json=$(jq -nc --arg claim "$claim" --arg scope "$scope" --arg kind "$kind" '{claimId: $claim, scope: $scope, kind: $kind}') || return 0
  for field in "$@"; do
    case $field in
      link=*)
        [[ ${field#link=} =~ $event_link_re ]] || continue
        json=$(printf '%s' "$json" | jq -c --arg v "${field#link=}" '.links = ((.links // []) + [$v])') || return 0
        ;;
      status=* | milestoneKind=* | worker=*)
        json=$(printf '%s' "$json" | jq -c --arg k "${field%%=*}" --arg v "${field#*=}" '.[$k] = $v') || return 0 ;;
    esac
  done
  (
    # Its own process group, so the timeout ends whatever the command started too.
    set -m
    bash -c "$cmd" <<< "$json" >/dev/null 2>&1 &
    p=$!
    set +m
    # A wall-clock deadline: counting short sleeps drifts on a loaded machine.
    deadline=$((SECONDS + timeout))
    while kill -0 -- "-$p" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
      sleep 0.1
    done
    if kill -0 -- "-$p" 2>/dev/null; then
      kill -TERM -- "-$p" 2>/dev/null
      sleep 1
      kill -KILL -- "-$p" 2>/dev/null
    fi
    wait "$p" 2>/dev/null
    # The caller's descriptors, such as the repository lock on fd 9, stay with the caller: a slow command holds none.
  ) </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
  return 0
}

# The host's last event about a worker leaving its Anderton: retired, or released and no longer reporting.
emit_worker_done() {
  emit_event "$(jq -r '.spawnerClaimId // empty' "$1" 2>/dev/null)" "$(jq -r '.spawnerScope // empty' "$1" 2>/dev/null)" "done" \
    "worker=$(jq -r '.name // empty' "$1" 2>/dev/null)"
}

# A session's turn starting (working) or ending (idle), to ANDERTON_EVENT_COMMAND: as the role it holds in its
# repository, or as the worker a role started. Turn boundaries, not the watch, own these two: no watch runs mid-turn.
emit_turn() {
  local status=$1 sid=$2 cwd=$3 r w
  [ -n "${ANDERTON_EVENT_COMMAND:-}" ] && [ -n "$sid" ] || return 0
  if [ -n "$cwd" ]; then
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      if [ "$(jq -r '.sessionId // empty' "$r" 2>/dev/null)" = "$sid" ]; then
        emit_event "$(jq -r '.claimId // empty' "$r")" "$(jq -r '.scope // empty' "$r")" status "status=$status"
        return 0
      fi
    done <<EOF
$(project_holders "$(project_root "$cwd")")
EOF
  fi
  for w in "$holders"/workers/*.json; do
    [ -f "$w" ] || continue
    [ "$(jq -r '.claudeSession.id // .claudeLaunchId // empty' "$w" 2>/dev/null)" = "$sid" ] || continue
    emit_event "$(jq -r '.spawnerClaimId // empty' "$w")" "$(jq -r '.spawnerScope // empty' "$w")" status \
      "status=$status" "worker=$(jq -r '.name // empty' "$w")"
    return 0
  done
}

# A fresh id for a new claim: the host binds a claim, not a scope, so a later session claiming the same scope is not
# bound by an earlier one's approval.
new_claim_id() {
  local id
  id=$(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid 2>/dev/null) || return 1
  printf '%s\n' "$id" | tr '[:upper:]' '[:lower:]'
}

# True only when the screen herdr reads from an agy pane shows agy's input box holding nothing. The box is the last line
# that opens with ">" right below a rule, and it counts as empty only when that line is ">" alone, the same rule closes
# it, and the screen's last line is agy's "? for shortcuts" hint, which agy hides once the box holds anything: a screen
# read drops trailing spaces, so a box holding only spaces otherwise reads as empty. A draft of any length, agy's grey
# placeholder (plain text reads it as typed), a dialog in place of the box, or a screen herdr cannot read is false.
agy_box_empty() { # agy_box_empty <socket> <pane>
  local screen
  screen=$(HERDR_SOCKET_PATH="$1" herdr pane read "$2" --source visible 2>/dev/null) || return 1
  printf '%s\n' "$screen" | LC_ALL=C awk -v bar='─' '
    function rule(s) { gsub(/[ \t\r]/, "", s); if (s == "") return 0; gsub(bar, "", s); return s == "" }
    function trim(s) { sub(/[ \t\r]+$/, "", s); return s }
    { line[NR] = $0 }
    END {
      box = 0
      for (i = 2; i <= NR; i++) if (substr(line[i], 1, 1) == ">" && rule(line[i - 1])) box = i
      if (!box || box == NR) exit 1
      last = NR
      while (last > box && trim(line[last]) == "") last--
      exit (trim(line[box]) != ">" || trim(line[box - 1]) != trim(line[box + 1]) || index(line[last], "? for shortcuts") != 1)
    }'
}

# agy_type <socket> <pane> <text>: submits <text> to the agy in <pane>, read just before as holding nothing in its input
# box, so no one's unsent text is sent, cleared or added to. 3 when the box is not seen empty.
agy_type() {
  agy_box_empty "$1" "$2" || return 3
  HERDR_SOCKET_PATH="$1" herdr agent prompt "$2" "$3" >/dev/null 2>&1
}

# Where a role's inbox listeners register, each in this name plus its pid: its pid, start time and conversation, one
# per line, since a start time can hold spaces.
agy_listener_file() { # agy_listener_file <claim>
  printf '%s/%s.listener\n' "$holders" "$(basename "$1" .json)"
}
agy_listener_live() { # agy_listener_live <registration>
  local lpid="" lstart=""
  { read -r lpid; read -r lstart; } 2>/dev/null < "$1" || return 1
  [ -n "$lpid" ] && [ -n "$lstart" ] && process_start_matches "$lpid" "$lstart"
}
# How an agy Anderton starts its role's inbox listener (watch.sh --agy-listen), as words it is told.
agy_listener_start() { # agy_listener_start <claim> [<id of the notice just read>]
  printf 'run %q --agy-listen %q%s as a background task, with IsDaemon true and WaitMsBeforeAsync 500, and do not wait for it' \
    "$anderton_scripts/watch.sh" "$1" "${2:+ --ack $2}"
}

# A tool shell of an agy session (agy sets ANTIGRAVITY_CONVERSATION_ID for them; agy-anderton.sh adds the role's name)
# gets its identity from the agy process it runs under: that process is the session, so a relaunch is another one and
# /clear keeps it, and its checkout is the top of agy's working directory. In agy's terminal sandbox
# (its auto mode) the shell runs in a PID namespace whose init is agy, with herdr's socket hidden: no Anderton can run
# there, and ANDERTON_AGY_SANDBOXED says so. A Claude Code or Codex process nearer than agy keeps the shell its own.
agy_session_env() {
  local p=$$ comm start cwd dir
  if [ -n "${ANDERTON_AGY_WATCH_CLAIM:-}" ]; then
    if agy_watch_bound "$ANDERTON_AGY_WATCH_CLAIM"; then
      ANDERTON_AGY_SESSION=$(jq -r '.sessionId // empty' "$ANDERTON_AGY_WATCH_CLAIM")
      ANDERTON_AGY_PID=$(jq -r '.agyPid // empty' "$ANDERTON_AGY_WATCH_CLAIM")
      ANDERTON_AGY_DIR=$(jq -r '.dir // empty' "$ANDERTON_AGY_WATCH_CLAIM")
      HERDR_PANE_ID=$(jq -r '.pane // empty' "$ANDERTON_AGY_WATCH_CLAIM")
      HERDR_SOCKET_PATH=$(jq -r '.socket // empty' "$ANDERTON_AGY_WATCH_CLAIM")
      export ANDERTON_AGY_SESSION ANDERTON_AGY_PID ANDERTON_AGY_DIR HERDR_PANE_ID HERDR_SOCKET_PATH
      unset CLAUDE_CODE_SESSION_ID CLAUDE_PID CODEX_THREAD_ID
      return 0
    fi
    unset ANDERTON_AGY_WATCH_CLAIM
  fi
  [ -n "${ANTIGRAVITY_CONVERSATION_ID:-}${ANDERTON_AGY_NAME:-}${ANDERTON_AGY_SESSION:-}" ] || return 0
  # Only the agy process above this shell says who it is: a supplied session, pid or checkout counts for nothing.
  unset ANDERTON_AGY_SESSION ANDERTON_AGY_PID ANDERTON_AGY_DIR ANDERTON_AGY_SANDBOXED
  while [ -n "$p" ] && [ "$p" -gt 1 ]; do
    [ "$p" != "${CLAUDE_PID:-}" ] || return 0
    comm=$(ps -o comm= -p "$p" 2>/dev/null) || return 0
    comm=${comm##*/}
    case $comm in
      agy) break ;;
      claude | codex) return 0 ;;
    esac
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ') || return 0
  done
  if [ "$p" = 1 ]; then
    case $(readlink /proc/1/exe 2>/dev/null) in */agy) export ANDERTON_AGY_SANDBOXED=1 ;; esac
    return 0
  fi
  [ -n "$p" ] || return 0
  start=$(proc_start "$p")
  [ -n "$start" ] || return 0
  cwd=$(proc_cwd "$p")
  [ -n "$cwd" ] || return 0
  dir=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || dir=$(cd "$cwd" 2>/dev/null && pwd -P) || return 0
  ANDERTON_AGY_SESSION="agy-$p-$(printf '%s' "$start" | sha256_stdin | cut -c1-12)"
  ANDERTON_AGY_PID=$p ANDERTON_AGY_DIR=$dir
  export ANDERTON_AGY_SESSION ANDERTON_AGY_PID ANDERTON_AGY_DIR
  unset CLAUDE_CODE_SESSION_ID CLAUDE_PID CODEX_THREAD_ID
}
agy_session_env

# Claude Code's You Should Know notes, as this plugin tracks them: an append-only event log, $notes_log (events-lib.sh),
# that any process appends to and reads with no lock. The You Should Know store is that plugin's private format and is
# only read. It keeps its last 50 seen and 50 known (dismissed) texts and names a note's session only while that session
# shows it. notes_refresh records what changed in it, and everything else is derived from the log as it is read
# (notes_fold):
# - note-seen {t}: a text, its whitespace normalized (t is its blob's hash), entered the store's seen list. It starts an
#   occurrence, whose id is this event's, unless an occurrence of that text is still current; with dismissed, the store
#   already had it as known.
# - note-departed {t}: the text left the seen list. An open occurrence stays open; a closed one ends, so the same text
#   seen again is a new note.
# - note-dismissed {o}: the store has the text as known: dismissed in the tab that showed it.
# - note-attributed {o, s, rk, ans, role}: the session the store named for it (blob s), and the keys of its repository's
#   role (rk), the role its worker reported to (ans) and its own role (role). The first that names a repository stands.
# - note-disposition {o, d}: what an Anderton did with it (note.sh), blob d.
# - note-woken {o, role[, over]}: a watch is waking its holder for it. The first fixes the note's owner, a role. Another
#   role's takes it over only by naming the owner, which a watch does only while that role has no live holder.
# - note-delivered {o, role}: the owner's holder has the wake.
# A role is named by its claim file's key (role_key). Liveness, which can wait on Codex or herdr, is read only by
# notes_refresh, which a watch runs in the background, into $notes_claims.
notes_log="$notes_dir/events.jsonl"
notes_claims="$notes_dir/claims.json"
# How long a note whose source is not known yet waits before it goes to a fallback Anderton.
notes_grace=${ANDERTON_NOTE_GRACE:-120}
# How old, in seconds, the liveness read last may be before a refresh reads it again.
notes_liveness=${ANDERTON_NOTE_LIVENESS:-60}
# How long a wake with no delivery waits before it is sent again, and how many times at most it is sent.
notes_retry=${ANDERTON_NOTE_RETRY:-60}
notes_attempts=3

# shellcheck disable=SC2016 # jq expands these variables
notes_fold_step='def note_event:
  def text($k): (.[$k] | type) == "string";
  def text_or_null($k): (.[$k] | type) == "string" or .[$k] == null;
  text("id") and text("at") and
  if .type == "note-seen" then text("t") and text_or_null("prev")
  elif .type == "note-departed" then text("t") and text_or_null("o")
  elif .type == "note-woken" then text("o") and text("role") and text_or_null("over")
  elif .type == "note-delivered" then text("o") and text("role")
  elif .type == "note-attributed" then text("o") and text("s") and text_or_null("rk") and text_or_null("ans") and text_or_null("role")
  elif .type == "note-dismissed" or .type == "note-disposition" then text("o")
  else false end;
# p: the texts in the store'"'"'s seen list; c: each text'"'"'s current note; l: each text'"'"'s last note, ended or not; a: the id
# of a note-seen that found its text current, read from the same log as the note-seen that started it, for that note;
# o: the current notes. A scan records what it read: a note-seen names the text'"'"'s last note then (prev), a note-departed
# its current one (o). One read from a log that has moved on since changes nothing, so two scans at once, or one
# delayed, never start or end a note twice, and a delayed one'"'"'s source never lands on a later note.
def notes_step($init): reduce (events | select(note_event)) as $e ($init;
  (if $e.o == null then null else .a[$e.o] // $e.o end) as $o
  | if $e.type == "note-seen" then
    if .c[$e.t] != null then
      if ($e.prev // null) == .o[.c[$e.t]].prev then .p[$e.t] = true | .o[.c[$e.t]].in = true | .a[$e.id] = .c[$e.t] else . end
    elif ($e.prev // null) != (.l[$e.t] // null) then .
    else
      .p[$e.t] = true | .c[$e.t] = $e.id | .l[$e.t] = $e.id
      | .o[$e.id] = {id: $e.id, t: $e.t, at: $e.at, prev: ($e.prev // null), in: true, tries: 0, attempts: 0, delivered: {}, src: null, owner: null,
          closed: (if $e.dismissed == true then {kind: "dismissed", at: $e.at} else null end)}
    end
  elif $e.type == "note-departed" then
    .c[$e.t] as $c
    | if $c == null or ($o != null and $o != $c) then .
      elif .o[$c].closed != null then del(.p[$e.t], .c[$e.t], .o[$c])
      else del(.p[$e.t]) | .o[$c].in = false end
  elif $e.type == "note-dismissed" or $e.type == "note-disposition" then
    .o[$o] as $n
    | if $n == null or $n.closed != null then .
      else .o[$o].closed = {kind: (if $e.type == "note-dismissed" then "dismissed" else "recorded" end), at: $e.at}
        | if .p[$n.t] then . else del(.c[$n.t], .o[$o]) end
      end
  elif $e.type == "note-attributed" then
    .o[$o] as $n
    | if $n == null or $n.src.rk != null then .
      else .o[$o].tries += 1
        | if $n.src == null or $e.rk != null then .o[$o].src = {s: $e.s, rk: $e.rk, ans: $e.ans, role: $e.role} else . end
      end
  elif $e.type == "note-woken" then
    .o[$o] as $n
    | if $n == null then .
      elif $n.owner == null or ($n.owner != $e.role and $e.over == $n.owner) then .o[$o] += {owner: $e.role, last: $e.at, attempts: 1}
      elif $n.owner == $e.role then .o[$o] += {last: $e.at, attempts: ($n.attempts + 1)}
      else . end
  elif $e.type == "note-delivered" then
    if .o[$o] == null then . else .o[$o].delivered[$e.role] = true end
  else . end);'
# shellcheck disable=SC2016 # jq expands these variables
notes_fold='def notes_fold: $fold[0].state;
def open_notes: notes_fold | .o[] | select(.closed == null);
# A role is live when the last liveness read found it live or could not tell, and its claim file is still there; or when
# its claim file changed since that read, as a new holder'"'"'s claim does. The asking role is live.
def roles: ($claims[0].roles // {});
def present($k): any($present | split(" ")[]; . == $k);
def state($k): if $k == $me or any($changed | split(" ")[]; . == $k) then "live" elif present($k) then (roles[$k].state // "gone") else "gone" end;
def live($k): $k != null and state($k) != "gone";
# The repository roles a note with no live Anderton can go to: those found live, else, when none was, those that could
# not be told apart from live.
def repository_roles: [(roles | to_entries[] | select(.value.scope == null) | .key), (if $me_repository then $me else empty end)]
  | unique | (map(select(state(.) == "live"))) as $live | if $live == [] then map(select(state(.) == "unknown")) else $live end;
def fallback($n): if $n.src.rk != null and state($n.src.rk) == "live" then $n.src.rk else repository_roles | first end;
def attributed($n): $claims[0].answering[$n.id] // $n.src.ans // $n.src.role // $n.src.rk;
# Where an open note goes now, {to, why}: its owner, live (owner); the role its source answers to, live, with no one
# woken yet (attributed); a fallback while that role has no live holder (vacant names it); a fallback once the grace
# period has passed with no source (unknown); or, during it, no one (grace). With no liveness read yet, a note goes only
# to the asking role, and only if it is that role'"'"'s.
def route($n):
  if $claims[0].at == null then
    (if $n.owner != null then $n.owner else attributed($n) end) as $k
    | {to: (if $k != null and $k == $me then $me else null end), why: "owner"}
  elif $n.owner != null then
    if live($n.owner) then {to: $n.owner, why: "owner"} else {to: fallback($n), why: "vacant", vacant: $n.owner} end
  else attributed($n) as $a
    | if $a != null and live($a) then {to: $a, why: "attributed"}
      elif $a != null then {to: fallback($n), why: "vacant", vacant: $a}
      elif $n.src.rk == null and ($now - (($n.at | fromdate?) // 0)) < $grace then {to: null, why: "grace"}
      else {to: fallback($n), why: "unknown"} end
  end;'

# notes_state: brings the fold of the log, kept beside it (<log>.fold.json: the state, the offset it reached, and a
# checksum of the log's first bytes), up to date, folding only the events appended since, and prints that file's path.
# It is a cache of a function of the log's first bytes, which never change, so any writer's copy is right; a log whose
# first bytes differ, or that is shorter than the offset, is folded again from the start. Only whole lines are read.
notes_state() {
  local nf_cache="${notes_log%.jsonl}.fold.json" nf_size=0 nf_offset=0 nf_mark="" nf_next=0 nf_chunk nf_out nf_start=/dev/null
  if [ -f "$notes_log" ]; then nf_size=$(wc -c < "$notes_log" | tr -d ' '); fi
  if [ -f "$nf_cache" ]; then
    read -r nf_offset nf_mark <<EOF || true
$(jq -r '"\(.offset) \(.mark)"' "$nf_cache" 2>/dev/null)
EOF
    case $nf_offset in '' | *[!0-9]*) nf_offset=0 ;; esac
    if [ "$nf_offset" -gt "$nf_size" ] || [ "$nf_mark" != "$(notes_mark "$nf_offset")" ]; then nf_offset=0; fi
  fi
  if [ -f "$nf_cache" ] && [ "$nf_offset" -eq "$nf_size" ] && [ "$nf_offset" -gt 0 ]; then printf '%s\n' "$nf_cache"; return; fi
  mkdir -p "$notes_dir" || return 1
  nf_chunk=$(mktemp "$notes_dir/.chunk.XXXXXX") || return 1
  nf_out=$(mktemp "$notes_dir/.fold.XXXXXX") || { rm -f "$nf_chunk"; return 1; }
  if [ "$nf_size" -gt 0 ]; then
    nf_next=$(python3 -c 'import sys
with open(sys.argv[1], "rb") as f:
    f.seek(int(sys.argv[2]))
    data = f.read()
end = data.rfind(b"\n") + 1
with open(sys.argv[3], "wb") as out:
    out.write(data[:end])
print(int(sys.argv[2]) + end)' "$notes_log" "$nf_offset" "$nf_chunk") || { rm -f "$nf_chunk" "$nf_out"; return 1; }
  fi
  if [ "$nf_offset" -gt 0 ]; then nf_start=$nf_cache; fi
  # shellcheck disable=SC2016 # jq expands these variables
  if ! event_query "$nf_chunk" "$notes_fold_step"' ($start[0].state // {p: {}, c: {}, l: {}, a: {}, o: {}}) as $s
      | {offset: $offset, mark: $mark, state: notes_step($s)}' \
    --slurpfile start "$nf_start" --argjson offset "$nf_next" --arg mark "$(notes_mark "$nf_next")" > "$nf_out"; then
    rm -f "$nf_chunk" "$nf_out"
    return 1
  fi
  rm -f "$nf_chunk"
  if mv -f "$nf_out" "$nf_cache" 2>/dev/null; then printf '%s\n' "$nf_cache"; else printf '%s\n' "$nf_out"; fi
}
notes_mark() { head -c "$(($1 < 4096 ? $1 : 4096))" "$notes_log" 2>/dev/null | cksum | tr -s ' ' '-'; } # notes_mark <offset>

# notes_query <asking role's key, or nothing> <true when that role is a repository's> <jq program> [jq options...]: the
# program, with notes_fold (the log's state, from notes_state), open_notes and route defined; liveness comes from
# $notes_claims.
notes_query() {
  local me=$1 me_repository=$2 program=$3 liveness=$notes_claims f present="" changed="" fold
  shift 3
  fold=$(notes_state) || return 1
  [ -f "$liveness" ] || liveness=/dev/null
  for f in "$holders"/*.json; do
    [ -f "$f" ] || continue
    present="$present $(role_key "$f")"
    if [ "$liveness" != /dev/null ] && [ "$f" -nt "$liveness" ]; then changed="$changed $(role_key "$f")"; fi
  done
  jq -cn "$notes_fold_step $notes_fold $program" --slurpfile fold "$fold" --slurpfile claims "$liveness" --argjson now "$(date +%s)" \
    --argjson grace "$notes_grace" --arg me "$me" --argjson me_repository "$me_repository" \
    --arg present "$present" --arg changed "$changed" "$@"
}

notes_store_files() {
  local f
  for f in "$home"/plugins/store/cc-plugin-you-should-know_builtin-*.json; do
    if [ -f "$f" ]; then printf '%s\n' "$f"; fi
  done
}
notes_store_sum() { # a checksum of every You Should Know store file, or nothing when there is none
  local files
  files=$(notes_store_files)
  if [ -n "$files" ]; then
    # shellcheck disable=SC2046 # one store file per line
    (IFS=$'\n'; cat $(printf '%s\n' "$files")) 2>/dev/null | cksum | tr -s ' ' '-'
  fi
}
# True when there is anything to do: a store, or notes already logged.
notes_in_use() { [ -n "$(notes_store_files)" ] || [ -s "$notes_log" ]; }
# True when the log is up to date with the store and liveness is younger than notes_liveness.
notes_fresh() {
  local at
  [ "$(notes_store_sum)" = "$(cat "$notes_dir/store.sum" 2>/dev/null)" ] || return 1
  at=$(jq -r '.at // 0' "$notes_claims" 2>/dev/null) || return 1
  case $at in '' | *[!0-9]*) return 1 ;; esac
  [ "$(($(date +%s) - at))" -lt "$notes_liveness" ]
}

note_source() { # note_source <session id>: what the registry, the transcript and the role records say of that session, as JSON
  local sid=$1 f fields pid="" start="" cwd="" name="" t worker="" role="" root="" answering=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    fields=$(jq -r --arg s "$sid" 'select(.sessionId == $s)
      | [(.pid // "" | tostring), (.startedAt // "" | if type == "number" then floor | tostring else . end), .cwd // "", .name // "", .procStart // ""]
      | join("\u001f")' "$f" 2>/dev/null) || continue
    [ -n "$fields" ] || continue
    IFS=$'\x1f' read -r pid start cwd name _ <<EOF
$fields
EOF
    break
  done <<EOF
$(grep -lF "\"$sid\"" "$sessions"/*.json 2>/dev/null || true)
EOF
  if [ -z "$cwd" ]; then
    for t in "$home"/projects/*/"$sid".jsonl; do
      [ -e "$t" ] || continue
      cwd=$(head -n 50 "$t" | jq -rR 'fromjson? | .cwd? // empty | strings' 2>/dev/null | head -n 1 || true)
      break
    done
  fi
  worker=$(worker_record "$name" "$cwd" "$sid" "$pid" "$start" 2>/dev/null || true)
  role=$(jq -r --arg s "$sid" 'select(.sessionId? == $s) | input_filename' "$holders"/*.json 2>/dev/null | head -n 1 || true)
  if [ -n "$worker" ]; then root=$(jq -r '.root // empty' "$worker" 2>/dev/null || true)
  elif [ -n "$role" ]; then root=$(jq -r '.root // empty' "$role" 2>/dev/null || true); fi
  # A directory already gone names no repository: project_root would answer with the path itself.
  if [ -z "$root" ] && [ -n "$cwd" ] && [ -d "$cwd" ]; then root=$(project_root "$cwd"); fi
  if [ -n "$worker" ] && [ -n "$root" ]; then answering=$(answering_claim "$worker" "$root" 2>/dev/null || true); fi
  jq -nc --arg sid "$sid" --arg name "$name" --arg cwd "$cwd" --arg root "$root" --arg worker "$worker" --arg role "$role" \
    --arg answering "$answering" '
    def blank: if . == "" then null else . end;
    {sid: $sid, name: ($name | blank), cwd: ($cwd | blank), root: ($root | blank), role: ($role | blank), workerRecord: ($worker | blank),
     workerName: ($worker | blank | if . then sub(".*/"; "") | sub("[.]json$"; "") else null end), answering: ($answering | blank)}'
}

role_key() { if [ -n "$1" ]; then basename "$1" .json; fi; } # role_key <claim file>
role_label() { # role_label <claim file>
  local scope name
  if [ ! -f "$1" ]; then printf 'a role no one holds now (%s)' "$(role_key "$1" | cut -c1-8)"; return; fi
  scope=$(jq -r '.scope // empty' "$1" 2>/dev/null || true)
  name=$(claim_name "$1" 2>/dev/null || true)
  if [ -n "$scope" ]; then printf "project %s's Anderton" "$scope"; else printf "the repository's Anderton"; fi
  if [ -n "$name" ]; then printf ' (%s)' "$name"; fi
}

# notes_timed <output file> <command...>: starts the command in the background, in a process group of its own, its output
# in the file; notes_timed_wait gives every one started 10 seconds in all and then stops each still running, with
# whatever it waits on. Liveness and a session's Anderton can wait on a Codex daemon or herdr that never answers. Each is
# listed in $notes_dir/timed, so a refresh stopped before it could stop them has the next stop them.
notes_timed_pids=""
notes_timed() {
  local out=$1 p
  shift
  set -m
  ("$@" > "$out" 2>/dev/null) </dev/null &
  p=$!
  set +m
  notes_timed_pids="$notes_timed_pids $p"
  printf '%s %s %s\n' "$p" "$(date +%s)" "$(proc_start "$p")" >> "$notes_dir/timed" 2>/dev/null || true
}
notes_timed_wait() {
  local n=0 p running=1
  while [ -n "$running" ] && [ "$n" -lt 100 ]; do
    running=""
    for p in $notes_timed_pids; do if kill -0 "$p" 2>/dev/null; then running=1; fi; done
    if [ -n "$running" ]; then sleep 0.1; n=$((n + 1)); fi
  done
  for p in $notes_timed_pids; do kill -TERM -- "-$p" 2>/dev/null || true; done
  notes_timed_pids=""
}
notes_timed_sweep() { # stops what an earlier refresh left running past its time
  local pid at start
  [ -f "$notes_dir/timed" ] || return 0
  while read -r pid at start; do
    case $at in '' | *[!0-9]*) continue ;; esac
    if [ "$(($(date +%s) - at))" -gt 20 ] && process_start_matches "$pid" "$start"; then kill -TERM -- "-$pid" 2>/dev/null || true; fi
  done < "$notes_dir/timed" 2>/dev/null || true
}

# notes_refresh: brings the log up to date with the You Should Know store when the store has changed since the last pass
# that went through, then reads liveness for the open notes into $notes_claims. A store that is missing or not in the
# shape expected changes nothing. The log is read before the store,
# so what a refresh records only ever moves the log toward a store newer than what it read of the log; with the guards
# in notes_fold, two refreshes at once, or one delayed, change nothing twice.
notes_refresh() {
  local files sum store snapshot="" kind text sid shown t rows o s
  mkdir -p "$notes_dir" || return 1
  notes_timed_sweep
  files=$(notes_store_files)
  sum=$(notes_store_sum)
  notes_query "" false 'notes_fold' > "$notes_dir/.state.$$" || { rm -f "$notes_dir/.state.$$"; return 1; }
  # One line per text, its whitespace normalized: seen or known, the text, and for seen the session showing it and since
  # when.
  # shellcheck disable=SC2046 # one store file per line
  if [ -n "$files" ] && [ "$sum" != "$(cat "$notes_dir/store.sum" 2>/dev/null)" ] && store=$( (IFS=$'\n'; jq -r -s 'def norm: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
      if all(.[]; (.seen | type) == "array" and (.known | type) == "array") then . else error("not a store") end
      | ([.[] | try (.sessions[]? | objects | select((.view | type) == "object" and (.view.line | type) == "string" and (.id | type) == "string")
          | {key: (.view.line | norm), value: {sid: .id, shown: (.view.shownAt | if type == "number" then (. / 1000 | floor | tostring) else "" end)}})
        catch empty] | from_entries) as $view
      | ([.[] | .seen[] | strings | norm] | unique[] | ["seen", ., ($view[.].sid // ""), ($view[.].shown // "")]),
        ([.[] | .known[] | strings | norm] | unique[] | ["known", ., "", ""])
      | join("\u001f")' $(printf '%s\n' "$files")) 2>/dev/null); then
    while IFS=$'\x1f' read -r kind text sid shown; do
      [ -n "$kind" ] || continue
      t=$(event_blob_put "$notes_log" "$text") || return 1
      snapshot="$snapshot$(jq -nc --arg kind "$kind" --arg t "$t" --arg sid "$sid" --arg shown "$shown" '{kind: $kind, t: $t, sid: $sid, shown: $shown}')
"
    done <<EOF
$store
EOF
    printf '%s' "$snapshot" > "$notes_dir/.store.$$" || return 1
    # The store's checksum is kept only once all it says is in the log, so a pass that failed is run again.
    if notes_store_events "$notes_dir/.state.$$" "$notes_dir/.store.$$"; then
      printf '%s\n' "$sum" > "$notes_dir/.sum.$$" && mv -f "$notes_dir/.sum.$$" "$notes_dir/store.sum"
    fi
    rm -f "$notes_dir/.store.$$"
  fi
  rm -f "$notes_dir/.state.$$"
  # A source whose repository was not found is looked up again, three times in all.
  rows=$(notes_query "" false 'open_notes | select(.src != null and .src.rk == null and .tries < 3) | "\(.id) \(.src.s)"' -r) || rows=""
  while read -r o s; do
    [ -n "$o" ] || continue
    sid=$(event_blob_get "$notes_log" "$s" | jq -r '.sid // empty' 2>/dev/null) || continue
    if [ -n "$sid" ]; then notes_attribute "$o" "$sid" ""; fi
  done <<EOF
$rows
EOF
  notes_claims_refresh
}

# notes_store_events <log state> <store snapshot>: appends what the store says that the log, as read before it, does
# not yet: texts that entered or left its seen list, dismissals, and the session it names for an open note with none.
# The snapshot has one JSON line per text: kind seen or known, t, and for seen the session showing it (sid) and since
# when (shown), or "".
notes_store_events() {
  local type fields sid shown o
  # shellcheck disable=SC2016 # jq expands these variables
  while IFS=$'\t' read -r type fields sid shown; do
    [ -n "$type" ] || continue
    if [ "$type" = attribute ]; then
      notes_attribute "$fields" "$sid" "$shown"
      continue
    fi
    o=$(event_append "$notes_log" "$type" "$fields") || return 1
    # Attributed at once, so a reader waits on a new note's source only as long as this takes.
    if [ "$type" = note-seen ] && [ -n "$sid" ]; then notes_attribute "$o" "$sid" "$shown"; fi
  done <<EOF
$(jq -nr --slurpfile state "$1" --slurpfile store "$2" '
  $state[0] as $s | ([$store[] | select(.kind == "seen")]) as $seen | ([$store[] | select(.kind == "known") | .t]) as $known
  | ($seen[] | select($s.p[.t] | not) | (.t as $t | any($known[]; . == $t)) as $dismissed
      | ["note-seen", ({t, prev: ($s.l[.t] // null)} + (if $dismissed then {dismissed: true} else {} end) | tojson),
          (if $dismissed then "" else .sid end), .shown]),
    ($s.p | keys[] | select(. as $t | any($seen[]; .t == $t) | not) | ["note-departed", ({t: ., o: $s.c[.]} | tojson), "", ""]),
    ($s.o[] | select(.closed == null and (.t as $t | any($known[]; . == $t))) | ["note-dismissed", ({o: .id} | tojson), "", ""]),
    ($s.o[] | select(.closed == null and .src == null) | . as $n | $seen[] | select(.t == $n.t and .sid != "")
      | ["attribute", $n.id, .sid, .shown])
  | join("\t")')
EOF
}

notes_attribute() { # notes_attribute <note id> <session id> <shown, in epoch seconds, or nothing>
  local src s root rk=""
  notes_timed "$notes_dir/.source.$$" note_source "$2"
  notes_timed_wait
  src=$(jq -c --arg shown "$3" '. + {shown: (if $shown == "" then null else ($shown | tonumber) end)}' "$notes_dir/.source.$$" 2>/dev/null) || src=""
  rm -f "$notes_dir/.source.$$"
  [ -n "$src" ] || return 0
  root=$(printf '%s' "$src" | jq -r '.root // empty')
  if [ -n "$root" ]; then rk=$(role_key "$(holder_path "$root")"); fi
  s=$(event_blob_put "$notes_log" "$src") || return 1
  event_append "$notes_log" note-attributed "$(printf '%s' "$src" | jq -c --arg o "$1" --arg s "$s" --arg rk "$rk" '
    def key: if . == null then null else sub(".*/"; "") | sub("[.]json$"; "") end;
    {o: $o, s: $s, rk: (if $rk == "" then null else $rk end), ans: (.answering | key), role: (.role | key)}')" > /dev/null
}

# notes_claims_refresh: every role's liveness, and the role each open note's worker reports to now, into $notes_claims,
# while any note is open; with none open, no liveness is read. All are asked at once (notes_timed): one that cannot
# answer in time is unknown. The file's time is when liveness was read, so a claim written after that is newer.
notes_claims_refresh() {
  local f open o s src worker root dir key w
  open=$(notes_query "" false 'open_notes | "\(.id) \(.src.s // "")"' -r) || return 1
  dir=$(mktemp -d "$notes_dir/.liveness.XXXXXX") || return 1
  : > "$dir/started"
  if [ -n "$open" ]; then
    for f in "$holders"/*.json; do
      if [ -f "$f" ]; then notes_timed "$dir/state-$(role_key "$f")" claim_state "$f"; fi
    done
    # One question per worker, whatever number of notes it raised.
    while read -r o s; do
      [ -n "$s" ] || continue
      src=$(event_blob_get "$notes_log" "$s") || continue
      worker=$(printf '%s' "$src" | jq -r '.workerRecord // empty') root=$(printf '%s' "$src" | jq -r '.root // empty')
      if [ -n "$worker" ] && [ -f "$worker" ] && [ -n "$root" ]; then
        w=$(printf '%s\n%s' "$worker" "$root" | sha256_stdin | cut -c1-16)
        printf '%s\n' "$o" >> "$dir/notes-$w"
        if [ ! -e "$dir/answering-$w" ]; then notes_timed "$dir/answering-$w" answering_claim "$worker" "$root"; fi
      fi
    done <<EOF
$open
EOF
    notes_timed_wait
  fi
  for f in "$holders"/*.json; do
    [ -f "$f" ] || continue
    key=$(role_key "$f")
    jq -c --arg key "$key" --arg state "$(cat "$dir/state-$key" 2>/dev/null || true)" \
      '{key: $key, value: {state: (if $state == "" then "unknown" else $state end), scope: (.scope // null)}}' "$f" 2>/dev/null || true
  done > "$dir/roles"
  for f in "$dir"/notes-*; do
    [ -f "$f" ] || continue
    key=$(role_key "$(head -n 1 "$dir/answering-${f##*/notes-}" 2>/dev/null)")
    [ -n "$key" ] || continue
    while read -r o; do jq -nc --arg o "$o" --arg k "$key" '{key: $o, value: $k}'; done < "$f"
  done > "$dir/answering"
  jq -nc --argjson at "$(date +%s)" --slurpfile roles "$dir/roles" --slurpfile answering "$dir/answering" \
    '{at: $at, roles: ($roles | from_entries), answering: ($answering | from_entries)}' > "$dir/claims.json" &&
    touch -r "$dir/started" "$dir/claims.json" && mv -f "$dir/claims.json" "$notes_claims"
  rm -rf "$dir"
}

# notes_kick: starts notes_refresh in the background when the store changed or liveness is old, one at a time on this
# machine. One still running two minutes on is stopped, with whatever it waits on; the caller stops its own
# ($notes_refresh_pid) as it exits.
notes_refresh_pid=""
notes_kick() {
  local pid="" start="" at="" p
  notes_in_use || return 0
  notes_fresh && return 0
  { read -r pid at start < "$notes_dir/refresh.pid"; } 2>/dev/null || true
  case $at in '' | *[!0-9]*) at=0 ;; esac
  if [ -n "$pid" ] && process_start_matches "$pid" "$start"; then
    [ "$(( $(date +%s) - at ))" -ge 120 ] || return 0
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  elif [ "$(($(date +%s) - at))" -lt "$((notes_liveness < 10 ? notes_liveness : 10))" ]; then
    return 0
  fi
  mkdir -p "$notes_dir" 2>/dev/null || return 0
  set -m
  (notes_refresh) </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
  p=$!
  set +m
  # shellcheck disable=SC2034 # watch.sh stops it as it exits
  notes_refresh_pid=$p
  printf '%s %s %s\n' "$p" "$(date +%s)" "$(proc_start "$p")" > "$notes_dir/.refresh.$$" && mv -f "$notes_dir/.refresh.$$" "$notes_dir/refresh.pid"
}

# notes_wake <claim file> [<Claude transcript> <session id> [all]]: the ids of the notes that role's holder is to be
# woken for now, ten at most, and fifty sent ones' receipts looked for. Each is recorded note-woken first, and only the notes this role then owns are printed: the
# first watch to record one owns it. A note this role owns with no note-delivered is sent again notes_retry after it was
# last sent, or an hour after once it was sent notes_attempts times. For a Claude holder the wake showing in its
# transcript records the delivery instead: checked for every note sent with all, and otherwise for those due again.
notes_wake() {
  local me repository=false rows id act over claimed="" received="" markers=""
  notes_in_use || return 0
  me=$(role_key "$1")
  [ -n "$(jq -r '.scope // empty' "$1" 2>/dev/null)" ] || repository=true
  # shellcheck disable=SC2016 # jq expands these variables
  rows=$(notes_query "$me" "$repository" '
    [open_notes | . as $n | route($n) as $r | select($r.to == $me)
    | if $n.owner == $me then
        if $n.delivered[$me] then empty
        elif ($now - (($n.last | fromdate?) // 0)) >= (if $n.attempts < $most then $retry else 3600 end) then "\($n.id) retry"
        elif $all then "\($n.id) sent" else empty end
      elif $n.owner == null then "\($n.id) claim"
      else "\($n.id) takeover \($n.owner)" end]
    | (map(select(endswith(" sent"))) | .[:50][]), (map(select(endswith(" sent") | not)) | .[:10][])' -r --argjson retry "$notes_retry" --argjson most "$notes_attempts" \
    --argjson all "$(if [ "${4:-}" = all ]; then echo true; else echo false; fi)" 2>/dev/null) || return 0
  [ -n "$rows" ] || return 0
  while read -r id act _; do
    case $act in sent | retry) markers="$markers=== You Should Know note $id
" ;; esac
  done <<EOF
$rows
EOF
  if [ -n "${2:-}" ] && [ -r "$2" ] && [ -n "$markers" ]; then
    received=$(printf '%s' "$markers" | "$anderton_scripts/claude-worker.py" wakes-received "$2" "${3:-}" 2>/dev/null) || received=""
  fi
  while read -r id act over; do
    [ -n "$id" ] || continue
    if [ -n "$received" ] && printf '%s\n' "$received" | grep -qxF "=== You Should Know note $id"; then
      notes_delivered "$1" "$id" || true
      continue
    fi
    case $act in
      sent) continue ;;
      takeover) event_append "$notes_log" note-woken "$(jq -nc --arg o "$id" --arg r "$me" --arg over "$over" '{o: $o, role: $r, over: $over}')" > /dev/null || continue ;;
      *) event_append "$notes_log" note-woken "$(jq -nc --arg o "$id" --arg r "$me" '{o: $o, role: $r}')" > /dev/null || continue ;;
    esac
    claimed="$claimed $id"
  done <<EOF
$rows
EOF
  # shellcheck disable=SC2086 # one id per word
  [ -z "$claimed" ] || notes_owned "$1" $claimed
}

# notes_owned <claim file> <note id>...: those of the notes that are still open and owned by that role.
notes_owned() {
  local me
  me=$(role_key "$1")
  shift
  [ "$#" -gt 0 ] || return 0
  # shellcheck disable=SC2016 # jq expands these variables
  notes_query "$me" false '($ids | split(" ")) as $w | open_notes | select(.owner == $me) | .id | select(. as $i | any($w[]; . == $i))' \
    -r --arg ids "$*"
}

notes_delivered() { # notes_delivered <claim file> <note id>...: records that role's holder has the wake for those notes
  local me id
  me=$(role_key "$1")
  shift
  for id in "$@"; do
    event_append "$notes_log" note-delivered "$(jq -nc --arg o "$id" --arg r "$me" '{o: $o, role: $r}')" > /dev/null || return 1
  done
}
