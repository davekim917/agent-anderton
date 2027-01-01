# shellcheck shell=bash
# Sourced by the scripts beside it. Bash 3.2 and BSD userland: POSIX ps fields only.

# The same script in the version of this plugin Claude Code has installed now, when that is another one than this. A
# session keeps the versioned folder it started with, so after an update it would go on running this one. Prints nothing
# for a script outside the plugin cache, or when the version is not clear.
installed_script() {
  local dir list root registered installed newer=""
  dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 0
  [ "$0" -ef "$dir/${0##*/}" ] || return 0
  case $dir in */plugins/cache/*/*/*/skills/anderton/scripts) root=${dir%/skills/anderton/scripts} ;; *) return 0 ;; esac
  list="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json"
  while IFS= read -r registered; do
    registered=${registered%/}
    # A registered folder that is gone still counts as another version, by the folder it would be in.
    installed=$(cd "$registered" 2>/dev/null && pwd -P) ||
      installed=$(cd "${registered%/*}" 2>/dev/null && pwd -P)/${registered##*/}
    [ "${installed%/*}" = "${root%/*}" ] || continue
    if [ "$installed" = "$root" ] || { [ -n "$newer" ] && [ "$installed" != "$newer" ]; }; then return 0; fi
    newer=$installed
  done <<EOF
$(jq -r '.plugins[]?[]?.installPath // empty' "$list" 2>/dev/null)
EOF
  [ -n "$newer" ] || return 0
  newer="$newer/skills/anderton/scripts"
  if [ -f "$newer/session-lib.sh" ] && [ -r "$newer/session-lib.sh" ] &&
    [ -f "$newer/${0##*/}" ] && [ -r "$newer/${0##*/}" ] && [ -x "$newer/${0##*/}" ]; then
    printf '%s\n' "$newer/${0##*/}"
  fi
}
# Not in a subshell: a hook that sources this there has already read its input, which the installed script would miss.
if [ "$BASH_SUBSHELL" -eq 0 ]; then
  installed_now=$(installed_script)
  if [ -n "$installed_now" ]; then exec "$installed_now" "$@"; fi
fi

# Whether /proc answers for processes here. On Linux ps reads the whole process table even for one pid, which on a host
# with thousands of processes is much of what a watch costs. ANDERTON_PROCESS_TABLE=ps, for tests, asks ps instead.
proc_table() { [ "${ANDERTON_PROCESS_TABLE:-}" != ps ] && [ -r "/proc/self/stat" ]; }

# Sets proc_fields to process $1's /proc stat fields from the state on (0 its state, 1 its parent, 19 its start) and
# starts no process. False when it is gone.
proc_stat() {
  local t=""
  proc_fields=()
  { IFS= read -r -d '' t < "/proc/$1/stat"; } 2>/dev/null || true
  [ -n "$t" ] || return 1
  # The command name in field 2 can hold spaces and parentheses; field 3 follows its last ")".
  # shellcheck disable=SC2206 # one word a field
  proc_fields=(${t##*) })
}

# The parent of process $1, or nothing.
proc_parent() {
  if proc_table; then
    if proc_stat "$1"; then printf '%s\n' "${proc_fields[1]}"; fi
  else
    ps -o ppid= -p "$1" 2>/dev/null | tr -d ' '
  fi
}

# Sets now_s to the current time in epoch seconds; bash before 4.2 asks date.
clock() { printf -v now_s '%(%s)T' -1 2>/dev/null || now_s=$(date +%s); }

# Sets blocked_agents to the background sessions `claude agents` lists as blocked, a JSON array; fails when it could not
# list them. Listing starts Claude Code, so every watch of this Claude home reads one answer until it is
# ANDERTON_AGENTS_MAX_AGE seconds old, which watch.sh sets; without that variable, each call asks.
list_blocked_agents() {
  local at="" now_s listed staged cache="$holders/.blocked-agents"
  clock
  # The time, then the array, a line each: anything less than both whole is no answer.
  if { IFS= read -r at && IFS= read -r blocked_agents; } 2>/dev/null < "$cache"; then
    case $at in '' | *[!0-9]*) ;; *)
      if [ "$((now_s - at))" -ge 0 ] && [ "$((now_s - at))" -lt "${ANDERTON_AGENTS_MAX_AGE:-0}" ] &&
        printf '%s' "$blocked_agents" | jq -e 'type == "array"' >/dev/null 2>&1; then return 0; fi ;;
    esac
  fi
  # Not one pipeline: a listing that fails after printing is no answer, whether or not the caller has pipefail set.
  listed=$(claude agents --json 2>/dev/null) || return 1
  blocked_agents=$(printf '%s' "$listed" |
    jq -ec 'select(type == "array") | map(select(.kind == "background" and .state == "blocked"))' 2>/dev/null) || return 1
  if [ -n "${ANDERTON_AGENTS_MAX_AGE:-}" ] && staged=$(mktemp "$cache.XXXXXX" 2>/dev/null); then
    if ! printf '%s\n%s\n' "$now_s" "$blocked_agents" > "$staged" || ! mv -f "$staged" "$cache"; then rm -f "$staged"; fi
  fi
}

# Seconds since process $1 started, from /proc, else from POSIX `ps -o etime` ([[dd-]hh:]mm:ss); nothing when it is
# gone.
proc_age() {
  local t d=0 h=0 m s a b c
  if proc_table; then
    proc_stat "$1" && read -r t _ < /proc/uptime || return 0
    # The start is in ticks of USER_HZ, which is 100 on every architecture Claude Code runs on.
    echo $(( ${t%%.*} - proc_fields[19] / 100 ))
    return 0
  fi
  t=$(ps -o etime= -p "$1" 2>/dev/null) || true
  t=${t//[[:space:]]/}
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
  if proc_table; then
    if proc_stat "$1"; then printf '%s\n' "${proc_fields[19]:-}"; fi
    return 0
  fi
  t=$(LC_ALL=C TZ=UTC ps -o lstart= -p "$1" 2>/dev/null) || return 0
  t=${t#"${t%%[![:space:]]*}"}
  printf '%s\n' "${t%"${t##*[![:space:]]}"}"
}

process_start_matches() {
  [ -n "$2" ] || return 1
  if proc_table; then
    proc_stat "$1" && [ "${proc_fields[19]:-}" = "$2" ]
  else
    [ "$(proc_start "$1")" = "$2" ]
  fi
}

# True when pid $1 is running and is the process the session registry names: its start equals the
# entry's procStart ($3) when it has one, else started when the entry's startedAt ($2, epoch ms) says.
# A registry file outlives a crashed session, and its pid can then belong to an unrelated process.
# /restart keeps the process but writes a new startedAt, so procStart, when present, decides alone.
# ps, not kill -0: a sandboxed shell can be denied signalling a live process (EPERM).
registered_alive() {
  local age drift
  if [ -n "${3:-}" ]; then
    process_start_matches "$1" "$3"
    return
  fi
  age=$(proc_age "$1")
  [ -n "$age" ] || return 1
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

# How watch.sh's lock helper ends a watch nothing can hear, in tenths of a second: it looks every watch_poll_ds, gives
# TERM watch_grace_ds, then KILLs and waits up to watch_reap_ds.
# shellcheck disable=SC2034 # read by watch.sh
watch_poll_ds=2 watch_grace_ds=${ANDERTON_WATCH_GRACE_DS:-5} watch_reap_ds=3

home="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
sessions="$home/sessions"
holders="$home/anderton"
legacy_holder="$home/anderton.json"
anderton_scripts="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# A Codex worker's status line, which leaves out the plan's usage as worker-status.sh does for a Claude one.
# shellcheck disable=SC2034 # read by spawn.sh and codex-workers.sh
codex_worker_status='tui.status_line=["model-with-reasoning","current-dir","context-used"]'

# An agy session's tool shells get ANDERTON_AGY_SESSION from agy-anderton.sh, or else from agy_session_env below, and
# then carry neither of the other two runtimes' variables. A Codex tool shell can inherit a Claude session's variables
# from whatever started its daemon, so a Codex thread id outranks them.
invoking_provider() {
  if [ -n "${ANDERTON_AGY_SESSION:-}" ]; then printf 'agy\n'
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
  if helper=$(codex_accounts); then
    if start=$(CODEX_HOME=$from "$helper" --start-home --same-store -- "$@" </dev/null 2>/dev/null) &&
      [ -n "$start" ] && start=$(cd "$start" 2>/dev/null && pwd -P); then
      printf '%s\n' "$start"
      return 0
    fi
    echo "Warning: the Codex account helper $helper named no home for --start-home --same-store, so this starts on $from." >&2
  fi
  (cd "$from" && pwd -P)
}

# The home that last ran Codex thread $1, by the account helper: where a claim whose move was interrupted belongs.
# Fails when there is no helper, or it cannot say (no such thread, an older helper).
codex_thread_home() {
  local helper home
  helper=$(codex_accounts) || return 1
  home=$("$helper" --locate-thread "$1" </dev/null 2>/dev/null) || return 1
  (cd "$home" 2>/dev/null && pwd -P)
}

# True when process $1 is live, matches recorded start $2, and its command line runs exact watch.sh --$4 $3 with no trailing args.
watch_pid_matches_claim() {
  local pid=$1 start=$2 claim_file=$3 mode=$4 cmd=""
  case $pid in '' | *[!0-9]*) return 1 ;; esac
  [ -n "$start" ] && process_start_matches "$pid" "$start" || return 1
  cmd=$(ps -ww -o command= -p "$pid" 2>/dev/null) || return 1
  cmd=${cmd%"${cmd##*[![:space:]]}"}
  case $cmd in
    "watch.sh --$mode $claim_file" | *"/watch.sh --$mode $claim_file" | *" watch.sh --$mode $claim_file") return 0 ;;
    *) return 1 ;;
  esac
}

# Atomically removes $1.next (and its companion $1.next.gen) under $1.next.lock iff $1.next still holds token $2.
drop_watch_next_token() {
  python3 -c 'import fcntl, os, sys
named, token = sys.argv[1], sys.argv[2] + "\n"
fd = os.open(named + ".next.lock", os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
try:
    with open(named + ".next") as f:
        if f.read() == token:
            os.unlink(named + ".next")
            try:
                os.unlink(named + ".next.gen")
            except OSError:
                pass
except OSError:
    pass
finally:
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)' "$1" "$2" 2>/dev/null || true
}

# Stops the watch of claim $1, if one runs, and waits until it has let go of the job: a watch for the same thread on
# another home would otherwise leave on finding it held. Verifies recorded start time and exact claim path before
# signaling so a stale PID belonging to another role is never touched.
stop_codex_watch() {
  local watcher pid _for _parent start owner waited=0 limit=$(( ${ANDERTON_WATCH_TICK:-30} + 15 ))
  watcher="$holders/$(basename "$1" .json).watch"
  { read -r pid _for _parent start <"$watcher"; } 2>/dev/null || return 0
  watch_pid_matches_claim "$pid" "$start" "$1" codex || return 0
  kill -TERM "$pid" 2>/dev/null || return 0
  while [ "$waited" -lt "$limit" ] && kill -0 "$pid" 2>/dev/null; do
    sleep 1
    waited=$((waited + 1))
  done
  if watch_pid_matches_claim "$pid" "$start" "$1" codex; then kill -KILL "$pid" 2>/dev/null || true; fi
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

# The pids from this shell up to init, one per line.
shell_ancestors() {
  local p=$$
  while [ -n "$p" ] && [ "$p" -gt 1 ]; do
    printf '%s\n' "$p"
    p=$(proc_parent "$p") || return 0
  done
}

# Where the calling session runs: the herdr or tmux pane that hosts it. Sets mux_launcher (herdr or tmux), mux_socket,
# mux_workspace (herdr), mux_server and mux_session (tmux, when found by asking tmux), mux_pane and mux_found (how it
# was found); returns 1 with mux_why saying why when no single pane is found. Arguments, all optional: the session
# id, the provider, and a Codex thread's current name and directory.
# A Codex session's tool shells run under its app-server daemon, not its pane: they may lack the pane's variables, or
# carry those of whichever pane started the daemon, and run under that pane's shell; herdr's Codex hook runs there too,
# so the session herdr reports for a pane can be another pane's. For Codex the variables name only which herdr and
# tmux servers to ask, and the one thing that chooses a pane is the thread id Codex titles it with when spawn.sh or
# codex-anderton.sh started it. A pane that only shows the thread's name in its directory is not enough either.
# shellcheck disable=SC2034 # the scripts that source this file read what it sets
mux_context() {
  local sid=${1:-} provider=${2:-} tname=${3:-} tdir=${4:-} panes="" found socket
  mux_launcher="" mux_socket="" mux_workspace="" mux_server="" mux_session="" mux_pane="" mux_found="" mux_why="" mux_hit=""
  if [ "$provider" != codex ]; then
    if [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_WORKSPACE_ID:-}" ] && [ -n "${HERDR_SOCKET_PATH:-}" ] &&
      command -v herdr >/dev/null 2>&1; then
      mux_launcher=herdr mux_socket=$HERDR_SOCKET_PATH mux_workspace=$HERDR_WORKSPACE_ID mux_pane=${HERDR_PANE_ID:-}
      mux_found=environment
      return 0
    fi
    if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null 2>&1; then
      mux_launcher=tmux mux_socket=${TMUX%%,*} mux_server=$(printf '%s' "$TMUX" | cut -d, -f2) mux_pane=${TMUX_PANE:-}
      mux_found=environment
      return 0
    fi
  fi
  # Both multiplexers' panes are judged together, so a strong sign in one outranks a weak one in the other.
  if command -v herdr >/dev/null 2>&1; then
    socket=${HERDR_SOCKET_PATH:-}
    # With no socket named, herdr's CLI uses its default one, which herdr status names.
    [ -n "$socket" ] || socket=$(herdr status server 2>/dev/null | sed -n 's/^socket: //p' | head -n 1) || socket=""
    if [ -n "$socket" ]; then
      found=$(HERDR_SOCKET_PATH=$socket herdr pane list 2>/dev/null | jq -c --arg socket "$socket" '.result.panes[]?
        | select((.pane_id | type) == "string" and (.workspace_id | type) == "string")
        | {mux: "herdr", socket: $socket, pane: .pane_id, workspace: .workspace_id, agent: (.agent // ""),
           session: (.agent_session.value // ""), name: (.name // ""), cwd: (.foreground_cwd // .cwd // ""),
           title: (.terminal_title_stripped // .terminal_title // "")}' 2>/dev/null) || found=""
      panes=$found
    fi
  fi
  if command -v tmux >/dev/null 2>&1; then
    # The server $TMUX names, else the default one. Codex draws a spinner before its title while it works. Without -u, a
    # tmux client with neither $TMUX nor a UTF-8 locale prints "_" for each tab and for the spinner.
    local server_args=(-u)
    if [ -n "${TMUX:-}" ]; then server_args+=(-S "${TMUX%%,*}"); fi
    found=$(tmux "${server_args[@]}" list-panes -a -F '#{socket_path}	#{pid}	#{session_id}	#{pane_id}	#{pane_pid}	#{pane_current_command}	#{pane_current_path}	#{pane_title}' 2>/dev/null |
      jq -Rc 'split("\t") | select(length >= 8)
        | {mux: "tmux", socket: .[0], server: .[1], session_id: .[2], pane: .[3], shell: .[4],
           agent: (if .[5] == "codex" then "codex" else "" end), session: "", name: "", cwd: .[6], title: (.[7:] | join("\t")
             | if length > 1 and .[1:2] == " " and (.[0:1] | explode[0]) >= 10240 and (.[0:1] | explode[0]) <= 10495 then .[2:] else . end)}' 2>/dev/null) || found=""
    if [ -n "$found" ]; then panes="$panes${panes:+
}$found"; fi
  fi
  if [ -n "$panes" ] && mux_host_pane "$panes" "$sid" "$provider" "$tdir"; then
    mux_launcher=$(printf '%s' "$mux_hit" | jq -r .mux) mux_socket=$(printf '%s' "$mux_hit" | jq -r .socket)
    mux_pane=$(printf '%s' "$mux_hit" | jq -r .pane)
    if [ "$mux_launcher" = herdr ]; then
      mux_workspace=$(printf '%s' "$mux_hit" | jq -r .workspace)
    else
      mux_server=$(printf '%s' "$mux_hit" | jq -r .server) mux_session=$(printf '%s' "$mux_hit" | jq -r .session_id)
    fi
    return 0
  fi
  [ -z "$mux_why" ] || return 1
  if [ "$provider" = codex ]; then
    mux_why="no herdr or tmux pane is titled with this thread's id"
    # Said, never chosen: the pane this most likely is, by the thread's name in its directory.
    if [ -n "$panes" ] && [ -n "$tname" ] && [ -n "$tdir" ]; then
      found=$(printf '%s\n' "$panes" | jq -r --arg n "$tname" --arg d "$tdir" '
        select(.agent == "codex" and (.cwd == $d or (.cwd | startswith($d + "/")))
          and (.name == $n or (.title | ltrimstr("Action Required | ") | startswith($n + " | ")))) | .pane' | tr '\n' ' ' | sed 's/ $//')
      [ -z "$found" ] || mux_why="$mux_why; $found only shows its name, which another thread could show too"
    fi
  else
    mux_why="no herdr or tmux pane shows this session"
  fi
  return 1
}

# Sets mux_hit to the one pane of $1 (JSON lines) that hosts the calling session: for Codex the one whose title has the
# thread's whole id as an item, else the one Codex pane in the thread's directory $4 showing the id's first 29
# characters and "..."; for others herdr's session id for it, then a pane whose shell this shell runs under. The first
# test any pane passes decides: two panes passing it is ambiguous, and none is picked.
mux_host_pane() {
  local panes=$1 sid=$2 provider=$3 dir=${4:-} found="" line shell ancestors
  if [ "$provider" = codex ]; then
    [ -n "$sid" ] || return 1
    # A title's items, as Codex joins them: with " | ", and its spinner and microphone marks with a space. A pane is
    # this thread's only when exactly one item is a thread id, whole or as Codex's thread-id item shows it (cut to 29
    # characters and "...", which another thread's id can share), and that one is this thread's and the title's last
    # item, where codex-anderton.sh and claim.sh's advice put it: a thread name equal to an id comes earlier.
    found=$(printf '%s\n' "$panes" | jq -c --arg id "$sid" --arg cut "$(printf '%.29s' "$sid")..." '
      select(.agent == "codex") | . as $pane
      | (.title | gsub(" [|] "; "\t") | gsub("(^|[ \t])[●⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏](?=$|[ \t])"; "\t") | gsub(" *\t *"; "\t")
         | split("\t") | map(select(. != ""))) as $items
      | [$items[] | select(test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$") or test("^[0-9a-f-]{29}[.]{3}$"))]
      | if . == [$id] and $items[-1] == $id then $pane + {hit: "id"}
        elif . == [$cut] and $items[-1] == $cut then $pane + {hit: "cut"} else empty end' 2>/dev/null) || found=""
    line=$(printf '%s\n' "$found" | jq -c 'select(.hit == "id")')
    if [ -n "$line" ]; then
      mux_pick "$line" "the thread id in its title"
      return
    fi
    # The cut form names this thread only in the one Codex pane showing it, in the thread's directory.
    if [ "$(printf '%s\n' "$found" | grep -c .)" -gt 1 ]; then
      mux_pick "$found" "the thread id in its title"
      return
    elif [ -n "$found" ]; then
      if [ -n "$dir" ] && printf '%s' "$found" | jq -e --arg d "$dir" '.cwd == $d' >/dev/null; then
        mux_pick "$found" "the thread id in its title, in the thread's directory"
        return
      fi
      mux_why="the one pane titled with the first 29 characters of this thread's id, which another thread's id can share, is not in the thread's directory (${dir:-unknown})"
    fi
    return 1
  fi
  if [ -n "$sid" ]; then
    mux_pick "$(printf '%s\n' "$panes" | jq -c --arg s "$sid" 'select(.session == $s)')" "herdr's session id" && return 0
    [ -z "$mux_why" ] || return 1
  fi
  ancestors=$(shell_ancestors)
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ "$(printf '%s' "$line" | jq -r .mux)" = herdr ]; then
      shell=$(HERDR_SOCKET_PATH=$(printf '%s' "$line" | jq -r .socket) herdr pane process-info --pane "$(printf '%s' "$line" | jq -r .pane)" 2>/dev/null |
        jq -r '.result.process_info.shell_pid // empty' 2>/dev/null) || shell=""
    else
      shell=$(printf '%s' "$line" | jq -r .shell)
    fi
    case $shell in '' | *[!0-9]*) continue ;; esac
    if printf '%s\n' "$ancestors" | grep -qx "$shell"; then found="$found$line
"; fi
  done <<EOF
$panes
EOF
  mux_pick "$found" "its process tree"
}

# Sets mux_hit to the single pane in $1 and mux_found to how it was found ($2); with two or more, mux_why says so.
# shellcheck disable=SC2034 # mux_context's callers read mux_found
mux_pick() {
  local count
  count=$(printf '%s' "$1" | grep -c . || true)
  if [ "$count" -eq 1 ]; then
    mux_hit=$(printf '%s\n' "$1" | grep .) mux_found=$2
    return 0
  fi
  if [ "$count" -gt 1 ]; then
    mux_why="$count panes match by $2 ($(printf '%s\n' "$1" | grep . | jq -r .pane | tr '\n' ' ' | sed 's/ $//')), so which one hosts this session cannot be told"
  fi
  return 1
}

record_provider() {
  jq -er '.provider // "claude"' "$1" 2>/dev/null
}

caller_matches_claim() {
  local p codex start
  [ -f "$1" ] || return 1
  # is_holder reads a Claude claim's provider itself: this runs for each claim in the repository.
  [ "$(invoking_provider)" = claude ] || [ "$(record_provider "$1")" = "$(invoking_provider)" ] || return 1
  if [ "$(invoking_provider)" = agy ]; then
    # The role's watch reads and sweeps for it, and only where a script says it may (anderton_watch_reads).
    if [ -n "${anderton_watch_reads:-}" ] && agy_watch_bound "$1"; then return 0; fi
    # The agy process this shell runs under, verified by agy_session_env, in the claim's herdr socket and pane.
    [ -n "${ANDERTON_AGY_PID:-}" ] && [ -n "${HERDR_SOCKET_PATH:-}" ] && descends_from "$ANDERTON_AGY_PID" || return 1
    [ "$(resolve_path "$(jq -r '.socket // empty' "$1" 2>/dev/null)")" = "$(resolve_path "$HERDR_SOCKET_PATH")" ] || return 1
    start=$(proc_start "$ANDERTON_AGY_PID")
    jq -e --argjson pid "$ANDERTON_AGY_PID" --arg start "$start" --arg pane "${HERDR_PANE_ID:-}" '
      $start != "" and .pane == $pane and ((.agyPid == $pid and .agyStart == $start) or (.agyConversation // "") != "")' \
      "$1" >/dev/null 2>&1 || return 1
    # And herdr has not since shown that process gone from its pane; an answer it cannot read keeps the role.
    agy_check "$1"
    case $agy_state in gone | elsewhere) return 1 ;; esac
    jq -e --argjson pid "$ANDERTON_AGY_PID" --arg start "$start" '.agyPid == $pid and .agyStart == $start' "$1" >/dev/null 2>&1 && return 0
    # Or it is the claim's conversation, resumed in the claim's pane by a new agy process once the recorded one ended.
    [ "$agy_state" = running ] && [ "$agy_resumed" = "$ANDERTON_AGY_PID" ] && [ "$agy_resumed_start" = "$start" ]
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
  # Still the claim that watch serves, held by the agy process it was started for (a resume's process has a watch of its
  # own), and not one herdr has since shown gone from its pane.
  jq -e --arg id "${ANDERTON_AGY_WATCH_CLAIM_ID:-}" --arg holder "${ANDERTON_AGY_WATCH_HOLDER:-}" \
    '$id != "" and .claimId == $id and $holder == "\(.agyPid):\(.agyStart)"' "$1" >/dev/null 2>&1 || return 1
  agy_check "$1"
  case $agy_state in gone | elsewhere) return 1 ;; esac
}

# True when this shell runs under process $1.
descends_from() {
  local p=$$
  case ${1:-} in '' | *[!0-9]*) return 1 ;; esac
  while [ -n "$p" ] && [ "$p" -gt 1 ]; do
    [ "$p" != "$1" ] || return 0
    p=$(proc_parent "$p") || return 1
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

# "<pid><TAB><claim>" for each claim named on stdin, one a line, that names a process. is_holder can match an entry only
# with the claims that name its pid, so its callers ask it of no other.
claim_pids() {
  local record
  local -a records=()
  while IFS= read -r record; do [ -z "$record" ] || records+=("$record"); done
  jq_files -r 'select(.pid != null) | "\(.pid)\t\(input_filename)"' -- ${records[@]+"${records[@]}"}
}

# Of claim_pids's lines on stdin, the claims that name process $1.
claims_of() { awk -F '\t' -v pid="$1" '$1 == pid { print substr($0, length(pid) + 2) }'; }

caller_claim() {
  local record candidates pid
  candidates=$(project_holders "$1")
  if [ "$(invoking_provider)" = claude ]; then
    pid=$(invoking_pid)
    [ -n "$pid" ] || return 0
    candidates=$(claim_pids <<< "$candidates" | claims_of "$pid")
  fi
  while IFS= read -r record; do
    if [ -n "$record" ] && caller_matches_claim "$record"; then
      printf '%s\n' "$record"
      return
    fi
  done <<EOF
$candidates
EOF
}

# A Codex claim is live while its daemon cannot be reached (unknown) or has its thread loaded; an unloaded one, below.
claim_state() {
  local p state home sid
  case $(record_provider "$1") in
    claude)
      p=$(jq -r '.pid // empty' "$1" 2>/dev/null)
      if [ -n "$p" ] && is_holder "$sessions/$p.json" "$1"; then echo live; else echo gone; fi ;;
    codex)
      if ! state=$("$anderton_scripts/codex-worker.py" claim-state "$1" 2>/dev/null); then echo unknown; return 0; fi
      if [ "$state" != unloaded ]; then echo "$state"; return 0; fi
      # A thread no daemon has loaded holds its role while a watch serves it (a closed window, a daemon restart), while a
      # process runs it on any home, or while it last ran on another account's home; with none of these, it is gone.
      sid=$(jq -r '.sessionId // empty' "$1" 2>/dev/null)
      case $(codex_watch_state "$1"):$(codex_thread_running "$sid") in
        running:* | *:yes) echo live ;;
        gone:no)
          # A move to another account's home that stopped before handing over leaves the thread there.
          if ! codex_accounts >/dev/null 2>&1; then echo gone
          elif home=$(codex_thread_home "$sid"); then
            if [ "$home" = "$(cd "$(jq -r '.codexHome // empty' "$1")" 2>/dev/null && pwd -P)" ]; then echo gone; else echo unknown; fi
          else
            echo unknown
          fi
          ;;
        *) echo unknown ;;
      esac
      ;;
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
    # The registry's name only while it is the holder's: a pid can go to another session. Else the name it was claimed under.
    p=$(jq -r '.pid // empty' "$1" 2>/dev/null)
    if [ -n "$p" ] && is_holder "$sessions/$p.json" "$1"; then
      jq -r '.name // empty' "$sessions/$p.json" 2>/dev/null || true
    else
      jq -r '.name // empty' "$1" 2>/dev/null || true
    fi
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

# A worker whose agent runs in its provider's cloud: nothing of it but a tab is on this machine (cloud-worker.sh).
cloud_worker() {
  jq -e '.mode == "cloud"' "$1" >/dev/null 2>&1
}

uses_claude_transcript() {
  jq -e --arg owner "$2" '(.provider // "claude") == "claude" and .mode != "cloud" and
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
  local sid=$1 pid=$2 started=$3 process_start=""
  shift 3
  [ "$#" -gt 0 ] || return 0
  if [ "$#" -eq 1 ] && [ ! -f "$1" ]; then return 0; fi
  if [ -n "$pid" ]; then process_start=$(proc_start "$pid"); fi
  # shellcheck disable=SC2016 # jq expands the filter variables.
  jq_files -r --arg sid "$sid" --arg pid "$pid" --arg start "$started" --arg process "$process_start" '
    select(type == "object" and (.provider // "claude") == "claude")
    | select(($sid != "" and (.claudeLaunchId == $sid or .claudeSession.id == $sid or
        (.adopted == true and .sessionId == $sid))) or
      (.adopted == true and $pid != "" and $start != "" and
        (.pid | tostring) == $pid and ((.sessionStartedAt // "") | tostring | split(".")[0]) == $start) or
      ($process != "" and (.claudeSession.pid | tostring) == $pid and .claudeSession.procStart == $process))
    | input_filename
    ' -- "$@"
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

# The pid of the live Claude Code session this process runs under: the nearest ancestor with a registry entry. The
# process tree, unlike the environment, can't be set by the caller.
registered_ancestor() {
  local p=$$ f
  while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null; do
    f="$sessions/$p.json"
    if [ -f "$f" ] && registered_alive "$p" "$(jq -r '.startedAt // empty | floor' "$f" 2>/dev/null)" \
      "$(jq -r '.procStart // empty' "$f" 2>/dev/null)"; then
      printf '%s\n' "$p"
      return 0
    fi
    p=$(proc_parent "$p")
  done
  return 1
}

# True when Claude claim $2 names the process of registry entry $1 and that process is alive, even when the entry's start
# time no longer matches the claim (/restart keeps the process), or names its session, resumed in a new process: until
# its Stop hook rebinds the claim, the session is still the holder's.
holds_process() {
  local p
  # One jq: the watch runs this for every session and claim on every pass.
  p=$(jq -rn --slurpfile reg "$1" --slurpfile rec "$2" '
    $reg[0] as $s | $rec[0] as $r
    | if ($r.provider // "claude") != "claude" then ""
      elif ($r.sessionId // "") != "" and $r.sessionId == $s.sessionId then "session"
      elif $r.pid != null and $r.pid == $s.pid then ($r.pid | tostring)
      else "" end' 2>/dev/null) || return 1
  case $p in
    session) ! claim_pid_refuted "$2" "$(jq -r '.pid // empty' "$1" 2>/dev/null)" ;;
    '') return 1 ;;
    *) claim_process_live "$2" ;;
  esac
}

# True when pid $2 is Claude claim $1's own and the claim records a procStart that pid no longer runs: a registry entry
# there names the claim's session only because that entry outlived the claimer, whatever session id it carries.
claim_pid_refuted() {
  [ -n "$2" ] && [ "$2" = "$(jq -r '.pid // empty' "$1" 2>/dev/null)" ] &&
    [ -n "$(jq -r '.procStart // empty' "$1" 2>/dev/null)" ] && ! claim_process_live "$1"
}

# True when a live Claude Code session carries Claude claim $1's session id, as one resumed in a new process does.
claim_session_live() {
  local sid f
  sid=$(jq -r '.sessionId // empty' "$1" 2>/dev/null)
  [ -n "$sid" ] || return 1
  for f in "$sessions"/*.json; do
    [ -f "$f" ] && [ "$(jq -r '.sessionId // empty' "$f" 2>/dev/null)" = "$sid" ] || continue
    if claim_pid_refuted "$1" "$(jq -r '.pid // empty' "$f")"; then continue; fi
    if registered_alive "$(jq -r '.pid // empty' "$f")" "$(jq -r '.startedAt // empty | floor' "$f")" \
      "$(jq -r '.procStart // empty' "$f" 2>/dev/null)"; then return 0; fi
  done
  return 1
}

# The identity an answer is offered under, one token each: Claude claim $1's id, pid, registry start time and the start of
# that process. A rebind, a restart in place or a take-over changes one of them.
claim_binding() {
  local f p
  f=$(jq -r '[.claimId // "-", (.pid // "-" | tostring), (.startedAt // "-" | tostring)] | join(" ")' "$1" 2>/dev/null) || return 1
  p=$(proc_start "$(jq -r '.pid // empty' "$1" 2>/dev/null)" | tr ' ' '_')
  printf '%s %s\n' "$f" "${p:--}"
}

# True when Claude claim $1 still stands exactly as binding $2 (claim_binding's tokens) records it, read once: its id, pid
# and start time, the registry entry for that pid with that same start time, and the same running process. A restart in
# place changes the registry's start time; a rebind, the claim's; a take-over, its id and process.
claim_stands() {
  local c_pid now p
  c_pid=$(jq -r '.pid // empty' "$1" 2>/dev/null)
  [ -n "$c_pid" ] || return 1
  now=$(jq -nr --slurpfile c "$1" --slurpfile r "$sessions/$c_pid.json" '
    $c[0] as $c | $r[0] as $r
    | if ($r.startedAt | type) == "number" and ($r.startedAt | floor) == (($c.startedAt // -1) | floor)
      then [$c.claimId // "-", ($c.pid | tostring), ($c.startedAt | tostring)] | join(" ") else "" end' 2>/dev/null) || return 1
  [ -n "$now" ] || return 1
  p=$(proc_start "$c_pid" | tr ' ' '_')
  [ -n "$p" ] && [ "$now $p" = "$2" ]
}

# The registry entries of the live Claude Code sessions named $1, one path a line.
live_sessions_named() {
  local f
  for f in "$sessions"/*.json; do
    [ -f "$f" ] && [ "$(jq -r '.name // empty' "$f" 2>/dev/null)" = "$1" ] || continue
    if registered_alive "$(jq -r '.pid // empty' "$f")" "$(jq -r '.startedAt // empty | floor' "$f")" \
      "$(jq -r '.procStart // empty' "$f" 2>/dev/null)"; then printf '%s\n' "$f"; fi
  done
  return 0
}

# The claim of the Anderton that started or adopted worker record $1 in repository $2 while that Anderton's process, or
# its session resumed in a new process, is still alive, though its claim reads as gone (/restart): it still holds the
# worker until its Stop hook rebinds it.
spawner_holding() {
  local worker=$1 root=$2 main r scope c named
  main=$(holder_record "$root")
  if jq -e 'has("spawnerScope")' "$worker" >/dev/null 2>&1; then
    scope=$(jq -r '.spawnerScope // empty' "$worker")
    [ -n "$scope" ] || return 0
    r=$(holder_record "$root" "$scope")
  else
    # The claim the worker's spawner session holds, else one held under its spawner's name: a later claim of the same name
    # never stands in for the session that started it.
    r="" named=""
    while IFS= read -r c; do
      [ -n "$c" ] && [ "$c" != "$main" ] || continue
      if [ -n "$(jq -r '.spawnerSession // empty' "$worker")" ] &&
        [ "$(jq -r '.sessionId // empty' "$c" 2>/dev/null)" = "$(jq -r '.spawnerSession // empty' "$worker")" ]; then r=$c; fi
      if [ -z "$named" ] && [ "$(claim_name "$c")" = "$(jq -r '.spawner // empty' "$worker")" ]; then named=$c; fi
    done <<EOF
$(project_holders "$root")
EOF
    r=${r:-$named}
  fi
  if [ -n "$r" ] && [ "$(record_provider "$r")" = claude ] &&
    { claim_process_live "$r" || claim_session_live "$r"; }; then
    printf '%s\n' "$r"
  fi
}

# The claim that answers the permission requests of the Claude Code session whose registry entry is $1: the Anderton that
# started or adopted it, the repository's Anderton for a session no Anderton answers for, or nothing, for an Anderton's
# own session or when no live Anderton answers. The relay hook and prompt.sh both decide by it.
request_owner() {
  local reg=$1 name cwd sid pid start root records r worker named owner main held
  name=$(jq -r '.name // empty' "$reg" 2>/dev/null) && cwd=$(jq -r '.cwd // empty' "$reg" 2>/dev/null) &&
    sid=$(jq -r '.sessionId // empty' "$reg" 2>/dev/null) && pid=$(jq -r '.pid // empty' "$reg" 2>/dev/null) &&
    start=$(jq -r '.startedAt // empty | floor' "$reg" 2>/dev/null) || return 0
  [ -n "$cwd" ] && [ -n "$pid" ] || return 0
  root=$(project_root "$cwd")
  records=$(project_holders "$root")
  [ -n "$records" ] || return 0
  while IFS= read -r r; do
    if [ -n "$r" ] && { is_holder "$reg" "$r" || holds_process "$reg" "$r"; }; then return 0; fi
  done <<EOF
$records
EOF
  main=$(holder_record "$root")
  worker=$(worker_record "$name" "$cwd" "$sid" "$pid" "$start")
  named="$holders/workers/$name.json"
  case $name in '' | -* | *[!a-z0-9-]*) ;; *)
    if [ -z "$worker" ] && [ -f "$named" ] && [ "$(live_claude_worker "$named")" = "$reg" ]; then worker=$named; fi ;;
  esac
  if [ -n "$worker" ]; then
    jq -e --arg root "$root" '.root == $root' "$worker" >/dev/null 2>&1 || return 0
    # The spawner, while it restarts, comes before any claim answering_claim would fall to, a namesake's included.
    held=$(spawner_holding "$worker" "$root")
    if [ -n "$held" ]; then printf '%s\n' "$held"; return 0; fi
    owner=$(answering_claim "$worker" "$root")
  else
    owner=$main
  fi
  if [ -n "$owner" ] && [ "$(claim_state "$owner")" != gone ]; then printf '%s\n' "$owner"; fi
}

has_ancestor() {
  local p=$1
  while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null; do
    [ "$p" != "$2" ] || return 0
    p=$(proc_parent "$p")
  done
  return 1
}

# Runs jq with the arguments before "--" over those files after it that exist, in one process: on a loaded host,
# starting one per file is most of what a hook spends. jq stops at the first malformed file, which can be one the
# caller has no interest in, so then each is read alone, and one that is malformed after a valid start counts for nothing.
jq_files() {
  local result file
  local -a args=() files=()
  while [ "$1" != -- ]; do args+=("$1"); shift; done
  shift
  for file; do if [ -f "$file" ]; then files+=("$file"); fi; done
  [ "${#files[@]}" -gt 0 ] || return 0
  if result=$(jq "${args[@]}" "${files[@]}" 2>/dev/null); then
    if [ -n "$result" ]; then printf '%s\n' "$result"; fi
    return 0
  fi
  for file in "${files[@]}"; do
    if result=$(jq "${args[@]}" "$file" 2>/dev/null) && [ -n "$result" ]; then printf '%s\n' "$result"; fi
  done
}

# The registry entries whose field $1 (sessionId or name) is $2, one per line: pid, startedAt in whole milliseconds and
# procStart, joined by the unit separator, each empty when the entry lacks it.
registered_sessions() {
  # shellcheck disable=SC2016 # jq expands the filter variables.
  jq_files -r --arg field "$1" --arg value "$2" 'select($value != "" and .[$field] == $value)
    | [.pid // "", (.startedAt | if type == "number" then floor else "" end), .procStart // ""] | map(tostring) | join("\u001f")' \
    -- "$sessions"/*.json
}

# The pid of the session whose id is $1, from its registration file, or nothing. A resumed session
# runs as a new process under the same id, and a crashed one's file can outlive it, so a live entry wins.
session_pid() {
  local p started start first=""
  while IFS=$'\x1f' read -r p started start; do
    [ -n "$p" ] || continue
    if registered_alive "$p" "$started" "$start"; then
      echo "$p"
      return
    fi
    [ -n "$first" ] || first=$p
  done <<EOF
$(registered_sessions sessionId "$1")
EOF
  if [ -n "$first" ]; then echo "$first"; fi
}

# reports_to <name> <session> <provider> <scope> <claim id>: the fields of a worker record that say which Anderton it reports
# to, as JSON; without a name, the one it has stays.
reports_to() {
  jq -nc --arg name "$1" --arg sid "$2" --arg provider "$3" --arg scope "$4" --arg claim "$5" '
    (if $name == "" then {} else {spawner: $name} end)
    + {spawnerSession: $sid, spawnerProvider: $provider, spawnerScope: (if $scope == "" then null else $scope end)}
    + (if $claim == "" then {} else {spawnerClaimId: $claim} end)'
}

# Makes worker record $1 report to the Anderton whose reports_to fields $2 are, under the worker's lock; call it under the
# repository lock. False when the record could not be changed.
redirect_worker() {
  local updated="" status=1
  lock_worker "$1" 2>/dev/null || return 1
  if updated=$(mktemp "$1.XXXXXX" 2>/dev/null) && jq --argjson to "$2" '. + $to' "$1" > "$updated" 2>/dev/null &&
    [ -s "$updated" ] && mv -f "$updated" "$1" 2>/dev/null; then status=0; fi
  if [ "$status" != 0 ] && [ -n "$updated" ]; then rm -f "$updated"; fi
  rm -f -- "$worker_lock/pid"
  rmdir -- "$worker_lock"
  worker_lock=""
  return "$status"
}

# True when a live process of session $1 is in a turn, or waits on a person in the middle of one.
session_in_turn() {
  local p started start found
  # shellcheck disable=SC2016 # jq expands the filter variables.
  found=$(jq_files -r --arg sid "$1" 'select(.sessionId == $sid and (.status == "busy" or .status == "waiting"))
    | "\(.pid // "")|\(.startedAt | if type == "number" then floor else "" end)|\(.procStart // "")"' -- "$sessions"/*.json)
  while IFS='|' read -r p started start; do
    if [ -n "$p" ] && registered_alive "$p" "$started" "$start"; then return 0; fi
  done <<< "$found"
  return 1
}

# True when Claude claim $1's holder's conversation was moved into session $2, which process $3 runs, and has not been used
# where it was since; moved_at is then when. Claude Code moves a conversation into the background as a new session in a new
# process, and leaves the old one open, idle. The trace is the old transcript's (claude-worker.py continuation), so nothing
# the asking session says counts, and only one later than the claim's movesAfter does: a take-over back stands. False too
# while the holder is in a turn, and for a session whose own conversation has moved on.
continues_holder() {
  local hpid held entry="$sessions/$3.json"
  moved_at=""
  [ "$(record_provider "$1")" = claude ] && [ -n "$2" ] && [ -n "$3" ] || return 1
  [ "$(jq -r '.sessionId // empty' "$entry" 2>/dev/null)" = "$2" ] &&
    registered_alive "$3" "$(jq -r '.startedAt // empty | floor' "$entry" 2>/dev/null)" "$(jq -r '.procStart // empty' "$entry" 2>/dev/null)" || return 1
  hpid=$(jq -r '.pid // empty' "$1" 2>/dev/null) || return 1
  held=$(jq -r '.sessionId // empty' "$1" 2>/dev/null) || return 1
  if is_holder "$sessions/$hpid.json" "$1"; then
    # After /clear its process runs another session than the claim records.
    held=$(jq -r '.sessionId // empty' "$sessions/$hpid.json" 2>/dev/null) || return 1
  fi
  [ -n "$held" ] && [ "$held" != "$2" ] && ! session_in_turn "$held" || return 1
  # shellcheck disable=SC2034 # read by claim.sh
  moved_at=$("$anderton_scripts/claude-worker.py" continuation "$home" "$1" "$held" "$2" 2>/dev/null)
}

# The project directory $1 belongs to: its repository, named by the main checkout or, for a bare
# repository or a separate git dir, by the git dir itself, so every worktree of one repository shares
# a project. Outside a repository, the directory.
# option_only <text>: true when the text, trimmed, is one word that starts with "-" — an option typed where a message
# belongs.
option_only() {
  local t=$1
  t=${t#"${t%%[![:space:]]*}"}
  t=${t%"${t##*[![:space:]]}"}
  case $t in -*[[:space:]]*) return 1 ;; -*) return 0 ;; *) return 1 ;; esac
}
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
# also match a later process given the same pid, so the session or the start times must agree; a record written by
# an earlier version has neither start time, and then the process must have started before the claim. Claude Code's
# in-place update execs the process, which keeps its pid and session and writes a new startedAt: the same session in
# its registered live process is still the holder. A pid reused by another session has its own id and start time.
# A claim that records its holder's procStart is judged by that alone (claim_process_live), not the registry's startedAt,
# which an in-place update rewrites.
is_holder() {
  local claimed
  if [ ! -f "$1" ] || [ ! -f "$2" ]; then return 1; fi
  claimed=$(jq -rn --slurpfile reg "$1" --slurpfile rec "$2" '
    $reg[0] as $s | $rec[0] as $r
    | if ($r.provider // "claude") == "claude" and $s.pid == $r.pid
      and ((($r.sessionId // "") != "" and $s.sessionId == $r.sessionId)
           or (if $s.startedAt == null then true
               elif $r.startedAt != null then ($s.startedAt | floor) == ($r.startedAt | floor)
               else (($r.claimedAt // "") | fromdateiso8601? // null) as $at | $at == null or $at * 1000 >= $s.startedAt
               end)) then $r.procStart // "" else error("not the holder") end' 2>/dev/null) || return 1
  if [ -n "$claimed" ]; then
    process_start_matches "$(jq -r '.pid // empty' "$2" 2>/dev/null)" "$claimed"
  else
    registered_alive "$(jq -r .pid "$1")" "$(jq -r '.startedAt // empty | floor' "$1")" "$(jq -r '.procStart // empty' "$1")"
  fi
}

# True when the pid Claude claim $1 records runs the process that claimed: the one its procStart names, when it records
# one; any live process for a claim an earlier version wrote without it.
claim_process_live() {
  local p claimed
  claimed=$(jq -r '"\(.pid // "") \(.procStart // "")"' "$1" 2>/dev/null) || return 1
  p=${claimed%% *} claimed=${claimed#* }
  case $p in '' | *[!0-9]*) return 1 ;; esac
  if [ -n "$claimed" ]; then process_start_matches "$p" "$claimed"; else [ -n "$(proc_age "$p")" ]; fi
}

# True when Claude claim $1's holder still holds it but its registry entry has a start time the claim does not record:
# its process was exec'd or restarted in place since it claimed. claim.sh --rebind records the new one.
claim_restarted() {
  local p
  [ "$(record_provider "$1")" = claude ] || return 1
  p=$(jq -r '.pid // empty' "$1" 2>/dev/null)
  [ -n "$p" ] && is_holder "$sessions/$p.json" "$1" || return 1
  jq -en --slurpfile reg "$sessions/$p.json" --slurpfile rec "$1" '
    ($reg[0].startedAt | type) == "number" and ($reg[0].startedAt | floor) != (($rec[0].startedAt // -1) | floor)' >/dev/null 2>&1
}

# The mailbox of repository $1's role, or of its scope $2's: one file per message another Anderton sent it, named
# <19-digit UTC nanoseconds>-<id>.json, so a sorted listing is oldest first. It is keyed like the role's claim file
# (holder_path), not by the file a claim is in, so a claim the machine-wide file held keeps it once claim.sh moves it.
# A message is addressed to the role, not to a session, so whoever holds the role when it is delivered receives it;
# claims and their rewrites never touch it.
mailbox_dir() {
  printf '%s/mailbox/%s\n' "$holders" "$(basename "$(holder_path "$1" "${2:-}")" .json)"
}

# message_stamp: "<19-digit UTC nanoseconds> <random id>" for a new mailbox message, so a sorted mailbox is oldest first.
message_stamp() {
  python3 -c 'import time, uuid; print("%019d" % time.time_ns(), uuid.uuid4())'
}

# mailbox_put <root> <scope, empty for the repository's> <nanoseconds> <id> <message JSON>: writes the message into that
# role's mailbox whole, never half-written, and prints the mailbox.
mailbox_put() {
  local mailbox staged=""
  mailbox=$(mailbox_dir "$1" "$2")
  if ! mkdir -p "$mailbox" || ! staged=$(mktemp "$mailbox/.incoming.XXXXXX") || ! printf '%s\n' "$5" >"$staged" ||
    ! mv -f "$staged" "$mailbox/$3-$4.json"; then
    [ -z "$staged" ] || rm -f "$staged"
    return 1
  fi
  printf '%s\n' "$mailbox"
}

# Canonical handoff store key for claim file $1 (using root/scope for legacy machine-wide anderton.json claims).
handoff_key() {
  local base r s
  base=$(basename "$1" .json)
  if [ "$1" = "$legacy_holder" ] && [ -f "$1" ]; then
    r=$(jq -r '.root // empty' "$1" 2>/dev/null || true)
    r=${r:-${2:-}}
    s=$(jq -r '.scope // empty' "$1" 2>/dev/null || true)
    s=${s:-${3:-}}
    if [ -n "$r" ]; then
      base=$(basename "$(holder_path "$r" "$s")" .json)
    fi
  fi
  printf '%s\n' "$base"
}

# The legacy Markdown handoff file of the role whose claim file is $1; kept read-only when present.
handoff_path() {
  printf '%s/%s.md\n' "${ANDERTON_HANDOFF_DIR:-$HOME/.local/state/anderton}" "$(handoff_key "$1" "${root:-}" "")"
}

# The structured SQLite handoff DB of the role whose claim file is $1.
handoff_db_path() {
  printf '%s/%s.db\n' "${ANDERTON_HANDOFF_DIR:-$HOME/.local/state/anderton}" "$(handoff_key "$1" "${root:-}" "")"
}

# handoff_line <claim file>: DB path, active counts and last update (falls back to legacy .md if no .db exists).
handoff_line() {
  python3 -B "$anderton_scripts/handoff.py" status --db="$(handoff_db_path "$1")" --legacy-md="$(handoff_path "$1")"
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
  holder_record "$1"
  # shellcheck disable=SC2016 # jq expands the filter variables.
  jq_files -r --arg root "$1" 'select(.scope != null and .root == $root) | input_filename' -- "$holders"/*.json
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
#     agy session, in another directory);
#   agy_resumed, agy_resumed_start: for a claim whose recorded agy process has ended, the new agy process in its pane that
#     has the claim's conversation open (a resume), and its start time; otherwise nothing.
# An agy whose directory is deleted is still where it was: Linux shows that directory as "<dir> (deleted)". Until a
# worker's record binds its agy session, the process spawn.sh launched is its identity.
# shellcheck disable=SC2034 # the scripts that source this file read what it sets
agy_check() {
  local socket pane dir instance apid astart launched="" out got_instance got_pane bound=yes pane_gone="" conv home next next_start
  local next_home next_cwd next_conv agy_unresolved=""
  agy_state=unknown agy_status="" agy_agent="" agy_cwd="" agy_session="" agy_seq="" agy_change="" agy_left="" agy_why=""
  agy_resumed="" agy_resumed_start=""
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
    [ "$bound" != gone ] || pane_gone=1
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
    # A claim's conversation resumed in its pane (agy --conversation or -c) by a new agy process, once the recorded
    # process has ended, still holds the claim: the pane's one agy process, on the claim's home, holding that
    # conversation open. A conversation that cannot be read is not that one.
    # Another agy process in the pane whose identity cannot be read, or a claim that records no conversation to match it
    # against, may be that resume: the claim's state is unknown then, never gone.
    conv=$(jq -r '.agyConversation // empty' "$1") home=$(jq -r '.agyHome // empty' "$1")
    if [ "$bound" != yes ] && [ "$bound" != unknown ] && [ -z "$pane_gone" ] &&
      ! jq -e 'has("worktree")' "$1" >/dev/null 2>&1 &&
      { process_gone "$apid" || [ "$(proc_start "$apid")" != "$astart" ]; }; then
      next=$(printf '%s' "$out" | jq -r '[.result.process_info.foreground_processes[]? | select(.name == "agy" and (.pid | type) == "number")
        | .pid] | if length == 1 then .[0] | tostring else empty end' 2>/dev/null) || next=""
      if [ -n "$next" ] && [ "$next" != "$apid" ]; then
        next_start=$(proc_start "$next") next_home=$(proc_home "$next")
        # On another home it is another agy, which never resumes this one's conversation: only on the claim's home is
        # what it has open looked up.
        if [ -n "$home" ] && [ -n "$next_home" ] && [ "$next_home" != "$home" ]; then
          :
        elif [ -z "$conv" ]; then
          agy_unresolved="the agy now in its pane (pid $next) could be its resume, but the claim records no conversation to match"
        elif [ -z "$home" ] || [ -z "$next_start" ] || [ -z "$next_home" ]; then
          agy_unresolved="the agy now in its pane (pid $next) could be its resume, but its start or home, or the claim's, cannot be read"
        else
          next_conv=$(agy_conversation "$next" "$home") next_cwd=$(proc_cwd "$next")
          if [ -z "$next_conv" ] || [ -z "$next_cwd" ]; then
            agy_unresolved="the agy now in its pane (pid $next), on its home, could be its resume, but what it has open cannot be read"
          # From a directory the claim checked agy's workspace hooks in: one below it could load hooks never checked.
          elif [ "$next_conv" = "$conv" ] &&
            jq -e --arg cwd "$next_cwd" '((.agyWorkspaces // [.dir]) | index($cwd)) != null' "$1" >/dev/null 2>&1; then
            bound=yes agy_resumed=$next agy_resumed_start=$next_start
          fi
        fi
      fi
    fi
  fi
  # Another agy stands where the launched one did.
  if [ -n "$launched" ] && [ "$bound" = gone ]; then bound=no; fi
  if [ "$bound" = gone ] && [ -n "$agy_unresolved" ]; then
    agy_state=unknown agy_why="its agy process has ended; $agy_unresolved."
  elif [ "$bound" = gone ]; then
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

# The conversation ids of the lines of standard input that name a lock file in presence folder $1. Its own function, since
# bash 3.2 cannot parse a case statement inside a command substitution.
agy_lock_ids() {
  local f
  while IFS= read -r f; do
    case $f in "$1"/*.lock) f=${f#"$1"/} f=${f%.lock} ;; *) continue ;; esac
    case $f in '' | *[!A-Za-z0-9-]*) ;; *) printf '%s\n' "$f" ;; esac
  done
}

# Lists the presence-lock conversation ids open in agy process $1, running with home $2.
agy_presence_ids() {
  local dir f
  case ${1:-} in '' | *[!0-9]*) return 0 ;; esac
  [ -n "$2" ] || return 0
  dir=$(cd "$2/.gemini/antigravity-cli/presence" 2>/dev/null && pwd -P) || return 0
  if [ -d "/proc/$$/fd" ]; then
    for f in /proc/"$1"/fd/*; do readlink "$f" 2>/dev/null || true; done
  else
    { lsof -a -p "$1" -Ffn 2>/dev/null || true; } |
      awk '/^f/ { fd = ($0 ~ /^f[0-9]+$/) } /^n/ && fd { print substr($0, 2) }'
  fi | agy_lock_ids "$dir"
}

# True when agy process $1 on home $2 holds the presence lock for conversation $3.
agy_holds_conversation() {
  [ -n "$3" ] && grep -Fxq -- "$3" <<< "$(agy_presence_ids "$1" "$2")"
}

# The conversation agy process $1, running with home $2, has open: the one lock it holds in agy's presence folder, named
# by the conversation's id. Nothing when it holds none or several, or its open files cannot be read.
agy_conversation() {
  local ids
  ids=$(agy_presence_ids "$1" "$2" | sort -u)
  if [ -n "$ids" ] && [ "$(printf '%s\n' "$ids" | wc -l | tr -d ' ')" = 1 ]; then printf '%s\n' "$ids"; fi
  return 0
}

# Starts the watch of agy claim $1 beside agy, not under it: agy ends a tool's processes when its command returns, so the
# watch runs in a session of its own.
start_agy_watch() {
  python3 -c 'import subprocess, sys; subprocess.Popen(sys.argv[1:], start_new_session=True, stdin=subprocess.DEVNULL,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)' "$anderton_scripts/watch.sh" --agy "$1"
}

# Whether a watch serves Codex claim $1: running, gone, or unknown when ps or pgrep could not say. The one its .watch file
# names counts by its start (a file an earlier version wrote names none: by its command line naming this claim), and so
# does any watch whose command line names this claim, as one about to name itself again in a file removed under it.
codex_watch_state() {
  local wpid wstart status=0 found p
  { read -r wpid _ _ wstart < "${1%.json}.watch"; } 2>/dev/null || wpid=""
  case $wpid in *[!0-9]*) wpid="" ;; esac
  if [ -n "$wpid" ]; then
    if [ -n "${wstart:-}" ]; then
      if process_start_matches "$wpid" "$wstart"; then
        case $(ps -ww -o command= -p "$wpid" 2>/dev/null) in *watch.sh*) echo running; return 0 ;; esac
      fi
    else
      case $(ps -ww -o command= -p "$wpid" 2>/dev/null) in *"watch.sh --codex $1") echo running; return 0 ;; esac
    fi
  fi
  # Compared as text, not as a pattern: a claim's path may hold characters a pattern reads otherwise.
  found=$(pgrep -f 'watch\.sh --codex ' 2>/dev/null) || status=$?
  case $status in 0 | 1) ;; *) echo unknown; return 0 ;; esac
  for p in $found; do
    case $(ps -ww -o command= -p "$p" 2>/dev/null) in *"watch.sh --codex $1") echo running; return 0 ;; esac
  done
  echo gone
}

# Whether a process runs Codex thread $1 anywhere, on any account's home: yes when a codex process (argument 0, or 1
# under an interpreter, as a wrapper script runs) has "resume" then the thread's id as arguments of their own, as
# codex-anderton.sh's resume does; no; or unknown when pgrep could not say. Neither the caller nor its ancestors count,
# nor a process that merely names the id elsewhere (a path, a message).
codex_thread_running() {
  local found p status=0 ancestry=" " me
  case $1 in *[!0-9a-f-]* | '') echo unknown; return 0 ;; esac
  found=$(pgrep -f -- "$1" 2>/dev/null) || status=$?
  case $status in 0) ;; 1) echo no; return 0 ;; *) echo unknown; return 0 ;; esac
  me=$(exec sh -c 'echo "$PPID"')
  for _ in $(seq 1 64); do
    case $me in '' | *[!0-9]* | 0) break ;; esac
    ancestry="$ancestry$me "
    [ "$me" -gt 1 ] || break
    me=$(proc_parent "$me")
  done
  for p in $found; do
    case $ancestry in *" $p "*) continue ;; esac
    if { if [ -r "/proc/$p/cmdline" ]; then tr '\0' '\n' < "/proc/$p/cmdline"; else ps -ww -o command= -p "$p" 2>/dev/null | tr ' ' '\n'; fi; } |
      awk -v id="$1" '{ a[NR] = $0 } END { b = a[1]; sub(".*/", "", b); c = a[2]; sub(".*/", "", c)
        if (b != "codex" && c != "codex") exit 1
        for (i = 1; i < NR; i++) if (a[i] == "resume" && a[i + 1] == id) exit 0
        exit 1 }'; then
      echo yes
      return 0
    fi
  done
  echo no
}

# True while the watch agy claim $1's .watch file names still runs.
agy_watch_running() {
  local wpid wstart
  { read -r wpid _ _ wstart < "${1%.json}.watch"; } 2>/dev/null || return 1
  [ -n "${wstart:-}" ] && process_start_matches "$wpid" "$wstart" || return 1
  case $(ps -ww -o command= -p "$wpid" 2>/dev/null) in *watch.sh*) return 0 ;; esac
  return 1
}

# Points agy claim $1 at the agy process that resumed its conversation in its pane (agy_check's agy_resumed), judged and
# written under the repository lock, and only while the claim keeps the claim id it had when this was called. The claim
# keeps its claim id and its session id, so its probe, its mailbox and a notice staged before the resume stay its own,
# and the notice is committed once. Starts its watch: the one before left with the process.
agy_rebind() {
  local root claim
  root=$(jq -r '.root // empty' "$1" 2>/dev/null) claim=$(jq -r '.claimId // empty' "$1" 2>/dev/null)
  [ -n "$root" ] && [ -n "$claim" ] || return 1
  (
    take_repository_lock "$root"
    [ "$(jq -r '.claimId // empty' "$1" 2>/dev/null)" = "$claim" ] || exit 1
    agy_check "$1"
    [ "$agy_state" = running ] && [ -n "$agy_resumed" ] || exit 1
    updated=$(mktemp "$1.XXXXXX") || exit 1
    if ! jq --argjson pid "$agy_resumed" --arg start "$agy_resumed_start" '.agyPid = $pid | .agyStart = $start' "$1" > "$updated" ||
      ! mv -f "$updated" "$1"; then
      rm -f "$updated"
      exit 1
    fi
  ) || return 1
  start_agy_watch "$1"
}

# Records the conversation agy claim $1's holder has open, read from its lock under the repository lock, when it differs
# from the one recorded: /clear can start a new conversation in the same process, and a later resume opens that one. Only
# the holder's own turn end calls this, so what it writes is what that process has open now, never an older read.
agy_follow_conversation() {
  local root claim
  root=$(jq -r '.root // empty' "$1" 2>/dev/null) claim=$(jq -r '.claimId // empty' "$1" 2>/dev/null)
  [ -n "$root" ] && [ -n "$claim" ] || return 1
  (
    take_repository_lock "$root"
    # Still the claim, and the process, the caller was judged to hold.
    held_pid=$(jq -r '.agyPid // empty' "$1") held_start=$(jq -r '.agyStart // empty' "$1")
    [ "$(jq -r '.claimId // empty' "$1")" = "$claim" ] && [ "$held_pid" = "${ANDERTON_AGY_PID:-}" ] || exit 1
    [ -n "$held_pid" ] && [ -n "$held_start" ] && [ "$(proc_start "$held_pid")" = "$held_start" ] || exit 1
    conv=$(agy_conversation "$held_pid" "$(jq -r '.agyHome // empty' "$1")")
    [ -n "$conv" ] && [ "$conv" != "$(jq -r '.agyConversation // empty' "$1")" ] || exit 0
    updated=$(mktemp "$1.XXXXXX") || exit 1
    if ! jq --arg conv "$conv" '.agyConversation = $conv' "$1" > "$updated" || ! mv -f "$updated" "$1"; then
      rm -f "$updated"
      exit 1
    fi
  )
}

# registered_start <pid> <startedAt ms> <procStart>: "match" when pid's start, read once, is the one the registry entry
# names (procStart when it has one, else startedAt within a minute, or any start when it names neither), "differs" when
# read and not, else "unread".
registered_start() {
  local start age drift
  if [ -n "$3" ]; then
    start=$(proc_start "$1")
    if [ -z "$start" ]; then echo unread; elif [ "$start" = "$3" ]; then echo match; else echo differs; fi
    return 0
  fi
  age=$(proc_age "$1")
  if [ -z "$age" ]; then echo unread; return 0; fi
  if [ -z "$2" ]; then echo match; return 0; fi
  drift=$(( $(date +%s) - age - $2 / 1000 ))
  if [ "$drift" -ge -60 ] && [ "$drift" -le 60 ]; then echo match; else echo differs; fi
}

# role_liveness <claim>: "live", "vacant" or "unknown: <evidence>", the one judgment of whether a role has a holder, for
# every provider. Only a confirmed end is vacant. A read that fails or cannot be resolved is unknown, naming what could
# not be read, and unknown never releases, displaces or reports a role as vacant. Callers that act on it hold the
# repository lock (role_liveness_locked).
#   Claude: live while its session runs in a live registered process (its own, restarted in place, or another after
#     claude --resume); vacant once the recorded process has ended and no registry entry that could be that session
#     is left unread, or once its pid runs another session or a process that is not Claude Code's.
#   Codex: the plugin's claim-state, its "gone" vacant.
#   agy: agy_check, whose "unknown" covers an agy in the pane that could be the holder's resume.
role_liveness() {
  local p sid f reg_sid reg_pid reg_proc named doubt="" comm claimed now_start
  if [ ! -f "$1" ] || ! jq -e 'type == "object"' "$1" >/dev/null 2>&1; then
    echo "unknown: the claim $1 cannot be read"
    return 0
  fi
  case $(record_provider "$1") in
    claude)
      if [ "$(claim_state "$1")" = live ]; then echo live; return 0; fi
      p=$(jq -r '.pid // empty' "$1" 2>/dev/null) sid=$(jq -r '.sessionId // empty' "$1" 2>/dev/null)
      case $p in '' | *[!0-9]*) echo "unknown: the claim $1 names no process"; return 0 ;; esac
      [ -n "$sid" ] || { echo "unknown: the claim $1 names no session"; return 0; }
      claimed=$(jq -r '.procStart // empty' "$1" 2>/dev/null)
      for f in "$sessions"/*.json; do
        [ -e "$f" ] || continue
        named=$(basename "$f" .json)
        if ! reg_sid=$(jq -er 'if type == "object" then (.sessionId // "") else error("not an entry") end' "$f" 2>/dev/null); then
          # Claude Code names each entry by its process: one for a process that has ended registers no one.
          case $named in '' | *[!0-9]*) continue ;; esac
          if ! process_gone "$named"; then
            doubt="registry entry $f cannot be read, and its process $named still runs: if that process is not this session's, remove the file"
          fi
          continue
        fi
        [ "$reg_sid" = "$sid" ] || continue
        reg_pid=$(jq -r '.pid // empty' "$f") reg_proc=$(jq -r '.procStart // empty' "$f")
        case $reg_pid in '' | *[!0-9]*) continue ;; esac
        if process_gone "$reg_pid"; then continue; fi
        # One read of the process's start, compared with the entry: a read that fails is unknown, and only a read that
        # matches is live. One that differs is a stale entry whose pid was reused.
        # The claim's own pid is its holder only while it runs the process the claim recorded, when it recorded one.
        case $(registered_start "$reg_pid" "$(jq -r '.startedAt // empty | floor' "$f")" "$reg_proc") in
          match)
            if [ "$reg_pid" != "$p" ] || [ -z "$claimed" ] || process_start_matches "$p" "$claimed"; then echo live; return 0; fi ;;
          differs) ;;
          *) doubt="registry entry $f names this session, and its process $reg_pid runs, but that process's start cannot be read" ;;
        esac
      done
      if ! process_gone "$p" && [ -n "$claimed" ]; then
        now_start=$(proc_start "$p")
        if [ -z "$now_start" ]; then
          echo "unknown: the claim's process $p still runs, but its start cannot be read to compare with the claim's"
          return 0
        elif [ "$now_start" != "$claimed" ]; then
          if [ -n "$doubt" ]; then echo "unknown: $doubt"; else echo vacant; fi
          return 0
        fi
      fi
      if ! process_gone "$p"; then
        # Its process runs on. Registered again for its session since it claimed (a new registry start time), it was
        # restarted in place and holds the role until its next turn's end rebinds the claim. Registered as when it
        # claimed, the entry is stale (claim_state found the process is not the one registered): its pid was reused.
        # Registered for another session, or, with no entry, running something that is not Claude Code, it is not
        # the holder either.
        if reg_sid=$(jq -er '.sessionId // empty' "$sessions/$p.json" 2>/dev/null) && [ -n "$reg_sid" ]; then
          # Its own session, in an entry that failed is_holder: one naming its process's start (procStart) names another
          # process. One without procStart, which an earlier Claude Code wrote, cannot tell a restart in place from a
          # reused pid: unknown while that pid runs Claude Code, which never releases the role, and vacant otherwise.
          if [ "$reg_sid" = "$sid" ] && [ -z "$(jq -r '.procStart // empty' "$sessions/$p.json" 2>/dev/null)" ] &&
            [ "$(jq -r '.startedAt // empty | floor' "$sessions/$p.json" 2>/dev/null)" != "$(jq -r '.startedAt // empty | floor' "$1" 2>/dev/null)" ]; then
            case $(ps -o comm= -p "$p" 2>/dev/null) in
              *claude*) echo "unknown: the claim's process $p runs Claude Code under this session, but its registry entry ($sessions/$p.json) records no procStart, so a restart in place cannot be told from a reused pid" ;;
              *) echo vacant ;;
            esac
          elif [ -n "$doubt" ]; then
            echo "unknown: $doubt"
          else
            echo vacant
          fi
          return 0
        fi
        comm=$(ps -o comm= -p "$p" 2>/dev/null) || comm=""
        case $comm in
          '') echo "unknown: the claim's process $p still runs, with no registry entry, and what it runs cannot be read" ;;
          *claude*) echo "unknown: the claim's process $p still runs Claude Code, with no registry entry ($sessions/$p.json)" ;;
          *) if [ -n "$doubt" ]; then echo "unknown: $doubt"; else echo vacant; fi ;;
        esac
        return 0
      fi
      if [ -n "$doubt" ]; then echo "unknown: $doubt"; else echo vacant; fi
      ;;
    agy)
      agy_check "$1"
      case $agy_state in
        running) echo live ;;
        gone | elsewhere) echo vacant ;;
        *) echo "unknown: ${agy_why:-herdr could not say what runs in its pane}" ;;
      esac
      ;;
    *)
      f=$(claim_state "$1")
      case $f in live) echo live ;; gone) echo vacant ;; *) echo "unknown: the plugin's claim-state answered '$f' for $1" ;; esac
      ;;
  esac
}

# role_liveness_locked <claim>: role_liveness under its repository's lock, or unknown when the lock cannot be had.
role_liveness_locked() {
  local root out
  root=$(jq -r '.root // empty' "$1" 2>/dev/null)
  [ -n "$root" ] || { echo unknown; return 0; }
  out=$( (take_repository_lock "$root" && role_liveness "$1") 2>/dev/null) || out=""
  case $out in live | vacant | "unknown: "*) echo "$out" ;; *) echo "unknown: the repository lock of $root could not be taken" ;; esac
}

# role_release_command <claim>: the release.sh command that retires it, naming a project's role by --project and the
# repository's by --repository, so a project named "repository" is never taken for it.
role_release_command() {
  local scope
  scope=$(jq -r '.scope // empty' "$1" 2>/dev/null)
  if [ -n "$scope" ]; then
    printf "%q --root %q --project %q '<reason>'\n" "$anderton_scripts/release.sh" "$(jq -r '.root' "$1")" "$scope"
  else
    printf "%q --root %q --repository '<reason>'\n" "$anderton_scripts/release.sh" "$(jq -r '.root' "$1")"
  fi
}

# vacant_role_line <claim>: "<role> has no live holder; re-claim with <command>", on one line, with how to resume an agy
# holder's conversation when the claim names one.
vacant_role_line() {
  local scope root role command
  scope=$(jq -r '.scope // empty' "$1" 2>/dev/null)
  root=$(jq -r '.root // empty' "$1" 2>/dev/null)
  if [ -n "$scope" ]; then role="Anderton role for project $scope in $root"; else role="Anderton role for repository $root"; fi
  printf -v command '%q%s' "$anderton_scripts/claim.sh" "${scope:+ --project $(printf '%q' "$scope")}"
  printf '%s has no live holder; re-claim with %s, from a session in %s' "$role" "$command" "$root"
  if [ "$(record_provider "$1")" = agy ] && [ -n "$(jq -r '.agyConversation // empty' "$1")" ]; then
    printf ', or resume its agy conversation in herdr pane %s with agy --dangerously-skip-permissions --conversation=%s' \
      "$(jq -r '.pane // empty' "$1")" "$(jq -r '.agyConversation' "$1")"
  fi
  printf '\n'
}

# True when Claude claim $1's live holder sits idle with no watch running or starting: nothing sent to it, and nothing
# its probe or workers have to say, reaches it before its next turn. A busy one starts a watch as its turn ends.
unwatched_role() {
  local p wpid wfor wstart
  [ "$(record_provider "$1")" = claude ] && [ "$(role_liveness "$1")" = live ] || return 1
  p=$(jq -r '.pid // empty' "$1" 2>/dev/null)
  # Resumed as another process, whose watch has not yet brought the claim up to date.
  is_holder "$sessions/$p.json" "$1" || p=$(session_pid "$(jq -r '.sessionId // empty' "$1" 2>/dev/null)")
  [ -n "$p" ] && [ "$(jq -r '.status // empty' "$sessions/$p.json" 2>/dev/null)" = idle ] || return 1
  if { read -r wpid wfor _ wstart < "${1%.json}.watch"; } 2>/dev/null; then
    # An earlier version's watch names no start, so whether it still runs cannot be told.
    [ -n "$wstart" ] || return 1
    ! process_start_matches "$wpid" "$wstart" || [ "$wfor" != "$p" ] || return 1
  fi
  # A watch names itself here before it has the role's lock.
  { read -r wpid wstart < "${1%.json}.watch.next"; } 2>/dev/null || return 0
  ! process_start_matches "$wpid" "$wstart"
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

# What the last RESULT: of worker $1 leaves open, one item a line, or that it does not say; nothing when it says none, when
# there is no RESULT:, or for agy, which keeps no transcript to read. Fails when the conversation cannot be read. Items
# are whole, so two are never taken for one: open_item_lines shortens them to show.
open_item_lines() { sed 's/^\(.\{200\}\).*/\1/; s/^/'"$1"'- /'; } # open_item_lines <indent>
worker_open_items() {
  local result
  if cloud_worker "$1"; then "$anderton_scripts/cloud-worker.sh" open-items "$1" 2>/dev/null; return; fi
  case $(record_provider "$1") in
    claude) result=$("$anderton_scripts/claude-worker.py" finished-state "$1" --home "$home" 2>/dev/null) || return 1
      result=$(printf '%s' "$result" | jq -c .open) ;;
    codex) result=$("$anderton_scripts/codex-worker.py" last-result "$1" 2>/dev/null) || return 1
      result=$(printf '%s' "$result" | "$anderton_scripts/claude-worker.py" open-items) ;;
    agy) return 0 ;;
    *) return 1 ;;
  esac || return 1
  printf '%s' "$result" | jq -r 'if . == null then empty elif .items == null then "its last RESULT: has no Open: line" else .items[] end'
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
  if [ -n "${worker_lock:-}" ]; then
    rm -f -- "$worker_lock/pid"
    rmdir -- "$worker_lock"
  fi
  if [ -n "${repository_directory_lock:-}" ]; then
    rm -f -- "$repository_directory_lock/pid"
    rmdir -- "$repository_directory_lock"
  fi
}

# A process killed outright leaves its lock behind. Like take_repository_lock's directory, a dead holder's is named, never
# removed: that would race a process that has just taken it.
lock_worker() {
  local owner="" start="" now
  codex_worker_lock="$1.lock"
  if ! mkdir -- "$codex_worker_lock" 2>/dev/null; then
    { read -r owner start < "$codex_worker_lock/pid"; } 2>/dev/null || true
    if [ -z "$owner" ]; then
      echo "A worker operation already holds $codex_worker_lock. If none is running, remove it and rerun." >&2
    # kill, not ps: a ps that fails shows no process either.
    elif now=$(proc_start "$owner"); case $(LC_ALL=C /bin/kill -0 "$owner" 2>&1) in *"No such process"*) true ;; *) false ;; esac || { [ -n "$start" ] && [ -n "$now" ] && [ "$now" != "$start" ]; }; then
      echo "$codex_worker_lock was left by process $owner, which is gone. Remove it and rerun." >&2
    else
      echo "A worker operation may still hold $codex_worker_lock (process $owner). Rerun once it ends." >&2
    fi
    return 1
  fi
  worker_lock=$codex_worker_lock
  trap 'cleanup_anderton_locks' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  echo "$$ $(proc_start $$)" > "$worker_lock/pid"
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
  # The cleanup is armed before the directory can exist, and removes it only once this process has made it. A signal to
  # this shell only sets a flag, acted on once the directory is recorded; mkdir itself runs ignoring INT, TERM and HUP,
  # so a signal to the whole group can't end it between making the directory and reporting that it did.
  anderton_lock_signal=""
  repository_directory_lock=""
  trap 'cleanup_anderton_locks' EXIT
  trap 'anderton_lock_signal=1' INT TERM HUP
  until (trap '' INT TERM HUP; exec mkdir "$repository_lock") 2>/dev/null; do
    [ -z "$anderton_lock_signal" ] || exit 1
    # Not there, so mkdir failed for another reason: retry once and let it say why unless another contender created it.
    if [ ! -e "$repository_lock" ]; then
      (trap '' INT TERM HUP; exec mkdir "$repository_lock") 2>/dev/null && break
      if [ ! -e "$repository_lock" ]; then
        (trap '' INT TERM HUP; exec mkdir "$repository_lock") && break
        [ -e "$repository_lock" ] || exit 1
      fi
    fi
    owner=$(cat "$repository_lock/pid" 2>/dev/null || true)
    if [ -n "$owner" ] && [ -z "$(proc_age "$owner")" ] && [ "$(cat "$repository_lock/pid" 2>/dev/null || true)" = "$owner" ]; then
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
  trap 'exit 1' INT TERM HUP
  [ -z "$anderton_lock_signal" ] || exit 1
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
    [ "$(jq -r '.claudeSession.id // .claudeLaunchId // .sessionId // empty' "$w" 2>/dev/null)" = "$sid" ] || continue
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
# that opens with ">" right below a rule, and it counts as empty only when that line is ">" alone, the closing rule
# matches the upper rule (either identically or carrying agy's inline "ctx <N>%" indicator framed by dashes of the same
# width), and the screen's last line is agy's "? for shortcuts" hint, which agy hides once the box holds anything: a screen
# read drops trailing spaces, so a box holding only spaces otherwise reads as empty. A draft of any length, agy's grey
# placeholder (plain text reads it as typed), a dialog in place of the box, or a screen herdr cannot read is false.
agy_box_empty() { # agy_box_empty <socket> <pane>
  local screen
  screen=$(HERDR_SOCKET_PATH="$1" herdr pane read "$2" --source visible 2>/dev/null) || return 1
  printf '%s\n' "$screen" | LC_ALL=C awk -v bar='─' '
    function rule(s) { gsub(/[ \t\r]/, "", s); if (s == "") return 0; gsub(bar, "", s); return s == "" }
    function trim(s) { sub(/[ \t\r]+$/, "", s); return s }
    function closes(top, bot, lead, t, b, n_top, left, label, right, n_left, n_right) {
      if (bot == top) return 1
      match(top, /^[ \t]*/)
      lead = substr(top, 1, RLENGTH)
      if (substr(bot, 1, length(lead)) != lead) return 0
      t = substr(top, length(lead) + 1)
      b = substr(bot, length(lead) + 1)
      n_top = gsub(bar, "", t)
      if (t != "" || n_top == 0) return 0
      if (!match(b, / ctx [0-9]+% /)) return 0
      left = substr(b, 1, RSTART - 1)
      label = substr(b, RSTART, RLENGTH)
      right = substr(b, RSTART + RLENGTH)
      n_left = gsub(bar, "", left)
      n_right = gsub(bar, "", right)
      return (left == "" && right == "" && n_left >= 1 && n_right >= 1 && n_left + length(label) + n_right == n_top)
    }
    { line[NR] = $0 }
    END {
      box = 0
      for (i = 2; i <= NR; i++) if (substr(line[i], 1, 1) == ">" && rule(line[i - 1])) box = i
      if (!box || box == NR) exit 1
      last = NR
      while (last > box && trim(line[last]) == "") last--
      exit (trim(line[box]) != ">" || !closes(trim(line[box - 1]), trim(line[box + 1])) || index(line[last], "? for shortcuts") != 1)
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
    p=$(proc_parent "$p") || return 0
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

# claude_turn_state <transcript_path>: prints "<last_human_turn_id>\x1f<last_wake_kind>" using a strict human-turn
# allowlist. A user entry counts as human only when isMeta/isCompactSummary are false, origin.kind is absent/empty or
# "user"/"human" (rejecting auto-continuation, peer, task-notification, cron, etc.), and text is non-empty without
# non-human harness/peer prefixes. Returns empty fields on missing/unreadable/empty transcripts.
claude_turn_state() {
  local transcript=$1
  [ -n "$transcript" ] && [ -r "$transcript" ] || return 1
  python3 -B -c '
import json, re, sys
auto_re = re.compile(r"^(?:Another Claude session sent a message:\s*)?<(?:task-notification|teammate-message|agent-message|cross-session-message)(?:[\s>]|$)")
skip_re = re.compile(r"^<(?:system|system-reminder|local-command-[a-z-]+|bash-std(?:out|err))(?:[\s>]|$)")
last_human = ""
last_kind = ""
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as f:
    for idx, line in enumerate(f, 1):
        line = line.strip()
        if not line:
            continue
        try:
            e = json.loads(line)
        except Exception:
            continue
        if e.get("type") != "user" or e.get("isMeta") is True or e.get("isCompactSummary") is True:
            continue
        origin = e.get("origin")
        kind = ""
        if isinstance(origin, dict):
            raw_kind = origin.get("kind")
            kind = raw_kind if isinstance(raw_kind, str) else ("" if raw_kind is None else str(raw_kind))
        if kind not in ("", "user", "human"):
            last_kind = "auto"
            continue
        msg = e.get("message") or {}
        content = msg.get("content")
        if isinstance(content, list):
            texts = [b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text"]
            text = "\n".join(texts).strip()
        elif isinstance(content, str):
            text = content.strip()
        else:
            text = ""
        if not text:
            continue
        if text.startswith("Another Claude session sent a message:") or auto_re.match(text):
            last_kind = "auto"
            continue
        if skip_re.match(text) or text.startswith(("[Request interrupted by user", "Tool loaded.")):
            continue
        last_human = str(e.get("uuid") or idx)
        last_kind = "human"
print(f"{last_human}\x1f{last_kind}")
' "$transcript" 2>/dev/null
}

# oneshot_timer_lock <claim_file> <turn_marker>: marks <turn_marker> as ended (called on Stop for probed roles)
# so subsequent autonomous/timer/watch turns without a new human turn cannot arm one-shot timers.
oneshot_timer_lock() {
  local claim_file=$1 marker=$2 state_file
  [ -n "$claim_file" ] && [ -n "$marker" ] || return 0
  state_file="${claim_file%.json}.oneshot-timer"
  printf 'locked:%s\n' "$marker" > "$state_file.tmp.$$" 2>/dev/null && mv -f "$state_file.tmp.$$" "$state_file" 2>/dev/null || true
}

# oneshot_timer_locked <claim_file> <turn_marker>: returns 0 (true) when Stop already ended <turn_marker>,
# meaning the current turn is an autonomous/timer/watch turn rather than an active human turn.
oneshot_timer_locked() {
  local claim_file=$1 marker=$2 state_file prev=""
  [ -n "$claim_file" ] && [ -n "$marker" ] || return 1
  state_file="${claim_file%.json}.oneshot-timer"
  { read -r prev < "$state_file"; } 2>/dev/null || prev=""
  [ "$prev" = "locked:$marker" ]
}
