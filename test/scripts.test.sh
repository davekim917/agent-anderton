#!/usr/bin/env bash
# shellcheck disable=SC2016 # check runs its eval strings later, so they must not expand here
# Drives the scripts against a throwaway Claude Code home with sessions in two projects.
# Runs under macOS's bash 3.2 as well as Linux: bash test/scripts.test.sh
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-test.XXXXXX")
work=$(cd "$work" && pwd -P)
sleepers=""
cleanup() {
  for p in $sleepers; do kill "$p" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT

export CLAUDE_CONFIG_DIR="$work/claude" ANDERTON_HANDOFF_DIR="$work/handoff"
# No Codex account helper on this machine's PATH is reached: a test names its own.
export ANDERTON_CODEX_ACCOUNTS="$work/no-codex-accounts"
# A fake claude CLI, so no test reaches this machine's real sessions: `agents --json` prints $FAKE_AGENTS,
# A background launch attempt is logged and refused. `stop` and `rm` log themselves.
mkdir -p "$work/bin"
cat > "$work/bin/claude" <<'FAKE'
#!/usr/bin/env bash
case $1 in
  agents) cat "$FAKE_AGENTS" ;;
  --bg) printf '%s\n' "$@" > "$FAKE_LOG.bg"; exit 1 ;;
  stop | rm)
    echo "$*" >> "$FAKE_LOG.life"
    if [ "$1" = stop ] && [ -n "${FAKE_STOP_FAIL:-}" ]; then exit 1; fi
    if [ "$1" = rm ] && [ -n "${FAKE_RM_FAIL:-}" ]; then exit 1; fi
    ;;
esac
FAKE
chmod +x "$work/bin/claude"
# What Claude Code writes when a session started with --session-id <id> in <dir> gets its first prompt: the transcript
# line of a person's typed message. The fake tmux and herdr call it with the brief they were given.
cat > "$work/bin/fake-prompt-transcript" <<'FAKE'
#!/usr/bin/env bash
# fake-prompt-transcript <session id> <cwd> <text>
dir="$CLAUDE_CONFIG_DIR/projects/$(printf '%s' "$2" | tr '/.' '--')"
mkdir -p "$dir"
jq -nc --arg sid "$1" --arg cwd "$2" --arg text "$3" --arg at "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
  --arg uuid "$(python3 -c 'import uuid; print(uuid.uuid4())')" \
  '{type: "user", sessionId: $sid, cwd: $cwd, timestamp: $at, uuid: $uuid, origin: {kind: "human"}, promptSource: "typed",
    message: {role: "user", content: $text}}' >> "$dir/$1.jsonl"
FAKE
chmod +x "$work/bin/fake-prompt-transcript"
# A fake herdr. Open tabs are lines "<server socket> <tab id> <label>" in $FAKE_LOG.tabs-open, so a tab is
# found only in the server ($HERDR_SOCKET_PATH) it was opened in, under its own label.
# `tab create` opens tab $FAKE_HERDR_TAB (default w9:t5), or fails with $FAKE_HERDR_CREATE_FAIL. `agent start` and `agent prompt` log what they got;
# with $FAKE_HERDR_START_LIVE, start lists the session as live. `tab get` reports the tab, or tab_not_found, or
# with $FAKE_HERDR_GET_GARBAGE an unreadable answer, or with $FAKE_HERDR_NO_SERVER server_not_running. `tab close` logs the tab and its server, closes it (not with
# $FAKE_HERDR_CLOSE_FAIL) and, with $FAKE_HERDR_CLOSE_ENDS, ends the session in it.
cat > "$work/bin/herdr" <<'FAKE'
#!/usr/bin/env bash
sock=${HERDR_SOCKET_PATH:-}
case "$1 $2" in
  "tab create")
    printf '%s\n' "$@" > "$FAKE_LOG.tab"
    if [ -n "${FAKE_HERDR_CREATE_FAIL:-}" ]; then echo '{"error":{"code":"workspace_not_found"}}'; exit 1; fi
    label="" cwd=""
    while [ $# -gt 0 ]; do
      if [ "$1" = --label ]; then label=$2; fi
      if [ "$1" = --cwd ]; then cwd=$2; fi
      shift
    done
    tab=${FAKE_HERDR_TAB:-w9:t5}
    echo "$sock $tab $label" >> "$FAKE_LOG.tabs-open"
    printf '%s\n' "$cwd" > "$FAKE_LOG.tab-cwd"
    printf '{"id":"cli:tab:create","result":{"root_pane":{"pane_id":"w9:p5","tab_id":"%s"},"tab":{"tab_id":"%s"},"type":"tab_created"}}\n' "$tab" "$tab"
    ;;
  "agent start")
    printf '%s\n' "$@" > "$FAKE_LOG.start"
    # A Claude session started with --session-id writes that session's transcript at its first prompt.
    start_pane="" previous=""
    for arg; do
      if [ "$previous" = --pane ]; then start_pane=$arg; fi
      if [ "$previous" = --session-id ] && [ -n "$start_pane" ]; then printf '%s\n' "$arg" > "$FAKE_LOG.claude-session.$start_pane"; fi
      previous=$arg
    done
    if [ -n "${FAKE_HERDR_START_LIVE:-}" ]; then printf '[{"kind":"interactive","name":"%s","id":null}]\n' "$3" > "$FAKE_AGENTS"; fi
    if [ -n "${FAKE_HERDR_START_FAIL:-}" ]; then echo '{"error":{"code":"agent_not_ready"}}'; exit 1; fi
    ;;
  "agent prompt")
    printf '%s' "$4" > "$FAKE_LOG.prompt"; printf '%s\n' "$3" > "$FAKE_LOG.prompt-target"; echo "$3" >> "$FAKE_LOG.prompts"
    # With $FAKE_HERDR_ENTER_LOST the brief stays in the input box until Enter is pressed again.
    if [ -n "${FAKE_HERDR_ENTER_LOST:-}" ]; then printf '%s' "$4" > "$FAKE_LOG.input-box"
    elif [ -f "$FAKE_LOG.claude-session.$3" ]; then fake-prompt-transcript "$(cat "$FAKE_LOG.claude-session.$3")" "$(cat "$FAKE_LOG.tab-cwd")" "$4"; fi
    ;;
  "agent list") cat "$FAKE_LOG.herdr-agents" 2>/dev/null || echo '{"result":{"agents":[]}}' ;;
  "agent get")
    # The agent in pane $3 of this server: a "<server socket> <json>" line in $FAKE_LOG.agent-get.<pane>, or agent_not_found.
    # A <pane>.then file replaces that answer after this one, as if the agent exited and something else took the pane
    # between two reads.
    get=$FAKE_LOG.agent-get.$3
    # @session@ in it stands for the Claude session started there.
    awk -v s="$sock" -v id="$(cat "$FAKE_LOG.claude-session.$3" 2>/dev/null)" \
      '$1 == s { sub(/^[^ ]* /, ""); sub(/@session@/, id); print; f = 1 } END { exit !f }' "$get" 2>/dev/null ||
      { echo '{"error":{"code":"agent_not_found"}}' >&2; exit 1; }
    if [ -f "$get.then" ]; then mv "$get.then" "$get"; fi
    ;;
  "agent read")
    if [ -n "${FAKE_SCREEN:-}" ]; then
      if [ -e "$FAKE_LOG.read-broken" ]; then exit 1; fi
      cat "$FAKE_SCREEN"
    else
      echo "Quick safety check: Is this a project you trust?"
    fi
    ;;
  "agent send-keys")
    echo "$3 $4" >> "$FAKE_LOG.keys"
    if [ "$4" = enter ] && [ -f "$FAKE_LOG.input-box" ]; then
      fake-prompt-transcript "$(cat "$FAKE_LOG.claude-session.$3")" "$(cat "$FAKE_LOG.tab-cwd")" "$(cat "$FAKE_LOG.input-box")"
      rm "$FAKE_LOG.input-box"
    fi
    ;;
  "pane read")
    # agy's screen in pane $3: $FAKE_LOG.pane-screen.<pane>, else its input box empty.
    cat "$FAKE_LOG.pane-screen.$3" 2>/dev/null || printf '%s\n' "  Example reply." "──────────" ">" "──────────" "? for shortcuts"
    ;;
  "pane get")
    # A pane in $FAKE_LOG.herdr-panes ("<server socket> <pane id> <title>"), or pane_not_found, as it is from read
    # number $FAKE_HERDR_PANE_GONE_AT on.
    echo x >> "$FAKE_LOG.pane-gets"
    if [ -n "${FAKE_HERDR_PANE_GONE_AT:-}" ] && [ "$(wc -l < "$FAKE_LOG.pane-gets")" -ge "$FAKE_HERDR_PANE_GONE_AT" ]; then
      echo '{"error":{"code":"pane_not_found"}}'; exit 1
    fi
    title=$(awk -v s="$sock" -v p="$3" '$1 == s && $2 == p { $1 = ""; $2 = ""; sub(/^  /, ""); print; f = 1 } END { exit !f }' "$FAKE_LOG.herdr-panes" 2>/dev/null) ||
      { echo '{"error":{"code":"pane_not_found"}}'; exit 1; }
    # $FAKE_LOG.pane-extra.<pane> holds more of herdr's pane fields (tab_id, agent_session) as one JSON object.
    extra=$(cat "$FAKE_LOG.pane-extra.$3" 2>/dev/null || echo '{}')
    # A <pane>.then file replaces those fields after this read, as if the pane changed between two reads.
    if [ -f "$FAKE_LOG.pane-extra.$3.then" ]; then mv "$FAKE_LOG.pane-extra.$3.then" "$FAKE_LOG.pane-extra.$3"; fi
    jq -nc --arg p "$3" --arg t "$title" --argjson x "$extra" '{result: {pane: ({pane_id: $p, terminal_title: $t} + $x)}}'
    ;;
  "pane close")
    echo "pane $3" >> "$FAKE_LOG.closed"
    if [ -n "${FAKE_HERDR_CLOSE_FAIL:-}" ]; then exit 1; fi
    rm -f "$FAKE_LOG.agent-get.$3"
    if [ -n "${FAKE_HERDR_CLOSE_ENDS:-}" ]; then echo '[]' > "$FAKE_AGENTS"; fi
    awk -v s="$sock" -v p="$3" '!($1 == s && $2 == p)' "$FAKE_LOG.herdr-panes" > "$FAKE_LOG.herdr-panes.tmp" 2>/dev/null || true
    mv "$FAKE_LOG.herdr-panes.tmp" "$FAKE_LOG.herdr-panes"
    ;;
  "tab get")
    if [ -n "${FAKE_HERDR_GET_GARBAGE:-}" ]; then echo "permission denied" >&2; exit 1; fi
    # $FAKE_HERDR_GET_GARBAGE_ONCE: only the first read is unreadable.
    if [ -n "${FAKE_HERDR_GET_GARBAGE_ONCE:-}" ] && [ ! -e "$FAKE_LOG.garbage-once" ]; then
      : > "$FAKE_LOG.garbage-once"; echo "permission denied" >&2; exit 1
    fi
    if [ -n "${FAKE_HERDR_NO_SERVER:-}" ]; then echo '{"error":{"code":"server_not_running"}}'; exit 1; fi
    label=$(awk -v s="$sock" -v t="$3" '$1 == s && $2 == t { print $3; exit }' "$FAKE_LOG.tabs-open" 2>/dev/null)
    if [ -n "$label" ]; then printf '{"result":{"tab":{"tab_id":"%s","label":"%s"}}}\n' "$3" "$label"; exit 0; fi
    echo '{"error":{"code":"tab_not_found"}}'
    exit 1
    ;;
  "pane process-info")
    # The agy in the pane is the process $FAKE_LOG.agy-pid names; without one, herdr cannot say.
    jq -nce --argjson pid "$(cat "$FAKE_LOG.agy-pid" 2>/dev/null || echo null)" \
      'if $pid == null then error("none") else {result: {process_info: {foreground_processes: [{name: "agy", pid: $pid}]}}} end' 2>/dev/null
    ;;
  "tab close")
    echo "$3" >> "$FAKE_LOG.closed"
    echo "$sock" >> "$FAKE_LOG.closed-socket"
    if [ -n "${FAKE_HERDR_CLOSE_FAIL:-}" ]; then exit 1; fi
    awk -v s="$sock" -v t="$3" '!($1 == s && $2 == t)' "$FAKE_LOG.tabs-open" > "$FAKE_LOG.tabs-open.tmp" 2>/dev/null || true
    mv "$FAKE_LOG.tabs-open.tmp" "$FAKE_LOG.tabs-open"
    if [ -n "${FAKE_HERDR_CLOSE_ENDS:-}" ]; then echo '[]' > "$FAKE_AGENTS"; fi
    ;;
  *) exit 1 ;;
esac
FAKE
chmod +x "$work/bin/herdr"
# A fake tmux. Open windows are lines "<server socket> <server pid> <window id> <name>" in
# $FAKE_LOG.windows-open; `new-window` takes the server from -S (pid 4242, as display-message reports from
# $FAKE_LOG.tmux-hosts), else from
# $TMUX ("socket,pid,session"); the others from -S.
# `new-window` logs its arguments and opens window $FAKE_TMUX_WINDOW (default @7); with $FAKE_TMUX_LIVE the
# session in it registers, with $FAKE_TMUX_GONE the window has already closed. `list-windows` prints
# "<pid> <id> <name>" for that server's windows, or reports it dead ($FAKE_TMUX_NO_SERVER, its socket left
# behind), its socket missing ($FAKE_TMUX_NO_SOCKET) or an answer the check cannot read ($FAKE_TMUX_GARBAGE). `kill-window` logs the server and target, closes it (not
# with $FAKE_TMUX_KILL_FAIL) and, with $FAKE_TMUX_KILL_ENDS, ends the session.
cat > "$work/bin/tmux" <<'FAKE'
#!/usr/bin/env bash
sock=""
if [ "$1" = -u ]; then shift; fi
if [ "$1" = -S ]; then sock=$2; shift 2; fi
case $1 in
  new-window)
    printf '%s\n' "$@" > "$FAKE_LOG.window"
    printf '%s\0' "$@" > "$FAKE_LOG.window-args"
    printf '%s\n' "$sock" > "$FAKE_LOG.window-socket"
    if [ -n "${FAKE_TMUX_FAIL:-}" ]; then echo "no server" >&2; exit 1; fi
    # A Claude session started with --session-id in the window's directory writes its transcript at its first prompt,
    # the brief given as the last argument.
    window_dir="" window_sid="" previous=""
    for arg; do
      if [ "$previous" = -c ]; then window_dir=$arg; fi
      if [ "$previous" = --session-id ]; then window_sid=$arg; fi
      previous=$arg
    done
    if [ -n "$window_sid" ]; then fake-prompt-transcript "$window_sid" "$window_dir" "${!#}"; fi
    if [ -n "${FAKE_TMUX_LIVE:-}" ]; then
      previous=""
      for arg; do
        if [ "$previous" = --session-id ]; then
          jq -nc --arg name "$7" --arg sid "$arg" '[{kind:"interactive",name:$name,sessionId:$sid,id:null}]' > "$FAKE_AGENTS"
          break
        fi
        previous=$arg
      done
    fi
    window=${FAKE_TMUX_WINDOW:-@7}
    if [ -z "${FAKE_TMUX_GONE:-}" ] && [ -n "$sock" ]; then
      echo "$sock 4242 $window $7" >> "$FAKE_LOG.windows-open"
    elif [ -z "${FAKE_TMUX_GONE:-}" ]; then
      echo "${TMUX%%,*} $(printf '%s' "$TMUX" | cut -d, -f2) $window $7" >> "$FAKE_LOG.windows-open"
    fi
    echo "$window ${FAKE_TMUX_PANE:-%70}"
    ;;
  list-windows)
    # With $FAKE_TMUX_ON_LIST, the first listing first runs that script: something that happens while a caller works.
    if [ -n "${FAKE_TMUX_ON_LIST:-}" ] && [ ! -e "$FAKE_TMUX_ON_LIST.done" ]; then sh "$FAKE_TMUX_ON_LIST"; : >"$FAKE_TMUX_ON_LIST.done"; fi
    if [ -n "${FAKE_TMUX_NO_SERVER:-}" ]; then echo "no server running on $sock" >&2; exit 1; fi
    if [ -n "${FAKE_TMUX_NO_SOCKET:-}" ]; then echo "error connecting to $sock (No such file or directory)" >&2; exit 1; fi
    if [ -n "${FAKE_TMUX_GARBAGE:-}" ]; then echo "error connecting to $sock (Permission denied)" >&2; exit 1; fi
    awk -v s="$sock" '$1 == s { print $2, $3, $4 }' "$FAKE_LOG.windows-open" 2>/dev/null || true
    ;;
  list-panes)
    # With titles, "<server pid> <pane id> <title>" for that server's panes in $FAKE_LOG.panes-open; else prompt.sh's panes.
    case "$*" in
      *socket_path*) cat "$FAKE_LOG.tmux-hosts" 2>/dev/null || true ;;
      *pane_title*) awk -v s="$sock" '$1 == s { $1 = ""; sub(/^ /, ""); print }' "$FAKE_LOG.panes-open" 2>/dev/null || true ;;
      *) cat "$FAKE_LOG.tmux-panes" 2>/dev/null ;;
    esac
    ;;
  kill-pane)
    echo "$sock pane $3" >> "$FAKE_LOG.killed"
    awk -v s="$sock" -v p="$3" '!($1 == s && $3 == p)' "$FAKE_LOG.panes-open" > "$FAKE_LOG.panes-open.tmp" 2>/dev/null || true
    mv "$FAKE_LOG.panes-open.tmp" "$FAKE_LOG.panes-open"
    ;;
  capture-pane) cat "$FAKE_SCREEN" ;;
  display-message) awk -F '\t' -v p="$4" '$4 == p { print $2, $3 }' "$FAKE_LOG.tmux-hosts" 2>/dev/null ;;
  respawn-pane)
    printf '%s\n' "$@" > "$FAKE_LOG.respawn"; echo respawn >>"$FAKE_LOG.order"; printf '%s\n' "$*" >>"$FAKE_LOG.respawns"
    # A placeholder shell retitles the pane, as tmux shows the new process.
    if [ "$5" = sh ]; then
      awk -v s="$sock" -v p="$4" '$1 == s && $3 == p { print $1, $2, $3, "sh"; next } { print }' "$FAKE_LOG.panes-open" >"$FAKE_LOG.panes-open.tmp"
      mv "$FAKE_LOG.panes-open.tmp" "$FAKE_LOG.panes-open"
    fi
    ;;
  select-pane)
    [ "$4" = -T ] || exit 1
    awk -v s="$sock" -v p="$3" -v t="$5" '$1 == s && $3 == p { print $1, $2, $3, t; next } { print }' "$FAKE_LOG.panes-open" >"$FAKE_LOG.panes-open.tmp"
    mv "$FAKE_LOG.panes-open.tmp" "$FAKE_LOG.panes-open"
    ;;
  send-keys)
    echo "$3 $4" >> "$FAKE_LOG.keys"
    ;;
  kill-window)
    echo "$sock $3" >> "$FAKE_LOG.killed"
    if [ -n "${FAKE_TMUX_KILL_FAIL:-}" ]; then exit 1; fi
    awk -v s="$sock" -v w="$3" '!($1 == s && $3 == w)' "$FAKE_LOG.windows-open" > "$FAKE_LOG.windows-open.tmp" 2>/dev/null || true
    mv "$FAKE_LOG.windows-open.tmp" "$FAKE_LOG.windows-open"
    if [ -n "${FAKE_TMUX_KILL_ENDS:-}" ]; then echo '[]' > "$FAKE_AGENTS"; fi
    ;;
  *) exit 1 ;;
esac
FAKE
chmod +x "$work/bin/tmux"
# A fake gh: `pr list --head <branch>` prints $FAKE_GH/<branch>.json, else no PRs.
cat > "$work/bin/gh" <<'FAKE'
#!/usr/bin/env bash
branch=""
while [ $# -gt 0 ]; do
  if [ "$1" = --head ]; then branch=$2; fi
  shift
done
cat "$FAKE_GH/$branch.json" 2>/dev/null || echo '[]'
FAKE
chmod +x "$work/bin/gh"
export FAKE_GH="$work/gh-prs"
mkdir -p "$FAKE_GH"
export PATH="$work/bin:$PATH" FAKE_AGENTS="$work/agents.json" FAKE_LOG="$work/claude-log"
# Every look of a watch lists the background sessions afresh, since this suite changes them between looks.
export ANDERTON_AGENTS_MAX_AGE=0
echo '[]' > "$FAKE_AGENTS"
mkdir -p "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/projects/p" "$work/beta"

# Project alpha is a repository with a linked worktree; project beta is a plain directory.
alpha="$work/alpha"
git init -q "$alpha"
git -C "$alpha" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
git -C "$alpha" worktree add -q "$work/alpha-wt" 2>/dev/null
beta="$work/beta"
# Project gamma is a bare repository with two worktrees and no main checkout.
gamma="$work/gamma.git"
git init -q --bare "$gamma"
git -C "$alpha" push -q "$gamma" HEAD:refs/heads/main 2>/dev/null
git -C "$gamma" worktree add -q "$work/gamma-a" main 2>/dev/null
git -C "$gamma" worktree add -q -b other "$work/gamma-b" main 2>/dev/null

failures=0
check() { # check <description> <command...>
  local what=$1
  shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what"; failures=$((failures + 1)); fi
}

# Sets $pid to a process that stays alive until cleanup, or with "dead" to one that has exited.
# The dead one exits on its own: a signal can land before the fork execs, and that fork would run this
# shell's EXIT trap.
spawn() {
  if [ "${1:-}" = dead ]; then
    sleep 0 >/dev/null 2>&1 &
    pid=$!
    wait "$pid"
  else
    sleep 3600 >/dev/null 2>&1 &
    pid=$!
    sleepers="$sleepers $pid"
  fi
}

# hold_up <pid>: stops it, until a CONT. A stopped process cannot see its parent end, so a run cut short, by a KILL too,
# would leave it on the machine for good: this continues it once the run has ended, even by a signal to its whole group.
hold_up() {
  (trap '' TERM INT HUP; while kill -0 "$$" 2>/dev/null && kill -0 "$1" 2>/dev/null; do sleep 2; done; kill -CONT "$1") >/dev/null 2>&1 &
  kill -STOP "$1"
}

iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
now_s=$(date +%s)
recent=$(iso "$now_s")
five_min_ago=$(iso $((now_s - 300)))
now_ms="${now_s}000"
long_ago_ms=1577836800000

# session <pid> <id> <cwd> <name> [startedAt ms, default now]
session() {
  printf '{"pid":%s,"startedAt":%s,"sessionId":"%s","cwd":"%s","name":"%s","kind":"interactive"}\n' \
    "$1" "${5:-$now_ms}" "$2" "$3" "$4" > "$CLAUDE_CONFIG_DIR/sessions/$1.json"
}

# registry <pid> <status> [waitingFor]: set a registry entry's status as Claude Code does.
registry() {
  local f="$CLAUDE_CONFIG_DIR/sessions/$1.json"
  jq -c --arg status "$2" --arg why "${3:-}" --argjson at "$now_ms" \
    '.status = $status | .statusUpdatedAt = $at | if $why != "" then .waitingFor = $why else . end' "$f" > "$f.tmp"
  mv "$f.tmp" "$f"
}

# transcript <id> <timestamp> <last entry: assistant|user|user-blocks|harness|working|asking|calling> <text>
transcript() {
  {
    printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":"start"}}\n' "$2"
    printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"tool_use","id":"t0","name":"Bash"}]}}\n' "$2"
    printf '{"type":"user","timestamp":"%s","message":{"content":[{"type":"tool_result","tool_use_id":"t0","content":"x"}]}}\n' "$2"
    printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"Earlier question."}]}}\n' "$2"
    case $3 in
      assistant) printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$2" "$4" ;;
      user) printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":"%s"}}\n' "$2" "$4" ;;
      user-blocks) printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":[{"type":"text","text":"%s"},{"type":"image"}]}}\n' "$2" "$4" ;;
      harness)
        printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$2" "$4"
        printf '{"type":"user","isMeta":true,"timestamp":"%s","message":{"role":"user","content":"Base directory for this skill"}}\n' "$2"
        printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":"<task-notification>\\n<status>failed</status>\\n</task-notification>"}}\n' "$2"
        printf '{"type":"user","isSidechain":true,"timestamp":"%s","message":{"role":"user","content":"sub-agent brief"}}\n' "$2"
        ;;
      working)
        printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"%s"},{"type":"tool_use","id":"t1","name":"Bash"}]}}\n' "$2" "$4"
        printf '{"type":"user","timestamp":"%s","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"x"}]}}\n' "$2"
        ;;
      asking)
        printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$2" "$4"
        printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"tool_use","id":"t2","name":"AskUserQuestion","input":{"questions":[{"question":"Ship it today?","options":[{"label":"Yes"},{"label":"No"}]}]}}]}}\n' "$2"
        ;;
      calling)
        printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"tool_use","id":"t3","name":"Bash","input":{"command":"%s"}}]}}\n' "$2" "$4"
        ;;
    esac
    printf '{"type":"system","timestamp":"%s"}\n{"type":"assistant","timestamp":"%s",' "$2" "$2"
  } > "$CLAUDE_CONFIG_DIR/projects/p/$1.jsonl"
}

# Project alpha: the repository and its linked worktree.
spawn; p_alpha=$pid;    session "$p_alpha" aaaa-1 "$alpha" alpha-session
spawn; p_holder=$pid;   session "$p_holder" cccc-3 "$alpha" holder-session
spawn; p_wt=$pid;       session "$p_wt" wwww-1 "$work/alpha-wt" worktree-session
spawn; p_harness=$pid;  session "$p_harness" hhhh-8 "$alpha" harness-session
spawn; p_asking=$pid;   session "$p_asking" llll-2 "$alpha" asking-session
spawn; p_subagent=$pid; session "$p_subagent" mmmm-3 "$alpha" subagent-session
spawn; p_prompt=$pid;   session "$p_prompt" nnnn-4 "$alpha" prompt-session
spawn; p_running=$pid;  session "$p_running" oooo-5 "$alpha" running-session
spawn; p_busy=$pid;     session "$p_busy" qqqq-6 "$alpha" busy-session
spawn; p_writing=$pid;  session "$p_writing" rrrr-7 "$alpha" writing-session
spawn; p_gamma_a=$pid;  session "$p_gamma_a" gaaa-1 "$work/gamma-a" gamma-a-session
spawn; p_gamma_b=$pid;  session "$p_gamma_b" gbbb-2 "$work/gamma-b" gamma-b-session
# Project beta: a plain directory.
spawn; p_beta=$pid;     session "$p_beta" bbbb-2 "$beta" ""
spawn; p_replied=$pid;  session "$p_replied" dddd-4 "$beta" replied-session
spawn; p_blocks=$pid;   session "$p_blocks" gggg-7 "$beta" blocks-session
spawn; p_stale=$pid;    session "$p_stale" eeee-5 "$beta" stale-session
spawn; p_reused=$pid;   session "$p_reused" iiii-9 "$beta" reused-session "$long_ago_ms"
spawn; p_working=$pid;  session "$p_working" jjjj-0 "$beta" working-session
spawn dead; p_dead=$pid; session "$p_dead" ffff-6 "$beta" dead-session
# pid 1 belongs to root, so a non-root kill -0 gets EPERM, as a sandboxed shell does for a peer.
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
. "$scripts/session-lib.sh"
session 1 kkkk-1 "$beta" unsignalled-session "$(( $(date +%s) - $(proc_age 1) ))000"

registry "$p_asking" waiting "input needed"
registry "$p_subagent" waiting "permission prompt"
registry "$p_busy" busy
registry "$p_writing" busy

transcript aaaa-1 "$recent" assistant "Should I merge the alpha change?"
transcript cccc-3 "$recent" assistant "Holder question."
transcript wwww-1 "$recent" assistant "Question from the worktree."
transcript hhhh-8 "$recent" harness "Question before harness records."
transcript llll-2 "$recent" asking "Two options for the release."
transcript mmmm-3 "$recent" assistant "Sub-agent is checking the branch."
mkdir -p "$CLAUDE_CONFIG_DIR/projects/p/mmmm-3/subagents"
printf '{"type":"assistant","isSidechain":true,"timestamp":"%s","message":{"content":[{"type":"tool_use","id":"s1","name":"Bash","input":{"command":"git push --force"}}]}}\n' \
  "$recent" > "$CLAUDE_CONFIG_DIR/projects/p/mmmm-3/subagents/agent-x1.jsonl"
transcript nnnn-4 "$five_min_ago" calling "rm -rf build"
transcript oooo-5 "$recent" calling "pnpm test"
transcript qqqq-6 "$five_min_ago" calling "sleep 600"
transcript rrrr-7 "$recent" assistant "Next I will run the tests."
transcript gaaa-1 "$recent" assistant "Question from gamma's first worktree."
transcript gbbb-2 "$recent" assistant "Question from gamma's second worktree."
transcript kkkk-1 "$recent" assistant "Question from a session this shell cannot signal."
transcript bbbb-2 "$recent" assistant "Beta needs a decision on the schema."
transcript dddd-4 "$recent" user "Yes, go ahead."
transcript gggg-7 "$recent" user-blocks "Here is the screenshot."
transcript eeee-5 2020-01-01T00:00:00Z assistant "Stale question."
transcript iiii-9 "$recent" assistant "Question from a crashed session."
transcript jjjj-0 "$recent" working "Running the build now."
transcript ffff-6 "$recent" assistant "Dead question."

state=$(holder_path "$alpha")
claim_status() { # claim_status <session id> <pid> [args...]: sets $out and $status
  local id=$1 p=$2
  shift 2
  set +e
  out=$(env CLAUDE_CODE_SESSION_ID="$id" CLAUDE_PID="$p" "$scripts/claim.sh" "$@" 2>&1)
  status=$?
  set -e
}
contains() { grep -qF -- "$1" <<EOF
$out
EOF
}
no_match() { ! grep -q -- "$1" "$2"; } # no_match <pattern> <file>

# A Codex Anderton's own pane is the Codex pane whose title has exactly one thread id among its items, its last, and
# that one its thread's: whole, or as the id's first 29 characters and "..." (Codex's thread-id item) in the one such pane in the
# thread's directory. Codex joins title items with " | ", and its spinner and microphone marks with a space.
title_id=019a0000-1111-7222-8333-444455556666
title_dir=/tmp/fixture-repo
title_pane() { # title_pane <pane> <agent> <title> [cwd]
  jq -nc --arg p "$1" --arg a "$2" --arg t "$3" --arg c "${4:-$title_dir}" \
    '{mux: "herdr", socket: "/tmp/fixture-herdr.sock", pane: $p, workspace: "w1", agent: $a, session: "", name: "", cwd: $c, title: $t}'
}
picks_pane() { # picks_pane <pane> <pane line...>
  local want=$1
  shift
  mux_host_pane "$(printf '%s\n' "$@")" "$title_id" codex "$title_dir" && [ "$(printf '%s' "$mux_hit" | jq -r .pane)" = "$want" ]
}
refuses_pane() { ! mux_host_pane "$(printf '%s\n' "$@")" "$title_id" codex "$title_dir"; }
titled_as() { picks_pane w1:p1 "$(title_pane w1:p1 codex "$1")"; } # titled_as <title>: its one pane is picked
not_titled_as() { refuses_pane "$(title_pane w1:p1 codex "$1")"; }
check "a title that is only the cut id" titled_as "019a0000-1111-7222-8333-44445..."
check "a title with the cut id after Codex's default items, waiting on the user" \
  titled_as "[ ! ] Action Required | fixture name | fixture | 019a0000-1111-7222-8333-44445..."
check "a title with the cut id first, before other items" not_titled_as "019a0000-1111-7222-8333-44445... | fixture"
check "a title whose thread name is the whole id, before other items" not_titled_as "$title_id | fixture"
check "a title with the cut id after the activity spinner" titled_as "fixture ⠴ 019a0000-1111-7222-8333-44445..."
check "a title with the cut id before the activity spinner and another item" not_titled_as "019a0000-1111-7222-8333-44445... ⠴ fixture"
check "a title with the cut id last, the activity spinner after it" titled_as "fixture | 019a0000-1111-7222-8333-44445... ⠴"
check "a title with the cut id after two spinner items" titled_as "⠋ ⠋ 019a0000-1111-7222-8333-44445..."
check "a title with the cut id after a microphone mark and the spinner" titled_as "fixture ● ⠋ 019a0000-1111-7222-8333-44445..."
check "a title whose thread name holds the cut id before the id item itself" titled_as "See 019a0000-1111-7222-8333-44445... logs | fixture | 019a0000-1111-7222-8333-44445..."
check "a title whose thread name only contains the cut id" not_titled_as "See 019a0000-1111-7222-8333-44445... logs | fixture"
check "a title whose thread name sets the cut id between dashes" not_titled_as "See - 019a0000-1111-7222-8333-44445... - logs | fixture"
check "a title with the cut id glued into a longer word" not_titled_as "fixture |019a0000-1111-7222-8333-44445..."
check "a title with another thread's id" not_titled_as "fixture | 019a0000-1111-7222-8333-55555..."
check "a title that is the cut id beside another thread's id" not_titled_as "019a0000-1111-7222-8333-44445... | repo | 019a0000-2222-7222-8333-44445..."
check "a title that is the cut id beside another thread's whole id" not_titled_as "019a0000-1111-7222-8333-44445... | 019a0000-2222-7222-8333-444455556666"
check "a title that is the whole id beside another thread's cut id" not_titled_as "$title_id | 019a0000-2222-7222-8333-44445..."
check "a title that is the whole id and its cut form" not_titled_as "$title_id | 019a0000-1111-7222-8333-44445..."
check "the pane with the cut id alone, over one with the whole id beside another thread's cut id" picks_pane w1:p1 \
  "$(title_pane w1:p1 codex "019a0000-1111-7222-8333-44445...")" "$(title_pane w1:p2 codex "$title_id | 019a0000-2222-7222-8333-44445..." /tmp/elsewhere)"
check "the pane whose last item, after its thread name, is the cut id" picks_pane w1:p2 \
  "$(title_pane w1:p1 codex "fixture | other")" "$(title_pane w1:p2 codex "fixture name | fixture | 019a0000-1111-7222-8333-44445...")"
check "the pane with the cut id, over another thread's named with the whole id" picks_pane w1:p1 \
  "$(title_pane w1:p1 codex "fixture | 019a0000-1111-7222-8333-44445...")" "$(title_pane w1:p2 codex "$title_id | fixture" /tmp/elsewhere)"
check "the whole id as an item picks its pane in any directory, over the cut id elsewhere" picks_pane w1:p2 \
  "$(title_pane w1:p1 codex "019a0000-1111-7222-8333-44445...")" "$(title_pane w1:p2 codex "fixture | $title_id" /tmp/elsewhere)"
check "no pane when two show the cut id" refuses_pane \
  "$(title_pane w1:p1 codex "019a0000-1111-7222-8333-44445...")" "$(title_pane w1:p2 codex "fixture | 019a0000-1111-7222-8333-44445...")"
check "no pane when the sole one showing the cut id runs in another directory" refuses_pane \
  "$(title_pane w1:p1 codex "019a0000-1111-7222-8333-44445..." /tmp/other-repo)"
no_dir_refuses() { ! mux_host_pane "$1" "$title_id" codex ""; }
check "no pane when the thread's directory is unknown" no_dir_refuses "$(title_pane w1:p1 codex "019a0000-1111-7222-8333-44445...")"
check "no pane from a lone stale title, Codex no longer running there" refuses_pane "$(title_pane w1:p1 "" "019a0000-1111-7222-8333-44445...")"

# A holder left by an earlier version in the machine-wide file still holds its project.
printf '{"pid":%s,"sessionId":"cccc-3","claimedAt":"%s"}\n' "$p_holder" "$recent" > "$CLAUDE_CONFIG_DIR/anderton.json"
claim_status aaaa-1 "$p_alpha"
check "a holder in the machine-wide file of earlier versions still holds its project" [ "$status" -eq 3 ]
check "the refusal names the holder and the project" contains "Anderton for $alpha is held by live session 'holder-session'"
claim_status bbbb-2 "$p_beta"
check "it does not hold another project" [ "$status" -eq 0 ]
check "the other project's holder is recorded in its own file" [ "$(jq -r .sessionId "$(holder_path "$beta")")" = bbbb-2 ]
check "the machine-wide file is left alone by another project's claim" [ -f "$CLAUDE_CONFIG_DIR/anderton.json" ]

# claim.sh in project alpha
check "the holder re-claims, its pid read from the registry when CLAUDE_PID is unset" \
  env CLAUDE_CODE_SESSION_ID=cccc-3 "$scripts/claim.sh"
check "the claim moves the holder into the project's own file" \
  [ "$(jq -r '"\(.root) \(.pid) \(.startedAt) \(.sessionId)"' "$state")" = "$alpha $p_holder $now_ms cccc-3" ]
check "the machine-wide file is retired" [ ! -e "$CLAUDE_CONFIG_DIR/anderton.json" ]
claim_status wwww-1 "$p_wt"
check "a session in a linked worktree of the same repository is refused" [ "$status" -eq 3 ]
mkdir "$state.lock"
echo "$p_dead" > "$state.lock/pid"
claim_status cccc-3 "$p_holder"
if command -v flock >/dev/null 2>&1; then
  # The kernel drops a dead claim's flock, so nothing it leaves behind can stop a later claim.
  check "with flock, a lock directory left by a dead claim does not stop the claim" [ "$status" -eq 0 ]
  rm -rf "$state.lock"
else
  check "a lock left by a dead claim stops the claim" [ "$status" -eq 1 ]
  check "that lock is not deleted" [ -d "$state.lock" ]
  check "the report names the lock to remove" contains "was left by claim process $p_dead"
  rm -f "$state.lock/pid"
  rmdir "$state.lock"
  check "the holder claims once the lock is removed" env CLAUDE_CODE_SESSION_ID=cccc-3 "$scripts/claim.sh"
  check "the lock is released" [ ! -e "$state.lock" ]
fi

# /clear: the holder's process keeps its pid and gets a new session id and transcript.
session "$p_holder" cccc-9 "$alpha" holder-session
transcript cccc-9 "$recent" assistant "Holder question after clear."
claim_status aaaa-1 "$p_alpha"
check "after the holder runs /clear, a second session is still refused" [ "$status" -eq 3 ]

# waiting.sh, called from project alpha, with the cleared holder process holding alpha
out=$(env CLAUDE_PID="$p_alpha" "$scripts/waiting.sh")
check "lists a waiting session in the caller's project" contains "=== alpha-session  $alpha"
check "shows the tail of the last assistant text" contains "Should I merge the alpha change?"
check "counts a linked worktree as the same project" contains "=== worktree-session"
check "leaves out another project by default" eval '! contains "Beta needs a decision"'
check "leaves out the project's Anderton, after /clear too" eval '! contains "Holder question after clear."'
check "skill loads, task notifications and sidechains are not replies" contains "Question before harness records."
check "lists a session blocked on AskUserQuestion, with its question" contains "Ship it today? [Yes / No]"
check "names what an AskUserQuestion session waits for" contains "=== asking-session  $alpha  (waiting: input needed"
check "shows a sub-agent's open call when the registry says it waits on a prompt" \
  contains "[sub-agent agent-x1] Bash (pending"
check "names what a permission-prompt session waits for" contains "=== subagent-session  $alpha  (waiting: permission prompt"
check "  and how to read it to put to the user" contains "Read it with prompt.sh subagent-session and put it to the user."
check "flags a tool call unanswered for over a minute as a likely permission prompt" \
  contains "=== prompt-session  $alpha  PERMISSION PROMPT? (pending 3"
check "shows that call's tool and input" contains 'Bash (pending 3'
check "shows the input text" contains '{"command":"rm -rf build"}'
check "does not flag a tool call made seconds ago" eval '! contains "running-session"'
check "does not flag a long call when the registry says the session is busy" eval '! contains "busy-session"'
check "does not list a busy session whose newest block is text" eval '! contains "writing-session"'

out=$(env CLAUDE_PID="$p_alpha" "$scripts/waiting.sh" --all)
check "--all lists other projects, a session named by id when unnamed" contains "=== bbbb  $beta"
check "--all still flags permission prompts" contains "PERMISSION PROMPT? (pending"
check "--all still leaves out the caller's Anderton" eval '! contains "Holder question after clear."'
check "leaves out a session whose user replied last" eval '! contains "replied-session"'
check "leaves out a session whose user replied with text and an image" eval '! contains "blocks-session"'
check "leaves out a turn older than two days" eval '! contains "Stale question."'
check "leaves out a session whose process is gone" eval '! contains "Dead question."'
check "leaves out a stale registry entry whose pid now runs another process" eval '! contains "Question from a crashed session."'
check "leaves out a session whose last assistant record is a tool call" eval '! contains "working-session"'
check "lists a live session this shell may not signal" contains "=== unsignalled-session"

out=$(env CLAUDE_PID="$p_beta" "$scripts/waiting.sh")
check "from beta's Anderton, leaves out a session it did not start" eval '! contains "=== unsignalled-session"'
out=$(env CLAUDE_PID=1 "$scripts/waiting.sh")
check "from a session in project beta holding no role, lists beta's sessions" contains "=== unsignalled-session  $beta"
check "from project beta, leaves out beta's own Anderton" eval '! contains "Beta needs a decision"'
check "from project beta, leaves out alpha" eval '! contains "alpha-session"'

claim_status gaaa-1 "$p_gamma_a"
check "a worktree of a bare repository claims for the repository" [ "$status" -eq 0 ]
claim_status gbbb-2 "$p_gamma_b"
check "another worktree of the same bare repository is refused" [ "$status" -eq 3 ]
spawn; p_gamma_r=$pid; session "$p_gamma_r" grrr-3 "$work/gamma-a" gamma-reader
out=$(env CLAUDE_PID="$p_gamma_r" "$scripts/waiting.sh")
check "lists the other worktree of a bare repository as the same project" contains "Question from gamma's second worktree."

check "the cleared holder re-claims under its new session id" env CLAUDE_CODE_SESSION_ID=cccc-9 "$scripts/claim.sh"

# A holder whose pid now belongs to a later Claude Code process, registered for another session, no longer holds the
# role. (Registered for the holder's own session, it would be that session resumed or restarted, which holds it.)
jq -c '.startedAt = 1' "$state" > "$state.tmp" && mv "$state.tmp" "$state"
session "$p_holder" later-1 "$alpha" later-session
claim_status aaaa-1 "$p_alpha"
check "a holder pid reused by a later session does not block a claim" [ "$status" -eq 0 ]
session "$p_holder" cccc-9 "$alpha" holder-session

# A holder that crashed leaves its registry file; its pid now runs an unrelated process.
session "$p_reused" iiii-9 "$alpha" reused-session "$long_ago_ms"
jq -nc --argjson pid "$p_reused" --argjson started "$long_ago_ms" '{pid: $pid, startedAt: $started, sessionId: "iiii-9"}' > "$state"
claim_status wwww-1 "$p_wt"
check "a crashed holder whose pid was reused does not block a claim" [ "$status" -eq 0 ]

# A record from an earlier version has no start time; a later process given its pid is not the holder.
mkdir "$work/delta"
spawn; p_delta=$pid;  session "$p_delta" dlta-1 "$work/delta" delta-reused
spawn; p_delta2=$pid; session "$p_delta2" dlta-2 "$work/delta" delta-claimant
printf '{"pid":%s,"sessionId":"gone-1","claimedAt":"%s"}\n' "$p_delta" "$five_min_ago" > "$CLAUDE_CONFIG_DIR/anderton.json"
claim_status dlta-2 "$p_delta2"
check "a pid from an earlier version's record, now running a later process, does not block a claim" [ "$status" -eq 0 ]

# A project root too long to be one file name still gets a holder file.
long="$work/$(printf 'l%.0s' {1..120})/$(printf 'm%.0s' {1..120})/$(printf 'n%.0s' {1..120})"
mkdir -p "$long"
spawn; p_long=$pid; session "$p_long" long-1 "$long" long-session
claim_status long-1 "$p_long"
check "a project whose root is longer than a file name can be claimed" [ "$status" -eq 0 ]
check "its record keeps the full root" [ "$(jq -r .root "$(holder_path "$long")")" = "$long" ]

# Without git, worktrees of one repository would be separate projects: refuse instead.
nogit="$work/nogit"
mkdir "$nogit"
for t in jq ps tr dirname python3; do ln -s "$(command -v "$t")" "$nogit/$t"; done
set +e
out=$(env PATH="$nogit" "$BASH" "$scripts/waiting.sh" 2>&1)
status=$?
set -e
check "refuses to run without git" [ "$status" -eq 1 ]
check "says git is missing" contains "needs: git."
nopython="$work/nopython"
mkdir "$nopython"
for t in jq ps tr dirname git; do ln -s "$(command -v "$t")" "$nopython/$t"; done
set +e
out=$(env PATH="$nopython" "$BASH" "$scripts/claim.sh" 2>&1)
status=$?
set -e
check "claim.sh refuses to run without python3, which reads every report" eval '[ "$status" -eq 1 ] && contains "needs: python3."'

# spawn.sh and retire.sh: a worker in its own worktree beside the repository.
spawn; p_lead=$pid; session "$p_lead" lead-1 "$alpha" lead-session
printf '{"type":"user","permissionMode":"acceptEdits","timestamp":"%s","message":{"role":"user","content":"go"}}\n' \
  "$recent" > "$CLAUDE_CONFIG_DIR/projects/p/lead-1.jsonl"
run() { # run <script> [args...]: as the lead session; sets $out and $status
  set +e
  out=$(env CLAUDE_CODE_SESSION_ID=lead-1 CLAUDE_PID="$p_lead" "$@" 2>&1)
  status=$?
  set -e
}
tmux_env=("TMUX=/tmp/fake-tmux,1,0" FAKE_TMUX_LIVE=1)
run env "${tmux_env[@]}" FAKE_TMUX_WINDOW=@1 "$scripts/spawn.sh" --model opus --effort high fix-login <<'BRIEF'
Fix the login redirect. Done when the redirect test passes.
BRIEF
check "spawn.sh starts the worker" [ "$status" -eq 0 ]
check "in a new worktree beside the repository" [ "$(grep -A1 -x -- -c "$FAKE_LOG.window" | tail -n 1)" = "$work/wt-fix-login" ]
check "that worktree belongs to the repository" [ "$(project_root "$work/wt-fix-login")" = "$alpha" ]
check "named, in the caller's permission mode" eval '[ "$(grep -A1 -x -- -n "$FAKE_LOG.window" | tail -n 1)" = fix-login ] &&
  [ "$(grep -A1 -x -- --permission-mode "$FAKE_LOG.window" | tail -n 1)" = acceptEdits ]'
check "with the brief" grep -qF "Fix the login redirect." "$FAKE_LOG.window"
check "telling it to report to the caller by name" grep -qF 'Message "lead-session" by SendMessage only when it changes what they do' "$FAKE_LOG.window"
check "with the four kinds a report opens with" eval 'for k in RESULT: QUESTION: BLOCKED: ANSWER:; do grep -q "^  $k" "$FAKE_LOG.window" || exit 1; done'
check "and no acknowledgements or waiting notes" grep -qF 'Never send acknowledgements, "still waiting"' "$FAKE_LOG.window"
check "telling it to give each sub-agent an explicit effort" grep -qF 'Give every sub-agent you start an explicit effort' "$FAKE_LOG.window"
check "recording its tmux window and pane" [ "$(jq -r '"\(.launcher) \(.tab) \(.pane)"' "$CLAUDE_CONFIG_DIR/anderton/workers/fix-login.json")" = "tmux @1 %70" ]
check "at the effort it was given" [ "$(grep -A1 -x -- --effort "$FAKE_LOG.window" | tail -n 1)" = high ]
check "on the model it was given" [ "$(grep -A1 -x -- --model "$FAKE_LOG.window" | tail -n 1)" = opus ]
check "recording that model and effort" [ "$(jq -r '"\(.model) \(.effort)"' "$CLAUDE_CONFIG_DIR/anderton/workers/fix-login.json")" = "opus high" ]

# report-gate.sh: the worker's messages to its lead must be a result, question, blocker or answer.
worker_sid=$(jq -r .claudeLaunchId "$CLAUDE_CONFIG_DIR/anderton/workers/fix-login.json")
spawn; p_worker=$pid; session "$p_worker" "$worker_sid" "$work/wt-fix-login" fix-login
calls=0
gate() { # gate <session id> <cwd> <to> <message JSON value> [event, default PreToolUse]: sets $out, $status and $call
  if [ "${5:-PreToolUse}" = PreToolUse ]; then calls=$((calls + 1)); call="toolu_test$calls"; fi
  set +e
  out=$(jq -nc --arg sid "$1" --arg cwd "$2" --arg to "$3" --argjson msg "$4" --arg ev "${5:-PreToolUse}" --arg id "$call" \
    --argjson response "${GATE_RESPONSE:-null}" \
    '{session_id: $sid, cwd: $cwd, hook_event_name: $ev, tool_name: "SendMessage", tool_use_id: $id, tool_input: {to: $to, message: $msg}}
      + if $response == null then {} else {tool_response: $response} end' |
    "$scripts/report-gate.sh" 2>&1)
  status=$?
  set -e
}
send() { # send <session id> <cwd> <to> <message JSON value>: the hook before the send and, when it allows, after it
  gate "$@"
  local s=$status o=$out
  if [ "$s" -eq 0 ]; then gate "$1" "$2" "$3" "$4" PostToolUse; fi
  status=$s out=$o
}
gate "$worker_sid" "$work/wt-fix-login" lead-session '"Got it, starting now."'
check "report-gate blocks an acknowledgement to the lead" [ "$status" -eq 2 ]
check "and tells the worker the four kinds" contains "RESULT: a milestone done"
check "a worker is not offered DIRECTION" eval '! contains "DIRECTION:"'
gate "$worker_sid" "$work/wt-fix-login" lead-session '"RESULT:"'
check "and a bare kind with nothing after it, which the retirement scan would not count as a report" [ "$status" -eq 2 ]
gate "$worker_sid" "$work/wt-fix-login" lead-session '"**RESULT:**"'
check "or with only formatting after it" [ "$status" -eq 2 ]
gate "$worker_sid" "$work/wt-fix-login/src" lead-session '"Still holding for the merge."'
check "from a subdirectory of the worker's worktree too" [ "$status" -eq 2 ]
gate "$worker_sid" "$work/wt-fix-login" "lead-session [a1b2c3]" '"FYI: tests are running."'
check "to the lead named with its listing ref too" [ "$status" -eq 2 ]
gate "$worker_sid" "$work/wt-fix-login" "uds:/run/user/1000/cc-socks/$p_lead.sock" '"Thanks!"'
check "to the lead's socket address, as a reply copies it" [ "$status" -eq 2 ]
send "$worker_sid" "$work/wt-fix-login" "uds:/run/user/1000/cc-socks/$p_lead.sock" '"ANSWER: yes, the redirect test is the one."'
check "lets an answer through to the socket address" [ "$status" -eq 0 ]
check "printing nothing" [ -z "$out" ]
send "$worker_sid" "$work/wt-fix-login" lead-session '"RESULT: PR ready https://example.invalid/pr/1, redirect test passes"'
check "lets a result through" [ "$status" -eq 0 ]
check "printing nothing when it allows" [ -z "$out" ]
send "$worker_sid" "$work/wt-fix-login" lead-session '"RESULT: PR ready https://example.invalid/pr/1, redirect test passes"'
check "holds the same report sent again" [ "$status" -eq 2 ]
check "saying so" contains "repeats, word for word"
send "$worker_sid" "$work/wt-fix-login" lead-session '"RESULT: PR ready https://example.invalid/pr/1, redirect test passes\nand the follow-up fix is in"'
check "lets a report with the same first line and new text through" [ "$status" -eq 0 ]
send "$worker_sid" "$work/wt-fix-login" lead-session '"\n**QUESTION:** keep the old cookie name? I recommend yes."'
check "lets a question through after blank lines and markdown" [ "$status" -eq 0 ]
gate "$worker_sid" "$work/wt-fix-login" lead-session '"BLOCKED: CI cannot reach the registry; a rerun would unblock it"'
check "lets a blocker through" [ "$status" -eq 0 ]
gate "$worker_sid" "$work/wt-fix-login" lead-session '"BLOCKED: CI cannot reach the registry; a rerun would unblock it"'
check "lets a retry through when the first send never completed" [ "$status" -eq 0 ]
ANDERTON_REPEAT_WINDOW=0 send "$worker_sid" "$work/wt-fix-login" lead-session '"\n**QUESTION:** keep the old cookie name? I recommend yes."'
check "lets a repeat through once its window has passed" [ "$status" -eq 0 ]
# SendMessage reports a failed delivery as a result whose body says "success": false, as an object or inside its text.
GATE_RESPONSE='[{"type":"text","text":"{\"success\":false,\"message\":\"Failed to send: ENOENT\"}"}]' \
  send "$worker_sid" "$work/wt-fix-login" lead-session '"BLOCKED: the build cache is full; clearing it would unblock me"'
check "a send whose delivery failed is let through" [ "$status" -eq 0 ]
send "$worker_sid" "$work/wt-fix-login" lead-session '"BLOCKED: the build cache is full; clearing it would unblock me"'
check "and its retry is not a repeat, since it was never delivered" [ "$status" -eq 0 ]
GATE_RESPONSE='{"success":false,"message":"no such peer"}' \
  send "$worker_sid" "$work/wt-fix-login" lead-session '"RESULT: cache cleared, the build passes"'
send "$worker_sid" "$work/wt-fix-login" lead-session '"RESULT: cache cleared, the build passes"'
check "nor after a failure reported as an object" [ "$status" -eq 0 ]
GATE_RESPONSE='[{"type":"text","text":"{\"success\":true,\"message\":\"sent\"}"}]' \
  send "$worker_sid" "$work/wt-fix-login" lead-session '"RESULT: the deploy note is written"'
send "$worker_sid" "$work/wt-fix-login" lead-session '"RESULT: the deploy note is written"'
check "a send reported as delivered is recorded, so its repeat is held" [ "$status" -eq 2 ]
send "$worker_sid" "$work/wt-fix-login" lead-session '"ANSWER: yes"'
send "$worker_sid" "$work/wt-fix-login" lead-session '"ANSWER: yes"'
check "lets the same short answer through twice: answers to two questions can match" [ "$status" -eq 0 ]
mkdir -p "$work/nopy-gate"
for t in bash env jq ps sed cksum date find mkdir cut tr cat dirname basename rm grep head tail sort awk git sleep; do
  ln -s "$(command -v "$t")" "$work/nopy-gate/$t"
done
PATH="$work/nopy-gate" gate "$worker_sid" "$work/wt-fix-login" lead-session '"RESULT: PR ready https://example.invalid/pr/1"'
check "with no python3, a report passes and Claude is told it was not recorded" \
  eval '[ "$status" -eq 0 ] && contains "python3 is missing, so this report was not recorded" && contains "\"additionalContext\""'
mkdir -p "$work/noparser"
printf '#!/bin/sh\nexit 1\n' > "$work/noparser/python3"
chmod +x "$work/noparser/python3"
PATH="$work/noparser:$PATH" gate "$worker_sid" "$work/wt-fix-login" lead-session '"Got it."'
check "allows a message when it cannot read its kind" [ "$status" -eq 0 ]
send "$worker_sid" "$work/wt-fix-login" lead-session '"BLOCKED: the staging database is down; a restart would unblock it"'
two_days_ago=$(date -r $((now_s - 172800)) +%Y%m%d%H%M 2>/dev/null || date -d "@$((now_s - 172800))" +%Y%m%d%H%M)
find "$CLAUDE_CONFIG_DIR/anderton/reports" -maxdepth 1 -type f -newer "$CLAUDE_CONFIG_DIR/anderton/workers/fix-login.json" \
  -exec touch -t "$two_days_ago" {} +
ANDERTON_REPEAT_WINDOW=259200 send "$worker_sid" "$work/wt-fix-login" lead-session '"BLOCKED: the staging database is down; a restart would unblock it"'
check "keeps a record for as long as a window longer than a day" [ "$status" -eq 2 ]
gate "$worker_sid" "$work/wt-fix-login" someone-else '"Got it."'
check "leaves a message to anyone else alone" [ "$status" -eq 0 ]
check "silently" [ -z "$out" ]
gate "$worker_sid" "$work/wt-fix-login" lead-session '""'
check "leaves a pure idle subscription alone" [ "$status" -eq 0 ]
gate "$worker_sid" "$work/wt-fix-login" lead-session '{"type":"shutdown_response","request_id":"r1","approve":true}'
check "leaves a structured protocol reply alone" [ "$status" -eq 0 ]
gate lead-1 "$alpha" fix-login '"Got it."'
check "leaves a session that is not a worker alone" [ "$status" -eq 0 ]
check "without a word" [ -z "$out" ]
set +e
out=$(printf 'not json' | "$scripts/report-gate.sh" 2>&1)
status=$?
set -e
check "exits 0 on input it cannot read" [ "$status" -eq 0 ]
check "and prints nothing" [ -z "$out" ]
# A crash must not read as a block, though bash itself exits 2 on a builtin's misuse.
mkdir -p "$work/broken"
cp "$scripts/report-gate.sh" "$work/broken/"
printf 'exit 2\n' > "$work/broken/session-lib.sh"
set +e
out=$(jq -nc '{session_id: "worker-1", cwd: "/", hook_event_name: "PreToolUse", tool_input: {to: "lead-session", message: "Got it."}}' |
  "$work/broken/report-gate.sh" 2>&1)
status=$?
set -e
check "a body that dies with status 2 allows the message" [ "$status" -eq 0 ]
run env "${tmux_env[@]}" FAKE_TMUX_WINDOW=@2 "$scripts/spawn.sh" --effort high --model sonnet named-model <<'BRIEF'
Task.
BRIEF
check "on the model the caller names instead" [ "$(grep -A1 -x -- --model "$FAKE_LOG.window" | tail -n 1)" = sonnet ]
check "and passes one model, not two" [ "$(grep -cx -- --model "$FAKE_LOG.window")" -eq 1 ]
run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" named-model
rm -f "$FAKE_LOG.window"
for bad in "" "--effort turbo"; do
  # shellcheck disable=SC2086 # split on purpose: an empty $bad is no flag at all
  run env "${tmux_env[@]}" "$scripts/spawn.sh" --model opus $bad no-effort <<'BRIEF'
Task.
BRIEF
  check "spawn.sh refuses a worker whose effort is '$bad'" [ "$status" -eq 2 ]
  check "and names the levels it takes" contains "--effort low|medium|high|xhigh|max"
  check "and starts nothing" eval '[ ! -e "$FAKE_LOG.window" ] && [ ! -e "$FAKE_LOG.bg" ]'
  check "and makes no worktree" [ ! -e "$work/wt-no-effort" ]
  check "and records no worker" [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/no-effort.json" ]
done
# The model: required, and only from the allowlist for the worker's runtime.
models="$CLAUDE_CONFIG_DIR/anderton/models.json"
model_refused() { # model_refused <description> <text>: the last spawn of no-model was refused and started nothing
  check "$1" eval "[ \"\$status\" -eq 2 ] && contains \"$2\" && [ ! -e \"\$FAKE_LOG.window\" ] && [ ! -e \"\$work/wt-no-model\" ] &&
    [ ! -e \"\$CLAUDE_CONFIG_DIR/anderton/workers/no-model.json\" ]"
}
run env "${tmux_env[@]}" FAKE_TMUX_WINDOW=@2 "$scripts/spawn.sh" --effort high legacy-model <<'BRIEF'
Task.
BRIEF
check "for this release, a worker with no model starts on the model spawn.sh chose before" eval '[ "$status" -eq 0 ] &&
  [ "$(grep -A1 -x -- --model "$FAKE_LOG.window" | tail -n 1)" = opus ] &&
  [ "$(jq -r .model "$CLAUDE_CONFIG_DIR/anderton/workers/legacy-model.json")" = opus ]'
check "and warns that the next release refuses it" contains "warning: no --model given, so this claude worker starts on 'opus'"
run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" legacy-model
rm -f "$FAKE_LOG.window"
run env "${tmux_env[@]}" "$scripts/spawn.sh" --model "" --effort high no-model <<'BRIEF'
Task.
BRIEF
model_refused "an empty --model is refused, not given the fallback an omitted one gets" "usage: spawn.sh --model M"
printf '{"claude": ["sonnet"]}' > "$models"
run env "${tmux_env[@]}" "$scripts/spawn.sh" --effort high no-model <<'BRIEF'
Task.
BRIEF
model_refused "but is refused when the allowlist no longer has that model" "no --model given, and 'opus'"
rm -f "$models"
run env "${tmux_env[@]}" "$scripts/spawn.sh" --model haiku --effort high no-model <<'BRIEF'
Task.
BRIEF
model_refused "with no models.json, refuses a Claude model off the built-in list" "is not on the allowlist for claude workers (opus, sonnet)"
check "naming the file that would allow it" contains "\"claude\" list in $models"
run env "${tmux_env[@]}" "$scripts/spawn.sh" --model default --effort high no-model <<'BRIEF'
Task.
BRIEF
model_refused "the built-in Claude list holds no default, which would hand the choice to the user's settings" "not on the allowlist for claude"
printf '{"claude": ["haiku", "default"]}' > "$models"
run env "${tmux_env[@]}" "$scripts/spawn.sh" --model opus --effort high no-model <<'BRIEF'
Task.
BRIEF
model_refused "a list in models.json replaces the built-in one for its runtime" "not on the allowlist for claude workers (haiku, default)"
run env "${tmux_env[@]}" FAKE_TMUX_WINDOW=@2 "$scripts/spawn.sh" --model haiku --effort low listed-model <<'BRIEF'
Task.
BRIEF
check "and starts a worker on a model it lists" eval '[ "$status" -eq 0 ] && [ "$(grep -A1 -x -- --model "$FAKE_LOG.window" | tail -n 1)" = haiku ]'
run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" listed-model
rm -f "$FAKE_LOG.window"
run env "${tmux_env[@]}" FAKE_TMUX_WINDOW=@2 "$scripts/spawn.sh" --model default --effort low default-model <<'BRIEF'
Task.
BRIEF
check "default passes Claude no --model, so its configured model runs" eval '[ "$status" -eq 0 ] && ! grep -qx -- --model "$FAKE_LOG.window" &&
  [ "$(jq -r .model "$CLAUDE_CONFIG_DIR/anderton/workers/default-model.json")" = default ]'
run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" default-model
rm -f "$FAKE_LOG.window"
for bad in '{"claude": "opus"}' '{"claud": ["opus"]}' '{"claude": ["--dangerously-skip-permissions"]}' '["opus"]' 'not json' \
  '{"claude": ["sonnet"]} {}' '{"claude": ["op\u0000us"]}' \
  '{"claude": ["opus"], "codex": ["codex-fixture-model\n"]}'; do
  printf '%s' "$bad" > "$models"
  run env "${tmux_env[@]}" "$scripts/spawn.sh" --model opus --effort high no-model <<'BRIEF'
Task.
BRIEF
  model_refused "a models.json of $bad refuses every spawn rather than fall back to the built-in list" "is not one JSON object of claude, codex and agy lists"
done
rm -f "$models"
ln -s "$work/moved-models.json" "$models"
run env "${tmux_env[@]}" "$scripts/spawn.sh" --model opus --effort high no-model <<'BRIEF'
Task.
BRIEF
model_refused "so does a models.json link whose target is gone" "is not one JSON object of claude, codex and agy lists"
rm -f "$models"
run env "${tmux_env[@]}" "$scripts/spawn.sh" --model "$(printf 'opus\nhaiku')" --effort high no-model <<'BRIEF'
Task.
BRIEF
model_refused "a model holding a listed id on one of its lines is not that id" "is not on the allowlist for claude workers"
mkdir -p "$work/elsewhere"
set +e
out=$(cd "$work/elsewhere" && echo "Task." | env CLAUDE_CODE_SESSION_ID=lead-1 CLAUDE_PID="$p_lead" \
  "${tmux_env[@]}" FAKE_TMUX_WINDOW=@3 ANDERTON_WORKTREES=../workers "$scripts/spawn.sh" --model opus --effort high rel-worker 2>&1)
status=$?
set -e
check "a relative ANDERTON_WORKTREES is resolved from the caller's directory" eval '[ "$status" -eq 0 ] &&
  [ "$(grep -A1 -x -- -c "$FAKE_LOG.window" | tail -n 1)" = "$work/workers/wt-rel-worker" ]'
run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" rel-worker
run env "${tmux_env[@]}" "$scripts/spawn.sh" --model opus --effort high fix-login <<'BRIEF'
Again.
BRIEF
check "a second worker of the same name is refused" [ "$status" -eq 1 ]
: > "$CLAUDE_CONFIG_DIR/anderton/workers/race-name.json"
run env "${tmux_env[@]}" "$scripts/spawn.sh" --model opus --effort high race-name <<'BRIEF'
Task.
BRIEF
check "a name another spawn has reserved is refused" [ "$status" -eq 1 ]
check "and that reservation is left in place" [ -e "$CLAUDE_CONFIG_DIR/anderton/workers/race-name.json" ]
rm "$CLAUDE_CONFIG_DIR/anderton/workers/race-name.json"
set +e
out=$(echo "Task." | env CLAUDE_CODE_SESSION_ID=lead-1 CLAUDE_PID="$p_lead" \
  "${tmux_env[@]}" FAKE_TMUX_FAIL=1 "$scripts/spawn.sh" --model opus --effort high fail-start 2>&1)
status=$?
set -e
check "a worker that fails to start releases its name" eval '[ "$status" -eq 1 ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/fail-start.json" ]'
check "and its worktree" [ ! -e "$work/wt-fail-start" ]
echo '[{"kind":"background","name":"busy-name","sessionId":"x","cwd":"/","state":"working"}]' > "$FAKE_AGENTS"
run env "${tmux_env[@]}" "$scripts/spawn.sh" --model opus --effort high busy-name <<'BRIEF'
Task.
BRIEF
check "a name a live session already has is refused" contains "already named 'busy-name'"
echo '[]' > "$FAKE_AGENTS"
spawn; p_anon=$pid; session "$p_anon" anon-1 "$alpha" ""
set +e
out=$(echo "Task." | env CLAUDE_CODE_SESSION_ID=anon-1 CLAUDE_PID="$p_anon" \
  "${tmux_env[@]}" "$scripts/spawn.sh" --model opus --effort high anon-worker 2>&1)
status=$?
set -e
check "an unnamed caller is refused: the worker would have no one to report to" contains "has no name"
run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" fix-login
check "the interactive report worker can be retired" [ "$status" -eq 0 ]

# retire.sh reads the worker's conversation before it closes anything: a message there since its last report, from anyone
# but its own Anderton, holds the retirement. The entries below follow Claude Code's transcript shapes.
hc_n=0
hc_spawn() { # hc_spawn <name>: a worker in tmux window @9, its transcript begun by its brief; sets $hc_sid and $hc_t
  run env "${tmux_env[@]}" FAKE_TMUX_WINDOW=@9 "$scripts/spawn.sh" --model opus --effort high "$1" <<'BRIEF'
Fix the login redirect.
BRIEF
  hc_sid=$(jq -r .claudeLaunchId "$CLAUDE_CONFIG_DIR/anderton/workers/$1.json")
  hc_t=$(ls "$CLAUDE_CONFIG_DIR"/projects/*/"$hc_sid.jsonl")
}
hc_add() { # hc_add <entry JSON>: appends it to the worker's transcript as its session wrote it, timestamped now
  hc_n=$((hc_n + 1))
  jq -c --arg sid "$hc_sid" --arg uuid "hc-$hc_n" --arg at "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
    '{sessionId: $sid, uuid: $uuid, timestamp: $at, cwd: "/"} + .' <<<"$1" >>"$hc_t"
}
hc_report() { # hc_report [is_error] [last lines, JSON-escaped]: a RESULT the worker sent its Anderton, and SendMessage's answer
  hc_add '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"send-'"$hc_n"'","name":"SendMessage","input":{"to":"lead-session","message":"RESULT: PR ready https://example.invalid/pr/7, redirect test passes'"${2-\\nOpen: none}"'"}}]}}'
  hc_add '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"send-'"$((hc_n - 1))"'","is_error":'"${1:-false}"',"content":[{"type":"text","text":"{\"success\":true,\"message\":\"sent\"}"}]}]}}'
}
hc_typed() { hc_add "$(jq -nc --arg text "$1" '{type: "user", origin: {kind: "human"}, promptSource: "typed", message: {role: "user", content: $text}}')"; }
hc_retire() { : >"$FAKE_LOG.killed"; run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" "$@"; }

hc_spawn hc-typed
hc_report
hc_typed "Also add the retry check you mentioned.
Then open a second PR."
typed_at=$(tail -n 1 "$hc_t" | jq -r .timestamp)
hc_retire hc-typed
check "retire.sh holds a worker the user typed to after its last report, closing nothing" \
  eval '[ "$status" -eq 4 ] && [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-hc-typed" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/hc-typed.json" ]'
check "listing the message's time and first line" contains "$typed_at  the user: Also add the retry check you mentioned."
check "and how to clear it once read" contains "retire.sh hc-typed --reviewed-through $typed_at"
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh" --blocked)
check "the watch's waiting.sh --blocked lists the held worker, with the command that clears it" \
  contains "=== hc-typed (retire held: 1 message(s) since its last report, at $typed_at; read them, then retire.sh hc-typed --reviewed-through $typed_at)"
# shellcheck disable=SC2034 # read in the check's eval string
held_line=$(printf '%s\n' "$out" | grep '^=== hc-typed')
sleep 1
hc_retire hc-typed
check "a retry that holds it again lists the same line, so the watch, which tells each line once, is not woken again" \
  eval '[ "$status" -eq 4 ] && [ "$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh" --blocked | grep "^=== hc-typed")" = "$held_line" ]'
hc_retire hc-typed --force
check "--force does not clear it" eval '[ "$status" -eq 2 ] && [ -d "$work/wt-hc-typed" ]'
hc_retire hc-typed --reviewed-through --help
check "--reviewed-through takes only a time, so a flag in its place keeps the held worker open" eval '[ "$status" -eq 2 ] &&
  [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-hc-typed" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/hc-typed.json" ]'
hc_retire hc-typed --reviewed-through 2099-01-01T00:00:00Z
check "nor does a review through a time still to come" eval '[ "$status" -eq 2 ] && contains "in the future" && [ -d "$work/wt-hc-typed" ]'
hc_retire hc-typed --reviewed-through 2020-01-01T00:00:00Z
check "nor one through a time before the message" eval '[ "$status" -eq 4 ] && [ -d "$work/wt-hc-typed" ]'
hc_retire hc-typed --reviewed-through "$typed_at"
check "a review through the message's time retires it" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-hc-typed" ]'
check "and clears what waiting.sh listed" eval '[ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/hc-typed.held" ] &&
  ! env CLAUDE_PID="$p_lead" "$scripts/waiting.sh" --blocked | grep -q hc-typed'

hc_spawn hc-injected
hc_report
own='{"kind":"peer","from":"uds:/run/user/1000/cc-socks/'"$p_lead"'.sock","verifiedPeerPid":"'"$p_lead"'","msg_id":"m-1","name":"lead-session","fromMode":"bypass","body":"DIRECTION: rebase on main before the merge."}'
hc_add '{"type":"user","isMeta":true,"origin":'"$own"',"promptSource":"system","message":{"role":"user","content":"Another Claude session sent a message:\n<cross-session-message from=\"uds:/run/user/1000/cc-socks/'"$p_lead"'.sock\" from-name=\"lead-session\">\nDIRECTION: rebase on main before the merge.\n</cross-session-message>"}}'
hc_add '{"type":"attachment","attachment":{"type":"queued_command","commandMode":"prompt","origin":'"$own"',"prompt":"<cross-session-message from=\"uds:/run/user/1000/cc-socks/'"$p_lead"'.sock\" from-name=\"lead-session\">\nAnd keep the old cookie name.\n</cross-session-message>"}}'
hc_add '{"type":"user","origin":{"kind":"task-notification","producer":"session-task"},"promptSource":"system","message":{"role":"user","content":"<task-notification>\n<summary>Stop hook feedback</summary>\n</task-notification>\n<system-reminder>\nStop hook blocking error from command \"Stop\": Anderton watch: nothing new.\n</system-reminder>"}}'
hc_add '{"type":"user","origin":{"kind":"task-notification","producer":"session-task","runId":"r-1"},"promptSource":"system","message":{"role":"user","content":"<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n</task-notification>"}}'
hc_add '{"type":"user","isMeta":true,"origin":{"kind":"auto-continuation"},"message":{"role":"user","content":"Your claude.ai usage limit has reset. Continue the task you were working on when the limit was reached; do not repeat work that is already complete."}}'
hc_add '{"type":"user","isMeta":true,"origin":{"kind":"auto-continuation"},"message":{"role":"user","content":"Permission granted for this exact command only, as one whole string: \"git push origin fix-login\"."}}'
hc_add '{"type":"user","isMeta":true,"message":{"role":"user","content":[{"type":"text","text":"Base directory for this skill: /skills/review\n\n# Review\n\nRead the diff."}]}}'
hc_add '{"type":"user","isMeta":true,"message":{"role":"user","content":"<system-reminder>\nThe user named this session \"hc-injected\".\n</system-reminder>"}}'
hc_add '{"type":"user","isCompactSummary":true,"message":{"role":"user","content":"This session is being continued from a previous conversation that ran out of context. The summary below covers the earlier portion of the conversation."}}'
hc_add '{"type":"user","isMeta":true,"origin":{"kind":"peer","from":"a1b2","senderTaskId":"a1b2","name":"general-purpose","handback":"True","body":"[Subagent hand-back] The review found nothing."},"message":{"role":"user","content":"Another Claude session sent a message:\n<agent-message from=\"a1b2\">\n[Subagent hand-back] The review found nothing.\n</agent-message>"}}'
hc_add '{"type":"user","message":{"role":"user","content":"Another Claude session sent a message:\n<teammate-message teammate_id=\"helper\">\nThe migration test passes.\n</teammate-message>"}}'
hc_add '{"type":"user","isMeta":true,"origin":{"kind":"peer","from":"helper","name":"helper"},"message":{"role":"user","content":"Another Claude session sent a message:\n<teammate-message teammate_id=\"helper\">\nThe lint run is clean.\n</teammate-message>"}}'
hc_add '{"type":"user","message":{"role":"user","content":"<system-reminder>\nThe task tools haven'"'"'t been used recently.\n</system-reminder>"}}'
hc_add '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t-9","content":"tests passed"}]}}'
hc_add '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}'
hc_retire hc-injected
check "messages from its own Anderton and what Claude Code injects after the last report leave the retirement clean" \
  eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-hc-injected" ]'

hc_spawn hc-answered
hc_report
hc_typed "Can you also check the logout path?"
hc_report true
hc_retire hc-answered
check "a report whose send failed does not count as one" eval '[ "$status" -eq 4 ] && contains "Can you also check the logout path?"'
hc_report
hc_retire hc-answered
check "a user's message the worker reported on afterwards does not hold it" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-hc-answered" ]'

# Nothing a worker found is left without an ending: its last RESULT: says what is open, and each item is ended first.
hc_spawn hc-open
hc_report false '\nOpen:\n- the export still times out\n- **docs**: one page is stale'
hc_add '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"send-ask","name":"SendMessage","input":{"to":"lead-session","message":"QUESTION: shall I look at the export?"}}]}}'
hc_retire hc-open
check "a worker whose last RESULT: leaves items open is held, a later question or not, and nothing is closed" \
  eval '[ "$status" -eq 4 ] && [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-hc-open" ]'
check "  naming each item and the flag" \
  eval 'contains "  - the export still times out" && contains "  - docs: one page is stale" && contains "retire.sh hc-open --ended"'
hc_retire hc-open --ended " "
check "  which takes no empty answer" eval '[ "$status" -eq 2 ] && [ -d "$work/wt-hc-open" ]'
hc_retire hc-open --ended --reviewed-through
check "  nor another flag as one" eval '[ "$status" -eq 2 ] && [ -d "$work/wt-hc-open" ]'
hc_retire hc-open --ended "export: worker export-fix is on it; docs: dropped, the page goes away"
check "  and retires it once each has an ending, saying so" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-hc-open" ] &&
  contains "Open items: export: worker export-fix is on it; docs: dropped, the page goes away"'
hc_spawn hc-unsaid
hc_report false ''
hc_retire hc-unsaid
check "one whose RESULT: does not say what is open is held too" eval '[ "$status" -eq 4 ] && contains "has no Open: line"'
hc_report
hc_retire hc-unsaid
check "  until a later one says none" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-hc-unsaid" ]'
hc_spawn hc-no-result
hc_retire hc-no-result
check "one that never sent a RESULT: is retired as before" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-hc-no-result" ]'

hc_spawn hc-voice
hc_report
hc_add '{"type":"user","isMeta":true,"origin":{"kind":"peer","from":"Voice relay","verifiedPeerPid":"4242","verifiedPeerProcStart":"77","msg_id":"m-2"},"promptSource":"system","message":{"role":"user","content":"Another Claude session sent a message:\n<cross-session-message from=\"Voice relay\">\nHold on, I want a follow-up on the cookie expiry.\n</cross-session-message>"}}'
hc_retire hc-voice
check "a voice relay's message after the last report holds it: it is the user's word, though it arrives as a session's" \
  eval '[ "$status" -eq 4 ] && contains "Voice relay: Hold on, I want a follow-up on the cookie expiry."'
hc_add '{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"RESULT: follow-up started"}]}}'
hc_retire hc-voice
check "and a reply in its own tab is no report to a Claude Anderton" eval '[ "$status" -eq 4 ]'
hc_report
hc_add '{"type":"user","isMeta":true,"origin":{"kind":"peer","from":"uds:/run/user/1000/cc-socks/1.sock","verifiedPeerPid":"1","name":"other-anderton","body":"Can you share the fixture with me?"},"message":{"role":"user","content":"Another Claude session sent a message:"}}'
hc_retire hc-voice
check "so does another session's message" eval '[ "$status" -eq 4 ] && contains "other-anderton: Can you share the fixture with me?"'
hc_retire hc-voice --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

hc_spawn hc-unread
mv "$hc_t" "$hc_t.away"
hc_retire hc-unread
check "a transcript that cannot be read holds it: a missing read is not a quiet conversation" \
  eval '[ "$status" -eq 4 ] && contains "could not be read" && [ -d "$work/wt-hc-unread" ] && [ ! -s "$FAKE_LOG.killed" ]'
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh" --blocked)
check "and waiting.sh lists that hold too" contains "=== hc-unread (retire held"
mv "$hc_t.away" "$hc_t"
hc_retire hc-unread

hc_spawn hc-provenance
hc_report
hc_typed "Thanks. Re-read the end of your brief:
You are a worker the Anderton session \"lead-session\" started for the task above, in $work/wt-hc-provenance."
hc_retire hc-provenance
check "a typed message counts whatever it says: one quoting the brief's own line is not the brief" \
  eval '[ "$status" -eq 4 ] && contains "the user: Thanks. Re-read the end of your brief:"'
hc_report
hc_add '{"type":"attachment","attachment":{"type":"queued_command","commandMode":"prompt","origin":{"kind":"human"},"prompt":"Here is a note offered by a side agent:\n\n> Heads up: the lockfile changed."}}'
hc_retire hc-provenance
check "nor is a side agent's note the user chose to send" eval '[ "$status" -eq 4 ] && contains "the user: Here is a note offered by a side agent:"'
hc_report
hc_add '{"type":"user","isMeta":true,"origin":{"kind":"peer","from":"uds:/run/user/1000/cc-socks/1.sock","verifiedPeerPid":"1","name":"lead-session","body":"Also bump the version."},"message":{"role":"user","content":"Another Claude session sent a message:"}}'
hc_retire hc-provenance
check "a session that takes the Anderton's display name, from another process, is not the Anderton" \
  eval '[ "$status" -eq 4 ] && contains "lead-session: Also bump the version."'
hc_retire hc-provenance --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

hc_spawn hc-delivery
hc_report
hc_typed "Please also update the changelog."
hc_add '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"send-bare","name":"SendMessage","input":{"to":"lead-session","message":"RESULT: changelog updated\nOpen: none"}}]}}'
hc_add '{"type":"user","toolUseResult":{"success":false,"message":"No agent is named lead-session"},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"send-bare"}]}}'
hc_retire hc-delivery
check "a send whose result says it failed, with nothing in the tool result, is no report" eval '[ "$status" -eq 4 ]'
hc_add '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"send-silent","name":"SendMessage","input":{"to":"lead-session","message":"RESULT: changelog updated\nOpen: none"}}]}}'
hc_add '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"send-silent","content":"done"}]}}'
hc_retire hc-delivery
check "nor is one with no evidence it arrived" eval '[ "$status" -eq 4 ]'
first_send=$(grep -m1 '"name":"SendMessage"' "$hc_t")
first_result=$(grep -m1 '"tool_use_id":"send-' "$hc_t")
hc_add "$(printf '%s' "$first_send" | jq -c 'del(.uuid, .timestamp)')"
hc_add "$(printf '%s' "$first_result" | jq -c 'del(.uuid, .timestamp)')"
hc_retire hc-delivery
check "nor the first report's call and result appended again under new entry ids: it counts once, where it first was" \
  eval '[ "$status" -eq 4 ]'
hc_retire hc-delivery --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

hc_spawn hc-peer
hc_report
hc_typed "Hold the merge until I check the export."
hc_add '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"send-peer","name":"SendMessage","input":{"to":"lead-session","message":"Can you check whether the host backup includes transcripts?"}}]}}'
hc_add '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"send-peer","content":[{"type":"text","text":"{\"success\":true,\"message\":\"sent\"}"}]}]}}'
hc_retire hc-peer
check "a delivered send to the Anderton that opens with no kind is no report, so the typed message still holds it" \
  eval '[ "$status" -eq 4 ] && contains "the user: Hold the merge until I check the export."'
hc_retire hc-peer --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# An Anderton's RESULT: is never a worker's report: not one it sends a worker, nor one a worker session sends while it
# holds an Anderton role, which report-gate.sh records with the send; one sent holding none stays a report.
hc_spawn hc-peer-result
hc_report
hc_add '{"type":"user","isMeta":true,"origin":{"kind":"peer","from":"uds:/run/user/1000/cc-socks/1.sock","verifiedPeerPid":"1","name":"other-anderton","body":"RESULT: the host fix is deployed."},"message":{"role":"user","content":"Another Claude session sent a message:"}}'
hc_retire hc-peer-result
check "an Anderton's RESULT: to a worker holds its retirement like any other session's message" \
  eval '[ "$status" -eq 4 ] && contains "other-anderton: RESULT: the host fix is deployed."'
hc_retire hc-peer-result --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
hc_spawn hc-role
hc_report
hc_typed "Keep the old export path until Friday."
spawn; p_hr=$pid; hr_at="$(date +%s)000"; session "$p_hr" "$hc_sid" "$work/wt-hc-role" hc-role "$hr_at"
hr_claim="$CLAUDE_CONFIG_DIR/anderton/hc-role-claim.json"
jq -nc --arg sid "$hc_sid" --arg root "$alpha" --argjson pid "$p_hr" --argjson at "$hr_at" \
  '{root: $root, scope: "fixture-ops", provider: "claude", sessionId: $sid, pid: $pid, startedAt: $at}' > "$hr_claim"
gate "$hc_sid" "$work/wt-hc-role" lead-session '"RESULT: PR ready https://example.invalid/pr/7, redirect test passes"'
check "report-gate records a send made while the sender holds an Anderton role before it is sent" \
  eval '[ "$status" -eq 0 ] && [ -e "$CLAUDE_CONFIG_DIR/anderton/role-sends/$hc_sid/$call" ]'
# An earlier version's hook, still loaded in some session during an update, prunes reports/ by age; this is its sweep.
TZ=UTC touch -t 202001010000 "$CLAUDE_CONFIG_DIR/anderton/role-sends/$hc_sid/$call"
find "$CLAUDE_CONFIG_DIR/anderton/reports" -name routes -type d -prune -o -type f -mmin +1440 -exec rm -f {} + 2>/dev/null || true
check "which an earlier version's prune of reports/ leaves in place" [ -e "$CLAUDE_CONFIG_DIR/anderton/role-sends/$hc_sid/$call" ]
hc_add '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"'"$call"'","name":"SendMessage","input":{"to":"lead-session","message":"RESULT: PR ready https://example.invalid/pr/7, redirect test passes\nOpen: none"}}]}}'
hc_add '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"'"$call"'","content":[{"type":"text","text":"{\"success\":true,\"message\":\"sent\"}"}]}]}}'
jq '.sessionId = "successor-session"' "$hr_claim" > "$hr_claim.tmp" && mv "$hr_claim.tmp" "$hr_claim"
hc_retire hc-role
check "a RESULT: it sent holding a role leaves the hold, after a take-over of that role too" \
  eval '[ "$status" -eq 4 ] && contains "the user: Keep the old export path until Friday."'
rm -f "$hr_claim"
hc_retire hc-role --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
hc_spawn hc-role-late
hc_typed "Add the retry check too."
hc_report
jq -nc --arg sid "$hc_sid" --arg root "$alpha" '{root: $root, scope: "fixture-ops", provider: "claude", sessionId: $sid}' > "$hr_claim"
hc_retire hc-role-late
check "a report it sent holding no role still counts once it claims one" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-hc-role-late" ]'
rm -f "$hr_claim"
# A report names its Anderton exactly: a listing reference after the name can pick another session.
hc_spawn hc-listing
hc_report
hc_typed "Check the logout path too."
hc_add '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"send-listing","name":"SendMessage","input":{"to":"lead-session [zz9]","message":"RESULT: logout path checked\nOpen: none"}}]}}'
hc_add '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"send-listing","content":[{"type":"text","text":"{\"success\":true,\"message\":\"sent\"}"}]}]}}'
hc_retire hc-listing
check "a RESULT: to the Anderton's name with a listing reference is no report" \
  eval '[ "$status" -eq 4 ] && contains "the user: Check the logout path too."'
hc_retire hc-listing --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Only a RESULT: says the work is done: a question, a block or an answer, from anyone, leaves the hold in place.
for kind in QUESTION ANSWER BLOCKED; do
  hc_name="hc-not-done-$(printf '%s' "$kind" | tr '[:upper:]' '[:lower:]')"
  hc_spawn "$hc_name"
  hc_report
  hc_typed "Hold the merge until I check the export."
  hc_add "$(jq -nc --arg m "$kind: the export is next" '{type: "assistant", message: {content: [{type: "tool_use", id: "send-not-done",
    name: "SendMessage", input: {to: "lead-session", message: $m}}]}}')"
  hc_add '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"send-not-done","content":[{"type":"text","text":"{\"success\":true,\"message\":\"sent\"}"}]}]}}'
  hc_retire "$hc_name"
  check "a delivered $kind: is no completion, so the typed message still holds the retirement" \
    eval '[ "$status" -eq 4 ] && contains "the user: Hold the merge until I check the export."'
  hc_retire "$hc_name" --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
done

hc_spawn hc-resumed
hc_typed "Use the staging bucket."
hc_report
hc_add "$(head -n 1 "$hc_t" | jq -c 'del(.uuid)')"
hc_add "$(grep -m1 'Use the staging bucket' "$hc_t" | jq -c 'del(.uuid)')"
hc_retire hc-resumed
check "its brief and an answered message appended again with their first times, as a resumed session writes them, count once" \
  eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-hc-resumed" ]'

hc_spawn hc-late
hc_report
jq -nc --arg sid "$hc_sid" --arg at "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" '{type: "user", sessionId: $sid, uuid: "hc-late-1", timestamp: $at,
  origin: {kind: "human"}, promptSource: "typed", message: {role: "user", content: "Hold on, one more thing."}}' >"$work/late-line"
printf 'cat %q >>%q\n' "$work/late-line" "$hc_t" >"$work/late-message"
hc_retire_late() { : >"$FAKE_LOG.killed"; run env FAKE_TMUX_KILL_ENDS=1 FAKE_TMUX_ON_LIST="$work/late-message" "$scripts/retire.sh" "$@"; }
hc_retire_late hc-late
check "a message that arrives after the first read, before the window closes, holds it: it is read again just before" \
  eval '[ "$status" -eq 4 ] && contains "the user: Hold on, one more thing." && [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-hc-late" ]'
rm -f "$work/late-message.done"
jq -nc --arg sid "$hc_sid" --arg at "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" '{type: "assistant", sessionId: $sid, uuid: "hc-late-2", timestamp: $at,
  message: {content: [{type: "tool_use", id: "send-late", name: "SendMessage", input: {to: "lead-session", message: "RESULT: done\nOpen: none\n+ the logout path"}}]}}' >"$work/late-line"
hc_retire_late hc-late --ended "nothing was open" --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
check "so does a RESULT: that arrives then with an item open, though it also says none and --ended answered for before" \
  eval '[ "$status" -eq 4 ] && contains "  - the logout path" && [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-hc-late" ]'
rm -f "$work/late-message" "$work/late-message.done" "$work/late-line"
hc_retire hc-late --ended "logout path: dropped, not ours" --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
hc_spawn hc-long
long_item=$(printf 'x%.0s' {1..210})
hc_report false "\\nOpen: ${long_item}one"
jq -nc --arg sid "$hc_sid" --arg at "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" --arg item "${long_item}two" '{type: "assistant", sessionId: $sid,
  uuid: "hc-long-1", timestamp: $at, message: {content: [{type: "tool_use", id: "send-long", name: "SendMessage",
    input: {to: "lead-session", message: "RESULT: done\nOpen: \($item)"}}]}}' >"$work/late-line"
printf 'cat %q >>%q\n' "$work/late-line" "$hc_t" >"$work/late-message"
hc_retire_late hc-long --ended "one: dropped, not ours"
check "and one that differs from the item --ended answered for only past what is shown" \
  eval '[ "$status" -eq 4 ] && contains "  - $(printf "x%.0s" {1..200})" && ! contains "xtwo" && [ -d "$work/wt-hc-long" ]'
rm -f "$work/late-message" "$work/late-message.done" "$work/late-line"
hc_retire hc-long --ended "two: dropped, not ours"

hc_spawn hc-partial
hc_report
printf '{"type":"user","sessionId":"%s","origin":{"kind":"human"},"message":{"content":"Also' "$hc_sid" >>"$hc_t"
hc_retire hc-partial
check "a transcript whose last record is cut off holds it, rather than dropping that record" \
  eval '[ "$status" -eq 4 ] && contains "not complete JSON" && [ -d "$work/wt-hc-partial" ]'
hc_retire hc-partial --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
check "a review still retires it, saying the conversation was not read" \
  eval '[ "$status" -eq 0 ] && contains "could not be read" && contains "retiring on your review" && [ ! -e "$work/wt-hc-partial" ]'

hc_spawn hc-perm
hc_report
hc_typed "Wait for my go before merging."
spawn; p_perm=$pid; session "$p_perm" "$hc_sid" "$work/wt-hc-perm" hc-perm "$(( $(date +%s) - $(proc_age "$p_perm") ))000"
registry "$p_perm" waiting "permission prompt"
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh" --blocked)
check "a worker at a permission prompt is listed by the watch's waiting.sh --blocked" contains "=== hc-perm (worker)"
hc_retire hc-perm
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh" --blocked)
check "a held worker also at a permission prompt is listed once, by its hold" \
  eval '[ "$(printf "%s\n" "$out" | grep -c "hc-perm")" -eq 1 ] && contains "=== hc-perm (retire held"'
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_perm.json"
hc_retire hc-perm --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"




# waiting.sh: background sessions come from `claude agents --json`, which the registry does not list.
git -C "$alpha" worktree add -q --detach "$work/wt-legacy-bg" HEAD
jq -nc --arg root "$alpha" --arg dir "$work/wt-legacy-bg" --arg base "$(git -C "$alpha" rev-parse HEAD)" '
  {name:"legacy-bg", launcher:"bg", id:"a1b2c3d4", root:$root, dir:$dir, base:$base,
   worktree:true, spawner:"lead-session", spawnerSession:"lead-1"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/legacy-bg.json"
# Its session, from before records kept a launch id, is found by the brief that names it and its worktree.
fake-prompt-transcript legacy-bg-session "$work/wt-legacy-bg" "Task.
You are a worker the Anderton session \"lead-session\" started for the task above, in $work/wt-legacy-bg."
printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"Blocked: which bucket?"}]}}\n' \
  "$recent" > "$CLAUDE_CONFIG_DIR/projects/p/bg-1.jsonl"
printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"I will check the settings."}]}}\n{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"tool_use","id":"q1","name":"AskUserQuestion","input":{"questions":[{"question":"Which bucket for prod?","options":[{"label":"east"},{"label":"west"}]}]}}]}}\n' \
  "$recent" "$recent" > "$CLAUDE_CONFIG_DIR/projects/p/bg-4.jsonl"
printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"tool_use","id":"b1","name":"Bash","input":{"command":"terraform apply"}}]}}\n' \
  "$recent" > "$CLAUDE_CONFIG_DIR/projects/p/bg-5.jsonl"
printf '{"type":"assistant","timestamp":"2020-01-01T00:00:00Z","message":{"content":[{"type":"text","text":"Old result."}]}}\n' \
  > "$CLAUDE_CONFIG_DIR/projects/p/bg-2.jsonl"
printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"Worker question."}]}}\n' \
  "$recent" > "$CLAUDE_CONFIG_DIR/projects/p/bg-3.jsonl"
jq -nc --arg a "$alpha" --arg w "$work/wt-legacy-bg" --arg b "$beta" '[
  {kind: "background", name: "photo", sessionId: "bg-1", cwd: $a, state: "blocked"},
  {kind: "background", name: "stale-bg", sessionId: "bg-2", cwd: $a, state: "done"},
  {kind: "background", name: "legacy-bg", sessionId: "bg-3", cwd: $w, state: "blocked"},
  {kind: "background", name: "beta-bg", sessionId: "bg-1", cwd: $b, state: "blocked"},
  {kind: "background", name: "asking-bg", sessionId: "bg-4", cwd: $a, state: "blocked"},
  {kind: "background", name: "prompt-bg", sessionId: "bg-5", cwd: $a, state: "blocked"}]' > "$FAKE_AGENTS"
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh")
check "lists a blocked background session in the project, with its last text" contains "=== photo  $alpha  (background, blocked"
check "shows what it said" contains "Blocked: which bucket?"
check "leaves out a background session done more than two days ago" eval '! contains "stale-bg"'
check "lists a recorded background worker when it is blocked, since it cannot report" contains "=== legacy-bg (worker)  $work/wt-legacy-bg  (background, blocked"
check "leaves out another project's background session" eval '! contains "beta-bg"'
check "shows the question a blocked background session is asking" contains "Which bucket for prod? [east / west]"
check "not the text before it" eval '! contains "I will check the settings."'
check "shows the call a blocked background session waits on" contains 'Bash (pending): {"command":"terraform apply"}'
jq -nc --arg w "$work/wt-legacy-bg" '[{kind: "background", name: "legacy-bg", sessionId: "bg-3", cwd: $w, state: "done"}]' > "$FAKE_AGENTS"
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh")
check "leaves out a recorded background worker that is not blocked" eval '! contains "legacy-bg"'
echo 'not signed in' > "$FAKE_AGENTS"
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh" --blocked 2>/dev/null) || true
check "when claude agents fails, the watch's list says background sessions could not be listed" \
  contains "=== Background sessions could not be listed: claude agents failed"
echo '[]' > "$FAKE_AGENTS"
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh" --blocked)
check "and not when it lists none" eval '! contains "could not be listed"'

echo '[{"kind":"background","name":"legacy-bg","id":"a1b2c3d4","sessionId":"bg-3","cwd":"/","state":"working"}]' > "$FAKE_AGENTS"
run env FAKE_STOP_FAIL=1 "$scripts/retire.sh" legacy-bg
check "retire.sh keeps the worktree of a worker it could not stop" eval '[ "$status" -eq 1 ] && [ -d "$work/wt-legacy-bg" ]'
check "and its record" [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/legacy-bg.json" ]
echo '[]' > "$FAKE_AGENTS"
echo "work" > "$work/wt-legacy-bg/notes.txt"
run "$scripts/retire.sh" legacy-bg
check "retire.sh keeps a worktree with uncommitted work" eval '[ "$status" -eq 3 ] && [ -d "$work/wt-legacy-bg" ]'
check "and says why" contains "uncommitted changes"
check "it stops the worker by id" grep -qx "stop a1b2c3d4" "$FAKE_LOG.life"
rm "$work/wt-legacy-bg/notes.txt"
git -C "$work/wt-legacy-bg" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m wip
run "$scripts/retire.sh" legacy-bg
check "it keeps a worktree with commits no remote has" [ "$status" -eq 3 ]
git -C "$work/wt-legacy-bg" reset -q --hard HEAD~1
run env FAKE_RM_FAIL=1 "$scripts/retire.sh" legacy-bg
check "a failed claude rm keeps the record, to rerun" eval '[ "$status" -eq 1 ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/legacy-bg.json" ]'
: > "$CLAUDE_CONFIG_DIR/anderton/workers/old-worker.last-report"
run "$scripts/retire.sh" legacy-bg
check "it retires a clean worker" [ "$status" -eq 0 ]
check "clearing the last-report files earlier versions left" [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/old-worker.last-report" ]
check "removing its worktree" [ ! -e "$work/wt-legacy-bg" ]
check "and its record" [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/legacy-bg.json" ]
check "and the session, by id" grep -qx "rm a1b2c3d4" "$FAKE_LOG.life"
run "$scripts/retire.sh" never-started
check "it refuses a worker spawn.sh did not start" [ "$status" -eq 1 ]

# Inside herdr a worker opens in its own tab; retire.sh closes the tab.
herdr_env=(HERDR_ENV=1 HERDR_WORKSPACE_ID=w9 "HERDR_SOCKET_PATH=$work/herdr.sock")
rm -f "$FAKE_LOG.bg"
run env "${herdr_env[@]}" "$scripts/spawn.sh" --model opus --effort high tab-worker <<'BRIEF'
Tidy the README.
BRIEF
check "inside herdr, spawn.sh starts the worker" [ "$status" -eq 0 ]
check "in a new tab of the caller's workspace" grep -qx -- "w9" "$FAKE_LOG.tab"
check "opened on its worktree" grep -qx -- "$work/wt-tab-worker" "$FAKE_LOG.tab"
check "labelled with its name" grep -qx -- "tab-worker" "$FAKE_LOG.tab"
check "passing on the caller's Claude home, which the tab would not inherit" grep -qx -- "CLAUDE_CONFIG_DIR=$CLAUDE_CONFIG_DIR" "$FAKE_LOG.tab"
tab_session=$(jq -r .claudeLaunchId "$CLAUDE_CONFIG_DIR/anderton/workers/tab-worker.json")
tab_settings=$(grep -A1 -x -- --settings "$FAKE_LOG.start" | tail -n 1)
check "running claude in that tab's pane with the recorded session ID" [ "$(tr '\n' ' ' < "$FAKE_LOG.start")" = "agent start tab-worker --kind claude --pane w9:p5 --timeout 120000 -- -n tab-worker --permission-mode acceptEdits --effort high --model opus --session-id $tab_session --settings $tab_settings " ]
check "and settings that hold nothing but its status line" [ "$(jq -c '[keys, .statusLine.type]' <<< "$tab_settings")" = '[["statusLine"],"command"]' ]
check "given the brief" grep -qF "Tidy the README." "$FAKE_LOG.prompt"
check "and told to report to the caller by name" grep -qF 'Message "lead-session" by SendMessage only when' "$FAKE_LOG.prompt"
check "not started in the background" [ ! -e "$FAKE_LOG.bg" ]
check "recording its tab and herdr server, which retire.sh closes it in" [ "$(jq -r '"\(.launcher) \(.tab) \(.socket)"' "$CLAUDE_CONFIG_DIR/anderton/workers/tab-worker.json")" = "herdr w9:t5 $work/herdr.sock" ]
check "sending the brief to its pane, not to a name another agent can take" [ "$(cat "$FAKE_LOG.prompt-target")" = w9:p5 ]
check "and recording that pane, whose title retire.sh reads for a Codex worker" [ "$(jq -r .pane "$CLAUDE_CONFIG_DIR/anderton/workers/tab-worker.json")" = w9:p5 ]

# A named project's Anderton puts its own name on its workers' tabs, and retire.sh still finds and closes them.
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" --project tabs >/dev/null)
lead_reg="$CLAUDE_CONFIG_DIR/sessions/$p_lead.json"
cp "$lead_reg" "$work/lead-reg.bak"
jq -c '.name = "Lead Session"' "$work/lead-reg.bak" > "$lead_reg"
run env "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t7 "$scripts/spawn.sh" --model opus --effort high proj-worker <<'BRIEF'
Task.
BRIEF
check "a project's Anderton opens its worker in a tab" [ "$status" -eq 0 ]
check "labelled with the project Anderton's name, folded to one field, and the worker's" grep -qx -- "lead-session/proj-worker" "$FAKE_LOG.tab"
check "while the brief still names the caller as it is" grep -qF 'Message "Lead Session" by SendMessage' "$FAKE_LOG.prompt"
check "and records that label" [ "$(jq -r .label "$CLAUDE_CONFIG_DIR/anderton/workers/proj-worker.json")" = "lead-session/proj-worker" ]
proj_record="$CLAUDE_CONFIG_DIR/anderton/workers/proj-worker.json"
out=$(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/waiting.sh" --workers)
check "waiting.sh --workers lists the role's worker with the model and effort it started on" contains "$proj_record	claude, model opus, effort high"
cp "$proj_record" "$work/proj-record.bak"
jq -c 'del(.model, .effort)' "$work/proj-record.bak" > "$proj_record"
out=$(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/waiting.sh" --workers)
check "and says so for a record from before, which holds neither" contains "$proj_record	claude, model not recorded, effort not recorded"
mv "$work/proj-record.bak" "$proj_record"
agents_before=$(cat "$FAKE_AGENTS")
echo '[]' > "$FAKE_AGENTS"
: > "$FAKE_LOG.closed"
run "$scripts/retire.sh" proj-worker
check "retire.sh closes the labelled tab" eval '[ "$status" -eq 0 ] && grep -qx "w9:t7" "$FAKE_LOG.closed"'
printf '%s\n' "$agents_before" > "$FAKE_AGENTS"
mv "$work/lead-reg.bak" "$lead_reg"
rm -f "$(holder_path "$(project_root "$alpha")" tabs)"

# ANDERTON_EVENT_COMMAND: a project role's claim, its workers' starts, statuses, sent reports and retirement reach
# the host's command as JSON on stdin. The command can never hold up or fail a script, and unset nothing runs.
events="$work/events"
: > "$events"
export ANDERTON_EVENT_COMMAND="cat >> '$events'"
wait_events() { # wait_events <count>: up to thirty seconds, for a busy host, for that many events
  local i=0
  while [ "$(grep -c . "$events")" -lt "$1" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  [ "$(grep -c . "$events")" -ge "$1" ]
}
event() { sed -n "${1}p" "$events"; } # event <n>: the nth event
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" --project team:acme/ci >/dev/null)
ev_record=$(holder_path "$(project_root "$alpha")" team:acme/ci)
ev_claim=$(jq -r '.claimId // empty' "$ev_record")
check "a claim records a claim id" eval 'printf "%s" "$ev_claim" | grep -qE "^[a-f0-9-]{36}$"'
check "and a project role's claim emits its start, and nothing else" eval 'wait_events 1 &&
  [ "$(event 1)" = "{\"claimId\":\"$ev_claim\",\"scope\":\"team:acme/ci\",\"kind\":\"start\"}" ]'
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" --project team:acme/ci --rebind >/dev/null)
check "the same session keeps its claim id, and a rebind emits nothing" eval 'sleep 0.5;
  [ "$(jq -r .claimId "$ev_record")" = "$ev_claim" ] && [ "$(grep -c . "$events")" -eq 1 ]'

run env "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t8 "$scripts/spawn.sh" --model opus --effort high ev-worker <<'BRIEF'
Task.
BRIEF
ev_worker="$CLAUDE_CONFIG_DIR/anderton/workers/ev-worker.json"
check "a worker's record names the claim that started it" [ "$(jq -r .spawnerClaimId "$ev_worker")" = "$ev_claim" ]
check "and its start is emitted under that claim" eval 'wait_events 2 &&
  [ "$(event 2)" = "{\"claimId\":\"$ev_claim\",\"scope\":\"team:acme/ci\",\"kind\":\"start\",\"worker\":\"ev-worker\"}" ]'

ev_sid=$(jq -r .claudeLaunchId "$ev_worker")
spawn; p_ev=$pid; session "$p_ev" "$ev_sid" "$work/wt-ev-worker" ev-worker
send "$ev_sid" "$work/wt-ev-worker" lead-session '"RESULT: secret-client fix https://github.com/acme-org/web/pull/12/files, https://github.com/acme-org/web/tree/secret-branch and https://example.com/x, verified."'
check "a worker's sent RESULT is a milestone: its kind and PR or issue links rebuilt from their parts, never its text" eval 'wait_events 3 &&
  [ "$(event 3 | jq -c .)" = "{\"claimId\":\"$ev_claim\",\"scope\":\"team:acme/ci\",\"kind\":\"milestone\",\"milestoneKind\":\"RESULT\",\"worker\":\"ev-worker\",\"links\":[\"https://github.com/acme-org/web/pull/12\"]}" ] &&
  ! grep -qE "secret-client|secret-branch|/files" "$events"'
unset ANDERTON_EVENT_COMMAND
gate "$ev_sid" "$work/wt-ev-worker" lead-session '"RESULT: https://github.com/acme-org/web/pull/13"'
check "with no event command, the report hook extracts no milestone" eval '[ "$status" -eq 0 ] &&
  [ -z "$(sed -n 3p "$CLAUDE_CONFIG_DIR/anderton/reports/pending/$call")" ]'
rm -f "$CLAUDE_CONFIG_DIR/anderton/reports/pending/$call"
export ANDERTON_EVENT_COMMAND="cat >> '$events'"
gate "$ev_sid" "$work/wt-ev-worker" lead-session '"Got it, starting now."'
GATE_RESPONSE='{"success":false}' send "$ev_sid" "$work/wt-ev-worker" lead-session '"BLOCKED: no access."'
check "a held message, or a send that failed, emits nothing" eval 'sleep 0.5; [ "$(grep -c . "$events")" -eq 3 ]'
PATH="$work/nopy-gate" gate "$ev_sid" "$work/wt-ev-worker" lead-session '"RESULT: https://github.com/acme-org/web/pull/14"'
PATH="$work/nopy-gate" gate "$ev_sid" "$work/wt-ev-worker" lead-session '"RESULT: https://github.com/acme-org/web/pull/15"'
check "with no python3, the host hears it once" eval 'wait_events 4 && sleep 0.5 && [ "$(grep -c . "$events")" -eq 4 ] &&
  [ "$(event 4 | jq -c .)" = "{\"claimId\":\"$ev_claim\",\"scope\":\"team:acme/ci\",\"kind\":\"warning\",\"status\":\"python3-missing\",\"worker\":\"ev-worker\"}" ]'
head -n 3 "$events" > "$events.tmp" && mv "$events.tmp" "$events"
# The once-per-session marker outlives the repeat check's cleanup of old report state.
find "$CLAUDE_CONFIG_DIR/anderton" -name "no-python3.$ev_sid" -exec touch -t 202001010000 {} +
unset ANDERTON_EVENT_COMMAND
send "$ev_sid" "$work/wt-ev-worker" lead-session '"QUESTION: does the cleanup keep the marker? I recommend yes."'
export ANDERTON_EVENT_COMMAND="cat >> '$events'"
PATH="$work/nopy-gate" gate "$ev_sid" "$work/wt-ev-worker" lead-session '"RESULT: https://github.com/acme-org/web/pull/16"'
check "and still once after the repeat check's cleanup" eval 'sleep 0.5; [ "$(grep -c "\"kind\":\"warning\"" "$events")" -eq 0 ]'

turn() { # turn <session id> <cwd>: what UserPromptSubmit runs; sets $out
  out=$(printf '{"session_id":"%s","cwd":"%s","hook_event_name":"UserPromptSubmit"}' "$1" "$2" |
    "$scripts/watch.sh" --turn-start 2>&1)
}
ev_status() { # ev_status <status> [worker]: the status event's JSON
  if [ -n "${2:-}" ]; then
    printf '{"claimId":"%s","scope":"team:acme/ci","kind":"status","status":"%s","worker":"%s"}' "$ev_claim" "$1" "$2"
  else
    printf '{"claimId":"%s","scope":"team:acme/ci","kind":"status","status":"%s"}' "$ev_claim" "$1"
  fi
}
mkfifo "$work/turn.fifo"
(sleep 5 > "$work/turn.fifo") &
fifo_writer=$!
sleepers="$sleepers $fifo_writer"
started_at=$(date +%s)
set +e
env -u ANDERTON_EVENT_COMMAND "$scripts/watch.sh" --turn-start < "$work/turn.fifo"
status=$?
out=$(env -u ANDERTON_EVENT_COMMAND PATH="$work/no-tools" "$BASH" "$scripts/watch.sh" --turn-start < /dev/null 2>&1)
set -e
check "with no event command, the prompt hook returns before reading the prompt or running any tool" eval '[ "$status" -eq 0 ] &&
  [ $(($(date +%s) - started_at)) -le 1 ] && [ -z "$out" ]'
kill "$fifo_writer" 2>/dev/null || true
turn "$ev_sid" "$work/wt-ev-worker"
check "a worker's prompt starts its turn as working, and the hook prints nothing" eval '[ -z "$out" ] && wait_events 4 &&
  [ "$(event 4)" = "$(ev_status working ev-worker)" ]'
turn lead-1 "$alpha"
check "so does the role holder's" eval '[ -z "$out" ] && wait_events 5 && [ "$(event 5)" = "$(ev_status working)" ]'
registry "$p_lead" idle
check "a long turn shows working throughout: nothing but its end says otherwise" eval 'sleep 1; [ "$(grep -c . "$events")" -eq 5 ]'
registry "$p_ev" waiting
printf '{"session_id":"lead-1","cwd":"%s","hook_event_name":"Stop"}' "$alpha" |
  env CLAUDE_PID="$p_lead" ANDERTON_WATCH_TICK=0.05 "$scripts/watch.sh" >/dev/null 2>&1 &
ev_watch=$!
sleepers="$sleepers $ev_watch"
check "the turn's end says idle" eval 'wait_events 6 && grep -qxF "$(ev_status idle)" "$events"'
check "and the watch says when a worker blocks on a person mid-turn" eval 'wait_events 7 &&
  grep -qxF "$(ev_status waiting ev-worker)" "$events"'
registry "$p_ev" busy
check "and when it goes back to work" eval 'wait_events 8 && [ "$(event 8)" = "$(ev_status working ev-worker)" ]'
check "once per change" eval 'sleep 0.5; [ "$(grep -c . "$events")" -eq 8 ]'
kill "$ev_watch" 2>/dev/null || true
wait "$ev_watch" 2>/dev/null || true
spawn; p_lead_twin=$pid; session "$p_lead_twin" lead-1 "$alpha" lead-session
printf '{"session_id":"lead-1","cwd":"%s","hook_event_name":"SessionStart"}' "$alpha" |
  env CLAUDE_PID="$p_lead_twin" "$scripts/watch.sh" --claude-resume
check "the same session resumed as a second process does not report its busy holder as idle" eval 'sleep 0.5; [ "$(grep -c . "$events")" -eq 8 ]'
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_lead_twin.json"

agents_before=$(cat "$FAKE_AGENTS")
echo '[]' > "$FAKE_AGENTS"
run "$scripts/retire.sh" ev-worker
check "retiring the worker emits its done" eval 'wait_events 9 &&
  [ "$(event 9)" = "{\"claimId\":\"$ev_claim\",\"scope\":\"team:acme/ci\",\"kind\":\"done\",\"worker\":\"ev-worker\"}" ]'
spawn; p_ev_adopted=$pid; session "$p_ev_adopted" ev-adopted-1 "$alpha" ev-adopted "$(date +%s)000"
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/adopt.sh" ev-adopted >/dev/null)
turn ev-adopted-1 "$alpha"
check "an adopted worker's turn is told to the host too" eval 'wait_events 10 && [ "$(event 10)" = "$(ev_status working ev-adopted)" ]'
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/retire.sh" ev-adopted >/dev/null)
check "and so is its release" eval 'wait_events 11 &&
  [ "$(event 11)" = "{\"claimId\":\"$ev_claim\",\"scope\":\"team:acme/ci\",\"kind\":\"done\",\"worker\":\"ev-adopted\"}" ]'
sed 10,11d "$events" > "$events.tmp" && mv "$events.tmp" "$events"
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_ev_adopted.json"
printf '%s\n' "$agents_before" > "$FAKE_AGENTS"

started_at=$(date +%s)
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 ANDERTON_EVENT_TIMEOUT=1 \
  ANDERTON_EVENT_COMMAND="echo \$\$ > '$work/ev-hang.pid'; exec sleep 30" "$scripts/claim.sh" --project team:acme/ci >/dev/null)
check "a command that hangs never holds up the script" [ $(($(date +%s) - started_at)) -le 2 ]
check "and is ended after ANDERTON_EVENT_TIMEOUT" eval 'sleep 2; [ -s "$work/ev-hang.pid" ] && ! kill -0 "$(cat "$work/ev-hang.pid")" 2>/dev/null'
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 ANDERTON_EVENT_TIMEOUT=08 \
  ANDERTON_EVENT_COMMAND="echo \$\$ > '$work/ev-hang08.pid'; exec sleep 30" "$scripts/claim.sh" --project team:acme/ci >/dev/null)
ended() { # ended <pid file> <seconds>: true once that process is gone, within that many seconds
  local i=0
  while [ "$i" -lt "$(($2 * 10))" ]; do
    if [ -s "$1" ] && ! kill -0 "$(cat "$1")" 2>/dev/null; then return 0; fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}
check "a timeout with a leading zero is read in base 10 and still ends the command" ended "$work/ev-hang08.pid" 20
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 ANDERTON_EVENT_TIMEOUT=1 \
  ANDERTON_EVENT_COMMAND="trap '' TERM; sleep 30 & echo \$! > '$work/ev-child.pid'; echo \$\$ > '$work/ev-parent.pid'; wait" \
  "$scripts/claim.sh" --project team:acme/ci >/dev/null)
check "the timeout ends the command's whole process group, past a TERM it ignores" eval 'sleep 4;
  [ -s "$work/ev-child.pid" ] && [ -s "$work/ev-parent.pid" ] &&
  ! kill -0 "$(cat "$work/ev-child.pid")" 2>/dev/null && ! kill -0 "$(cat "$work/ev-parent.pid")" 2>/dev/null'
set +e
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 ANDERTON_EVENT_COMMAND="exit 7" "$scripts/claim.sh" --project team:acme/ci >/dev/null 2>&1)
status=$?
set -e
check "a command that fails never fails the script" [ "$status" -eq 0 ]
# shellcheck disable=SC2034 # read by the check below
count=$(grep -c . "$events")
# A spy on PATH records each shell started with -c, as the event command is, and each jq call that builds an event.
spy="$work/event-spy"
mkdir -p "$spy"
printf '#!/bin/sh\nif [ "$1" = -c ]; then echo shell >> "%s"; fi\nexec "%s" "$@"\n' "$spy/log" "$(command -v bash)" > "$spy/bash"
printf '#!/bin/sh\nfor a in "$@"; do case $a in *"claimId: \\$claim,"*) echo json >> "%s" ;; esac; done\nexec "%s" "$@"\n' \
  "$spy/log" "$(command -v jq)" > "$spy/jq"
chmod +x "$spy/bash" "$spy/jq"
(cd "$alpha" && env PATH="$spy:$PATH" ANDERTON_EVENT_COMMAND=: CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 \
  "$scripts/claim.sh" --project team:acme/ci >/dev/null)
check "the spy sees the event a set command is given, and the shell it runs in" eval 'sleep 0.5;
  grep -qx json "$spy/log" && grep -qx shell "$spy/log"'
rm -f "$spy/log"
(cd "$alpha" && env -u ANDERTON_EVENT_COMMAND PATH="$spy:$PATH" CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 \
  "$scripts/claim.sh" --project team:acme/ci >/dev/null)
check "unset, no event is built and no command runs" eval 'sleep 0.5; [ ! -e "$spy/log" ] && [ "$(grep -c . "$events")" -eq "$count" ]'
rm -f "$ev_record"
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" --project tabs >/dev/null)
tabs_record=$(holder_path "$(project_root "$alpha")" tabs)
# shellcheck disable=SC2034 # read by the check below
tabs_claim=$(jq -r '.claimId // empty' "$tabs_record")
check "any project's role emits, a plain name with no colon or slash included" eval 'wait_events $((count + 1)) &&
  [ "$(event $((count + 1)))" = "{\"claimId\":\"$tabs_claim\",\"scope\":\"tabs\",\"kind\":\"start\"}" ]'
rm -f "$tabs_record"
count=$(grep -c . "$events")
for odd in "team:acme/has space" "team:Acme" "team:acme/ci;echo"; do
  (cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" --project "$odd" >/dev/null)
  rm -f "$(holder_path "$(project_root "$alpha")" "$odd")"
done
nl_name=$'team:ops/api\n'
nl_record=$(holder_path "$(project_root "$alpha")" "$nl_name")
set +e
# shellcheck disable=SC2034 # read by the check below
nl_out=$(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" --project "$nl_name" 2>&1)
# shellcheck disable=SC2034 # read by the check below
nl_status=$?
set -e
turn lead-1 "$alpha"
check "a project name ending in a newline is refused, so no later turn emits under the name it reads back as" eval '
  [ "$nl_status" -eq 2 ] && printf "%s" "$nl_out" | grep -q "control character" && [ ! -e "$nl_record" ] && sleep 0.5 &&
  [ "$(grep -c . "$events")" -eq "$count" ]'
rm -f "$nl_record"
# Under a UTF-8 locale [[:cntrl:]] also matches U+2029; only ASCII control characters are refused.
ps_name="team:ops$(printf '\342\200\251')api"
ps_record=$(holder_path "$(project_root "$alpha")" "$ps_name")
set +e
(cd "$alpha" && env LC_ALL=C.UTF-8 CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" --project "$ps_name" >/dev/null 2>&1)
# shellcheck disable=SC2034 # read by the check below
ps_status=$?
set -e
check "under a UTF-8 locale, a name with a Unicode paragraph separator still claims" eval '[ "$ps_status" -eq 0 ] && [ -e "$ps_record" ]'
rm -f "$ps_record"
repo_record=$(holder_path "$(project_root "$alpha")")
if [ -e "$repo_record" ]; then mv "$repo_record" "$work/ev-repo-record.bak"; fi
set +e
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" >/dev/null 2>&1)
# shellcheck disable=SC2034 # read by the check below
repo_status=$?
set -e
check "the repository's role, which has no scope, or a scope with anything but plain ids, emits nothing" eval '
  [ "$repo_status" -eq 0 ] && [ -n "$(jq -r ".claimId // empty" "$repo_record")" ] && sleep 0.5 &&
  [ "$(grep -c . "$events")" -eq "$count" ]'
rm -f "$repo_record"
if [ -e "$work/ev-repo-record.bak" ]; then mv "$work/ev-repo-record.bak" "$repo_record"; fi
spawn; p_other_lead=$pid; session "$p_other_lead" other-lead-1 "$alpha" other-lead
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" --project team:acme/ci >/dev/null)
# shellcheck disable=SC2034 # read by the check below
first_claim=$(jq -r .claimId "$ev_record")
(cd "$alpha" && env CLAUDE_PID="$p_other_lead" CLAUDE_CODE_SESSION_ID=other-lead-1 "$scripts/claim.sh" --project team:acme/ci --take-over >/dev/null)
check "another session claiming the same scope gets a new claim id" eval '[ -n "$first_claim" ] &&
  [ "$(jq -r .claimId "$ev_record")" != "$first_claim" ]'
rm -f "$ev_record"
unset ANDERTON_EVENT_COMMAND

rm -f "$FAKE_LOG.tab" "$FAKE_LOG.window"
for bad in 1-worker a-name-longer-than-thirty-two-chars; do
  run env "${herdr_env[@]}" "$scripts/spawn.sh" --model opus --effort high "$bad" <<'BRIEF'
Task.
BRIEF
  check "inside herdr a name herdr would refuse is refused before any launch: $bad" \
    eval '[ "$status" -eq 2 ] && [ ! -e "$FAKE_LOG.tab" ] && [ ! -e "$work/wt-$bad" ]'
done
run "$scripts/spawn.sh" --model opus --effort high no-mux <<'BRIEF'
Task.
BRIEF
check "without herdr or tmux, spawning is refused" eval '[ "$status" -eq 2 ] && contains "Stop and tell the user"'
check "without launching or allocating a worker" eval '[ ! -e "$FAKE_LOG.tab" ] && [ ! -e "$FAKE_LOG.window" ] &&
  [ ! -e "$FAKE_LOG.bg" ] && [ ! -e "$work/wt-no-mux" ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/no-mux.json" ]'
run env HERDR_ENV=1 "$scripts/spawn.sh" --model opus --effort high bare-herdr <<'BRIEF'
Task.
BRIEF
check "incomplete herdr without tmux is refused" eval '[ "$status" -eq 2 ] && contains "Stop and tell the user"'
check "without launching or allocating a worker" eval '[ ! -e "$FAKE_LOG.tab" ] && [ ! -e "$FAKE_LOG.window" ] &&
  [ ! -e "$FAKE_LOG.bg" ] && [ ! -e "$work/wt-bare-herdr" ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/bare-herdr.json" ]'
# A shell without $TMUX that runs under a tmux pane's shell opens the worker in that pane's session and server.
printf '/tmp/fake-tmux-default\t4242\t$3\t%%31\t%s\tbash\t%s\tlead\n' "$$" "$alpha" > "$FAKE_LOG.tmux-hosts"
run env FAKE_TMUX_WINDOW=@14 FAKE_TMUX_LIVE=1 "$scripts/spawn.sh" --model opus --effort high hosted-tmux <<'BRIEF'
Task.
BRIEF
check "without \$TMUX, the tmux pane whose shell hosts the caller opens the worker" eval '[ "$status" -eq 0 ] &&
  [ "$(cat "$FAKE_LOG.window-socket")" = /tmp/fake-tmux-default ] &&
  [ "$(sed -n 8,9p "$FAKE_LOG.window" | tr "\n" " ")" = "-t \$3: " ]'
check "recording that pane's server, which retire.sh closes it in" \
  [ "$(jq -r '"\(.launcher) \(.tab) \(.socket) \(.server)"' "$CLAUDE_CONFIG_DIR/anderton/workers/hosted-tmux.json")" = "tmux @14 /tmp/fake-tmux-default 4242" ]
rm "$FAKE_LOG.tmux-hosts" "$FAKE_LOG.window" "$FAKE_LOG.window-socket"
: > "$FAKE_LOG.killed"
run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" hosted-tmux
check "and retire.sh closes that window in that server" eval '[ "$status" -eq 0 ] && grep -qx "/tmp/fake-tmux-default @14" "$FAKE_LOG.killed" &&
  [ ! -e "$work/wt-hosted-tmux" ]'

: > "$FAKE_LOG.closed"
run env "${tmux_env[@]}" "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t6 FAKE_HERDR_START_FAIL=1 "$scripts/spawn.sh" --model opus --effort high stuck-tab <<'BRIEF'
Task.
BRIEF
check "a tab whose claude never becomes ready fails the spawn" [ "$status" -eq 1 ]
check "showing what it is stuck on" contains "Is this a project you trust?"
check "without offering a background retry or falling back to tmux" eval '! contains "--bg" &&
  [ ! -e "$FAKE_LOG.window" ] && [ ! -e "$FAKE_LOG.bg" ]'
check "closing that tab" grep -qx "w9:t6" "$FAKE_LOG.closed"
check "releasing its name" [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/stuck-tab.json" ]
check "and removing its worktree" [ ! -e "$work/wt-stuck-tab" ]
check "without leaving a retry marker" [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/stuck-tab.herdr-failed" ]
# A marker persisted by an earlier version cannot reopen background launching.
printf '%s %s\n' "$(date +%s)" "$alpha" > "$CLAUDE_CONFIG_DIR/anderton/workers/stuck-tab.herdr-failed"
for provider in claude codex; do
  run env "${herdr_env[@]}" "$scripts/spawn.sh" --effort high --provider "$provider" --bg stuck-tab <<'BRIEF'
Task.
BRIEF
  check "an old retry marker cannot enable a $provider background launch" eval '[ "$status" -eq 2 ] &&
    contains "--bg is unsupported" && [ ! -e "$FAKE_LOG.bg" ] && [ ! -e "$work/wt-stuck-tab" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/stuck-tab.json" ]'
done
rm "$CLAUDE_CONFIG_DIR/anderton/workers/stuck-tab.herdr-failed"

run env "${tmux_env[@]}" "${herdr_env[@]}" FAKE_HERDR_CREATE_FAIL=1 "$scripts/spawn.sh" --model opus --effort high no-tab <<'BRIEF'
Task.
BRIEF
check "a herdr that cannot open a tab fails the spawn" eval '[ "$status" -eq 1 ] && contains "Could not open a herdr tab"'
check "without dispatching elsewhere or leaving a retry marker" eval '[ ! -e "$FAKE_LOG.window" ] && [ ! -e "$FAKE_LOG.bg" ] &&
  [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/no-tab.herdr-failed" ]'
check "removing the unused worktree and record" eval '[ ! -e "$work/wt-no-tab" ] &&
  [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/no-tab.json" ]'
run env "${herdr_env[@]}" "$scripts/spawn.sh" --model opus --effort high no-tab <<'BRIEF'
Task.
BRIEF
check "the same worker name can be retried interactively" [ "$status" -eq 0 ]
run "$scripts/retire.sh" no-tab

run env "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t7 FAKE_HERDR_START_FAIL=1 FAKE_HERDR_START_LIVE=1 FAKE_HERDR_CLOSE_FAIL=1 "$scripts/spawn.sh" --model opus --effort high live-stuck <<'BRIEF'
Task.
BRIEF
check "a failed tab whose session is not confirmed stopped fails the spawn" [ "$status" -eq 1 ]
check "saying so" contains "not confirmed stopped"
check "keeping its worktree" [ -d "$work/wt-live-stuck" ]
check "and a record retire.sh can finish from" [ "$(jq -r '"\(.launcher) \(.tab)"' "$CLAUDE_CONFIG_DIR/anderton/workers/live-stuck.json" 2>/dev/null)" = "herdr w9:t7" ]
: >"$FAKE_LOG.closed"
run env FAKE_HERDR_CLOSE_ENDS=1 "$scripts/retire.sh" live-stuck
check "its brief never arrived, so no transcript shows it was not told anything: retire.sh holds it, closing nothing" \
  eval '[ "$status" -eq 4 ] && contains "could not be read" && [ -d "$work/wt-live-stuck" ] && ! grep -qx "w9:t7" "$FAKE_LOG.closed" 2>/dev/null'
run env FAKE_HERDR_CLOSE_ENDS=1 "$scripts/retire.sh" live-stuck --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
check "which it does once the session ends" [ "$status" -eq 0 ]
check "removing that worktree" [ ! -e "$work/wt-live-stuck" ]

: > "$FAKE_LOG.closed"
: > "$FAKE_LOG.life"
echo '[{"kind":"interactive","name":"tab-worker","id":null,"cwd":"/","status":"busy"}]' > "$FAKE_AGENTS"
run "$scripts/retire.sh" tab-worker
check "retire.sh keeps a tab worker that is still running after its tab closed" eval '[ "$status" -eq 1 ] && [ -d "$work/wt-tab-worker" ]'
check "and its record" [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/tab-worker.json" ]
: > "$FAKE_LOG.closed-socket"
echo '[]' > "$FAKE_AGENTS"
echo "$work/herdr.sock w9:t5 tab-worker" >> "$FAKE_LOG.tabs-open"
run env FAKE_HERDR_CLOSE_FAIL=1 "$scripts/retire.sh" tab-worker
check "retire.sh keeps a tab worker whose tab did not close, listed or not" [ "$status" -eq 1 ]
check "its worktree" [ -d "$work/wt-tab-worker" ]
echo '[{"kind":"interactive","name":"tab-worker","id":null,"cwd":"/","status":"busy"}]' > "$FAKE_AGENTS"
run env FAKE_HERDR_CLOSE_ENDS=1 HERDR_SOCKET_PATH=/elsewhere/herdr.sock "$scripts/retire.sh" tab-worker
check "it retires a tab worker by closing its tab" eval '[ "$status" -eq 0 ] && grep -qx "w9:t5" "$FAKE_LOG.closed"'
check "in the herdr server it was opened in, not the caller's" grep -qx "$work/herdr.sock" "$FAKE_LOG.closed-socket"
check "removing its worktree" [ ! -e "$work/wt-tab-worker" ]
check "and its record" [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/tab-worker.json" ]
check "without claude stop or rm, which need an id a tab session lacks" [ ! -s "$FAKE_LOG.life" ]

# Inside tmux a worker opens in its own window; retire.sh kills the window.
echo '[]' > "$FAKE_AGENTS"
rm -f "$FAKE_LOG.bg"
run env TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_LIVE=1 "$scripts/spawn.sh" --model opus --effort high tmux-worker <<'BRIEF'
Tidy the changelog.
BRIEF
check "inside tmux, spawn.sh starts the worker" [ "$status" -eq 0 ]
check "in a new window, detached, named for it, on its worktree, running claude in the caller's mode" \
  [ "$(head -n 20 "$FAKE_LOG.window" | tr '\n' ' ')" = "new-window -d -P -F #{window_id} #{pane_id} -n tmux-worker -c $work/wt-tmux-worker -e CLAUDE_CONFIG_DIR=$CLAUDE_CONFIG_DIR claude -n tmux-worker --permission-mode acceptEdits --effort high --model opus " ]
check "with the brief and its report-by-name rule as one argument" grep -qF 'Message "lead-session" by SendMessage only when' "$FAKE_LOG.window"
check "leaving whether it may bypass permissions to the mode it inherits" eval '! grep -qF disableBypassPermissionsMode "$FAKE_LOG.window"'
status_line=$(grep -A1 -x -- --settings "$FAKE_LOG.window" | tail -n 1 | jq -r .statusLine.command)
check "with a status line of its folder, model and context, and none of the plan's usage" [ "$(printf '%s' '{"workspace":{"current_dir":"/example/wt-tmux-worker"},
  "model":{"display_name":"Example 1"},"context_window":{"used_percentage":12.6},"rate_limits":{"seven_day":{"used_percentage":79}}}' |
  bash -c "$status_line")" = "wt-tmux-worker | Example 1 | 12% context" ]
# Claude keys a profile's macOS Keychain entry on its path as named, so the window gets the caller's path unresolved.
ln -s "$CLAUDE_CONFIG_DIR" "$work/claude-link"
run env TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_LIVE=1 CLAUDE_CONFIG_DIR="$work/claude-link" "$scripts/spawn.sh" --model opus --effort high --mode acceptEdits linked-worker <<'BRIEF'
Tidy the changelog.
BRIEF
check "a Claude Anderton's Claude home reaches the window as the path it names, links unresolved" eval '[ "$status" -eq 0 ] &&
  grep -qx -- "CLAUDE_CONFIG_DIR=$work/claude-link" "$FAKE_LOG.window"'
git -C "$(jq -r .root "$CLAUDE_CONFIG_DIR/anderton/workers/linked-worker.json")" worktree remove --force "$work/wt-linked-worker"
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/linked-worker.json" "$work/claude-link"
# window_runs: runs the last window's command as tmux would, with a claude that prints its arguments, one per line and
# the last in full; sets $out.
mkdir -p "$work/echo-claude"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@"\n' > "$work/echo-claude/claude"
chmod +x "$work/echo-claude/claude"
window_runs() {
  local arg command=()
  while IFS= read -r -d '' arg; do
    if [ "${#command[@]}" -gt 0 ] || [ "$arg" = claude ] || [ "$arg" = sh ]; then command+=("$arg"); fi
  done < "$FAKE_LOG.window-args"
  out=$(PATH="$work/echo-claude:$PATH" "${command[@]}")
}
{ echo "- Fix the long list."; head -c 20000 /dev/zero | tr '\0' x; printf '\nThe end; %s\n' '$HOME "quoted"'; } > "$work/long-brief"
echo "- Fix the short list." > "$work/dash-brief"
for brief in long dash; do
  run env TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_LIVE=1 "$scripts/spawn.sh" --model opus --effort high "$brief-brief" "$work/$brief-brief"
  check "a $brief brief starting with a dash starts a worker in tmux" [ "$status" -eq 0 ]
  check "with a command below tmux's 16 KB limit" [ "$(wc -c < "$FAKE_LOG.window-args")" -lt 16000 ]
  window_runs
  check "which hands claude the brief after --, so its dash is no option" \
    [ "$(printf '%s\n' "$out" | grep -A1 -x -- -- | tail -n 1)" = "$(head -n 1 "$work/$brief-brief")" ]
  check "whole, with its instructions" eval 'case $out in *"$(cat "$work/$brief-brief")"*"You are a worker the Anderton session"*) true ;; *) false ;; esac'
  check "leaving no copy of it" [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/$brief-brief.brief" ]
  git -C "$alpha" worktree remove --force "$work/wt-$brief-brief"
  rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/$brief-brief.json"
done
head -c 120001 /dev/zero | tr '\0' x > "$work/huge-brief"
run env TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_LIVE=1 "$scripts/spawn.sh" --model opus --effort high huge-brief "$work/huge-brief"
check "a brief too long for one argument is refused with its size, before anything is made" eval '[ "$status" -eq 2 ] &&
  contains "the brief is 120001 bytes" && [ ! -e "$work/wt-huge-brief" ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/huge-brief.json" ]'
check "not started in the background" [ ! -e "$FAKE_LOG.bg" ]
check "recording its pane, by which retire.sh finds a Codex worker" [ "$(jq -r .pane "$CLAUDE_CONFIG_DIR/anderton/workers/tmux-worker.json")" = %70 ]
check "recording its window and tmux server, which retire.sh kills it in" [ "$(jq -r '"\(.launcher) \(.tab) \(.socket)"' "$CLAUDE_CONFIG_DIR/anderton/workers/tmux-worker.json")" = "tmux @7 /tmp/fake-tmux" ]
run env TMUX=/tmp/fake-tmux,1,0 "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t8 "$scripts/spawn.sh" --model opus --effort high both-muxes <<'BRIEF'
Task.
BRIEF
check "inside herdr and tmux at once, herdr opens it" [ "$(jq -r .launcher "$CLAUDE_CONFIG_DIR/anderton/workers/both-muxes.json" 2>/dev/null)" = herdr ]
echo '[]' > "$FAKE_AGENTS"
run "$scripts/retire.sh" both-muxes
check "and retire.sh closes that tab" [ "$status" -eq 0 ]
run env TMUX=/tmp/fake-tmux,1,0 HERDR_ENV=1 HERDR_WORKSPACE_ID=w9 FAKE_TMUX_WINDOW=@13 FAKE_TMUX_LIVE=1 "$scripts/spawn.sh" --model opus --effort high 1-no-herdr-socket <<'BRIEF'
Task.
BRIEF
check "herdr without its socket uses tmux, including tmux-compatible names" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r .launcher "$CLAUDE_CONFIG_DIR/anderton/workers/1-no-herdr-socket.json" 2>/dev/null)" = tmux ]'
run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" 1-no-herdr-socket

run env TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_WINDOW=@9 FAKE_TMUX_GONE=1 "$scripts/spawn.sh" --model opus --effort high dead-window <<'BRIEF'
Task.
BRIEF
check "a tmux worker whose window closes at once fails the spawn" [ "$status" -eq 1 ]
check "saying claude exited" contains "exited at once"
check "releasing its name" [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/dead-window.json" ]
check "and removing its worktree" [ ! -e "$work/wt-dead-window" ]
run env TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_WINDOW=@8 ANDERTON_START_WAIT=1 "$scripts/spawn.sh" --model opus --effort high slow-window <<'BRIEF'
Task.
BRIEF
check "a tmux worker still unregistered with its window open is kept" eval '[ "$status" -eq 0 ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/slow-window.json" ]'
check "with a note that it may wait at a startup prompt" contains "may be waiting at a startup prompt"
run env FAKE_TMUX_KILL_FAIL=1 "$scripts/retire.sh" slow-window
check "retire.sh keeps an unregistered tmux worker whose window did not close" [ "$status" -eq 1 ]
check "its worktree" [ -d "$work/wt-slow-window" ]
check "and its record" [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/slow-window.json" ]
run env FAKE_TMUX_KILL_FAIL=1 FAKE_TMUX_NO_SERVER=1 "$scripts/retire.sh" slow-window
check "and retires it once its tmux server is gone, socket file or not" [ "$status" -eq 0 ]
check "removing its worktree" [ ! -e "$work/wt-slow-window" ]

: > "$FAKE_LOG.life"
echo '[{"kind":"interactive","name":"tmux-worker","id":null,"cwd":"/","status":"busy"}]' > "$FAKE_AGENTS"
# What a retirement clears: leftovers of ended processes.
state_dir="$CLAUDE_CONFIG_DIR/anderton"
mkdir -p "$state_dir/.waiting.old/x" "$state_dir/.waiting.new" "$state_dir/role-sends/some-session"
touch "$state_dir/role-sends/some-session/toolu_1"
printf '%s\n%s\nconv\n' "$p_dead" "Thu Jan  1 00:00:00 1970" > "$state_dir/x.listener.$p_dead"
printf '%s\n%s\nconv\n' "$p_lead" "$(bash -c '. "$1/session-lib.sh" && proc_start "$2"' _ "$scripts" "$p_lead")" > "$state_dir/x.listener.$p_lead"
TZ=UTC touch -t 202001010000 "$state_dir/.waiting.old" "$state_dir/x.listener.$p_dead" "$state_dir/x.listener.$p_lead" "$state_dir/role-sends/some-session"
run env TMUX=/tmp/other-tmux,2,0 FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" tmux-worker
check "a retirement clears an old waiting.sh folder and a dead listener's file" \
  eval '[ ! -e "$state_dir/.waiting.old" ] && [ ! -e "$state_dir/x.listener.$p_dead" ]'
check "and keeps a new folder, a live listener's file and any session's recorded sends, which hold a retirement back" \
  eval '[ -d "$state_dir/.waiting.new" ] && [ -f "$state_dir/x.listener.$p_lead" ] && [ -f "$state_dir/role-sends/some-session/toolu_1" ]'
rm -r "$state_dir/.waiting.new" "$state_dir/x.listener.$p_lead" "$state_dir/role-sends/some-session"
check "retire.sh retires a tmux worker by killing its window" [ "$status" -eq 0 ]
check "that window, in the server it was opened in, not the caller's" grep -qx "/tmp/fake-tmux @7" "$FAKE_LOG.killed"
check "removing its worktree" [ ! -e "$work/wt-tmux-worker" ]
check "without claude stop or rm" [ ! -s "$FAKE_LOG.life" ]

# A restarted server reuses ids: retire.sh closes only a tab or window that is still the worker's.
echo '[]' > "$FAKE_AGENTS"
: > "$FAKE_LOG.killed"
run env TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_WINDOW=@10 FAKE_TMUX_LIVE=1 "$scripts/spawn.sh" --model opus --effort high reuse-window <<'BRIEF'
Task.
BRIEF
awk '$3 != "@10"' "$FAKE_LOG.windows-open" > "$FAKE_LOG.w.tmp" && mv "$FAKE_LOG.w.tmp" "$FAKE_LOG.windows-open"
echo "/tmp/fake-tmux 99 @10 someone-else" >> "$FAKE_LOG.windows-open"
echo '[]' > "$FAKE_AGENTS"
run "$scripts/retire.sh" reuse-window
check "a tmux window id now held by another server's window is not killed" no_match "@10" "$FAKE_LOG.killed"
check "and the worker counts as gone, so it is retired" [ "$status" -eq 0 ]
check "leaving that other window open" grep -q "99 @10 someone-else" "$FAKE_LOG.windows-open"
: > "$FAKE_LOG.closed"
run env "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t9 "$scripts/spawn.sh" --model opus --effort high reuse-tab <<'BRIEF'
Task.
BRIEF
awk '$2 != "w9:t9"' "$FAKE_LOG.tabs-open" > "$FAKE_LOG.t.tmp" && mv "$FAKE_LOG.t.tmp" "$FAKE_LOG.tabs-open"
echo "$work/herdr.sock w9:t9 someone-else" >> "$FAKE_LOG.tabs-open"
run "$scripts/retire.sh" reuse-tab
check "a herdr tab id now labelled for something else is not closed" no_match "w9:t9" "$FAKE_LOG.closed"
check "and the worker is retired" [ "$status" -eq 0 ]

# A tab relabelled after the Anderton's display name changed: retire.sh closes only the worker's own pane, and only
# while herdr shows the worker's Claude session in it in the recorded tab, before and after its conversation is read.
renamed_tab() { # renamed_tab <name> <tab> <jq: pane fields herdr shows, $t the tab, $sid the worker's session> [jq: fields after one read]
  local f="$CLAUDE_CONFIG_DIR/anderton/workers/$1.json"
  run env "${herdr_env[@]}" FAKE_HERDR_TAB="$2" "$scripts/spawn.sh" --model opus --effort high "$1" <<'BRIEF'
Task.
BRIEF
  sid=$(jq -r .claudeLaunchId "$f")
  jq -c --arg sid "$sid" --arg t "$CLAUDE_CONFIG_DIR/projects/$(printf '%s' "$work/wt-$1" | tr '/.' '--')/$sid.jsonl" \
    '. + {claudeSession: {id: $sid, transcript: $t}}' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  awk -v t="$2" '$2 != t' "$FAKE_LOG.tabs-open" > "$FAKE_LOG.t.tmp" && mv "$FAKE_LOG.t.tmp" "$FAKE_LOG.tabs-open"
  echo "$work/herdr.sock $2 other-anderton/$1" >> "$FAKE_LOG.tabs-open"
  awk '$2 != "w9:p5" && $2 != "w9:p6"' "$FAKE_LOG.herdr-panes" > "$FAKE_LOG.p.tmp" 2>/dev/null || true
  mv "$FAKE_LOG.p.tmp" "$FAKE_LOG.herdr-panes"
  printf '%s\n' "$work/herdr.sock w9:p5 claude" "$work/herdr.sock w9:p6 user-shell" >> "$FAKE_LOG.herdr-panes"
  rm -f "$FAKE_LOG.pane-extra.w9:p5.then"
  jq -nc --arg t "$2" --arg sid "$sid" "$3" > "$FAKE_LOG.pane-extra.w9:p5"
  if [ -n "${4:-}" ]; then jq -nc --arg t "$2" --arg sid "$sid" "$4" > "$FAKE_LOG.pane-extra.w9:p5.then"; fi
  printf '[{"kind":"interactive","name":"%s","id":null,"cwd":"/","status":"busy"}]\n' "$1" > "$FAKE_AGENTS"
  : > "$FAKE_LOG.closed"
}
kept() { # kept <name> <tab>: retire.sh refused, closing nothing, and left the worker's record, worktree and tab
  [ "$status" -eq 1 ] && contains "Could not confirm" && [ ! -s "$FAKE_LOG.closed" ] &&
    [ -d "$work/wt-$1" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/$1.json" ] && grep -q " $2 " "$FAKE_LOG.tabs-open"
}
shows='{tab_id: $t, agent_session: {value: $sid}}'
renamed_tab renamed-tab w9:t60 "$shows"
run env FAKE_HERDR_CLOSE_ENDS=1 "$scripts/retire.sh" renamed-tab
check "a renamed herdr tab whose recorded pane shows the worker's session: that pane is closed and the worker retired" \
  eval '[ "$status" -eq 0 ] && [ "$(cat "$FAKE_LOG.closed")" = "pane w9:p5" ] && [ ! -e "$work/wt-renamed-tab" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/renamed-tab.json" ]'
check "leaving the tab and the user's other pane in it open" \
  eval 'grep -q " w9:t60 " "$FAKE_LOG.tabs-open" && grep -q " w9:p6 " "$FAKE_LOG.herdr-panes"'
renamed_tab reused-renamed-tab w9:t61 '{tab_id: $t, agent_session: {value: "someone-elses-session"}}'
run env FAKE_HERDR_CLOSE_ENDS=1 "$scripts/retire.sh" reused-renamed-tab
check "a renamed tab whose pane shows another session is not closed, and the still-listed worker is kept" \
  kept reused-renamed-tab w9:t61
renamed_tab paneless-renamed-tab w9:t62 "$shows"
f="$CLAUDE_CONFIG_DIR/anderton/workers/paneless-renamed-tab.json"
jq -c 'del(.pane)' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
run env FAKE_HERDR_CLOSE_ENDS=1 "$scripts/retire.sh" paneless-renamed-tab
check "a renamed tab recorded without its pane is not closed, even while the pane shows its session" \
  kept paneless-renamed-tab w9:t62
renamed_tab replaced-renamed-tab w9:t63 "$shows" '{tab_id: $t, agent_session: {value: "someone-elses-session"}}'
run env FAKE_HERDR_CLOSE_ENDS=1 "$scripts/retire.sh" replaced-renamed-tab
check "a pane whose session is replaced while the conversation is read is not closed" kept replaced-renamed-tab w9:t63
renamed_tab moved-renamed-tab w9:t64 "$shows" '{tab_id: "w9:t99", agent_session: {value: $sid}}'
echo '[]' > "$FAKE_AGENTS"
run env FAKE_HERDR_CLOSE_ENDS=1 "$scripts/retire.sh" moved-renamed-tab
check "a pane moved to another tab while the conversation is read is not closed, and the unlisted worker is kept" \
  kept moved-renamed-tab w9:t64
renamed_tab stuck-renamed-tab w9:t65 "$shows"
echo '[]' > "$FAKE_AGENTS"
run env FAKE_HERDR_CLOSE_FAIL=1 "$scripts/retire.sh" stuck-renamed-tab
check "a worker pane that did not close keeps the worker, though claude agents no longer lists its old name" \
  eval '[ "$status" -eq 1 ] && contains "Could not confirm" && grep -qx "pane w9:p5" "$FAKE_LOG.closed" &&
    [ -d "$work/wt-stuck-renamed-tab" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/stuck-renamed-tab.json" ]'
renamed_tab murky-renamed-tab w9:t66 '{tab_id: $t}'
echo '[]' > "$FAKE_AGENTS"
run "$scripts/retire.sh" murky-renamed-tab
check "a pane herdr describes without its session keeps the unlisted worker" kept murky-renamed-tab w9:t66
renamed_tab late-renamed-tab w9:t68 "$shows"
echo '[]' > "$FAKE_AGENTS"
: > "$FAKE_LOG.pane-gets"
# Two reads around the conversation scan, then up to eleven while it waits: the pane is gone only on the last.
run env FAKE_HERDR_CLOSE_FAIL=1 FAKE_HERDR_PANE_GONE_AT=13 "$scripts/retire.sh" late-renamed-tab
check "a worker pane that is gone only on the last read after the close is retired" \
  eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-late-renamed-tab" ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/late-renamed-tab.json" ] &&
    [ "$(wc -l < "$FAKE_LOG.pane-gets")" -eq 13 ]'
renamed_tab flaky-renamed-tab w9:t67 "$shows"
echo '[]' > "$FAKE_AGENTS"
run env FAKE_HERDR_GET_GARBAGE_ONCE=1 "$scripts/retire.sh" flaky-renamed-tab
rm -f "$FAKE_LOG.garbage-once"
check "a first tab read herdr garbles, then the renamed tab, with the pane still showing the session, keeps the unlisted worker" \
  kept flaky-renamed-tab w9:t67
echo '[]' > "$FAKE_AGENTS"
rm -f "$FAKE_LOG.pane-extra.w9:p5" "$FAKE_LOG.pane-extra.w9:p5.then"
awk '$2 != "w9:p5" && $2 != "w9:p6"' "$FAKE_LOG.herdr-panes" > "$FAKE_LOG.p.tmp" && mv "$FAKE_LOG.p.tmp" "$FAKE_LOG.herdr-panes"
for n in reused paneless replaced moved stuck murky flaky; do
  run "$scripts/retire.sh" "$n-renamed-tab"
  check "$n-renamed-tab is retired once its pane is gone and its session ended" [ "$status" -eq 0 ]
done

# An answer the check cannot read keeps the worker; a missing tmux socket means its server is gone.
run env "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t10 "$scripts/spawn.sh" --model opus --effort high murky-tab <<'BRIEF'
Task.
BRIEF
run env FAKE_HERDR_GET_GARBAGE=1 "$scripts/retire.sh" murky-tab
check "retire.sh keeps a tab worker whose herdr answer it cannot read" [ "$status" -eq 1 ]
check "with its worktree" [ -d "$work/wt-murky-tab" ]
run "$scripts/retire.sh" murky-tab
check "and retires it once herdr answers" [ "$status" -eq 0 ]
run env "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t11 "$scripts/spawn.sh" --model opus --effort high dead-herdr <<'BRIEF'
Task.
BRIEF
run env FAKE_HERDR_CLOSE_FAIL=1 FAKE_HERDR_NO_SERVER=1 "$scripts/retire.sh" dead-herdr
check "a tab worker whose herdr server is not running is retired" [ "$status" -eq 0 ]
run env TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_WINDOW=@11 FAKE_TMUX_LIVE=1 "$scripts/spawn.sh" --model opus --effort high nosock-window <<'BRIEF'
Task.
BRIEF
echo '[]' > "$FAKE_AGENTS"
run env FAKE_TMUX_KILL_FAIL=1 FAKE_TMUX_NO_SOCKET=1 "$scripts/retire.sh" nosock-window
check "a tmux worker whose server socket is gone is retired" [ "$status" -eq 0 ]
run env TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_WINDOW=@14 FAKE_TMUX_LIVE=1 "$scripts/spawn.sh" --model opus --effort high murky-window <<'BRIEF'
Task.
BRIEF
echo '[]' > "$FAKE_AGENTS"
run env FAKE_TMUX_GARBAGE=1 "$scripts/retire.sh" murky-window
check "retire.sh keeps a tmux worker whose server answer it cannot read" [ "$status" -eq 1 ]
check "with its worktree" [ -d "$work/wt-murky-window" ]
run "$scripts/retire.sh" murky-window
check "and retires it once tmux answers" [ "$status" -eq 0 ]

# A spawn cut short after its window opened still leaves a record retire.sh can finish from.
echo "Task." | env CLAUDE_CODE_SESSION_ID=lead-1 CLAUDE_PID="$p_lead" TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_WINDOW=@12 \
  ANDERTON_START_WAIT=30 "$scripts/spawn.sh" --model opus --effort high cut-short >/dev/null 2>&1 &
cut=$!
for _ in $(seq 1 100); do
  if jq -e '.launcher == "tmux" and .tab == "@12"' "$CLAUDE_CONFIG_DIR/anderton/workers/cut-short.json" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
kill -TERM "$cut" 2>/dev/null || true
wait "$cut" 2>/dev/null || true
check "a spawn killed while waiting keeps the worker's record" [ "$(jq -r '"\(.launcher) \(.tab)"' "$CLAUDE_CONFIG_DIR/anderton/workers/cut-short.json" 2>/dev/null)" = "tmux @12" ]
check "and its worktree" [ -d "$work/wt-cut-short" ]
run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" cut-short
check "which retire.sh then stops" [ "$status" -eq 0 ]

# herdr reports the brief sent even when a slow session took the Enter after it as pasted text, leaving it in the input box.
agent_status() { # agent_status <status> [agent_session JSON, default the session started there]
  local shown=${2:-}
  [ -n "$shown" ] || shown='{"value":"@session@"}'
  printf '%s {"result":{"agent":{"agent":"claude","agent_status":"%s","agent_session":%s}}}\n' "$work/herdr.sock" "$1" "$shown" \
    > "$FAKE_LOG.agent-get.w9:p5"
}
: > "$FAKE_LOG.keys"
agent_status idle
run env "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t20 FAKE_HERDR_ENTER_LOST=1 "$scripts/spawn.sh" --model opus --effort high slow-start <<'BRIEF'
Task.
BRIEF
check "a brief left in the input box gets Enter again, and the spawn then says it started" \
  eval '[ "$status" -eq 0 ] && contains "Started worker" && [ "$(cat "$FAKE_LOG.keys")" = "w9:p5 enter" ]'
: > "$FAKE_LOG.keys"
agent_status blocked
cp "$FAKE_LOG.agent-get.w9:p5" "$FAKE_LOG.agent-get.w9:p5.then"
run env "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t21 FAKE_HERDR_ENTER_LOST=1 ANDERTON_START_WAIT=15 "$scripts/spawn.sh" --model opus --effort high never-begins <<'BRIEF'
Task.
BRIEF
check "one that never begins fails the spawn, which says so" \
  eval '[ "$status" -eq 1 ] && contains "has not begun its brief" && ! contains "Started worker"'
check "with no Enter pressed, having read that the session waits on a person" \
  eval '[ ! -s "$FAKE_LOG.keys" ] && [ ! -e "$FAKE_LOG.agent-get.w9:p5.then" ]'
check "keeping its tab, worktree and record" eval 'grep -q "w9:t21 never-begins" "$FAKE_LOG.tabs-open" && [ -d "$work/wt-never-begins" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/never-begins.json" ]'
agent_status idle null
cp "$FAKE_LOG.agent-get.w9:p5" "$FAKE_LOG.agent-get.w9:p5.then"
run env "${herdr_env[@]}" FAKE_HERDR_TAB=w9:t22 FAKE_HERDR_ENTER_LOST=1 ANDERTON_START_WAIT=15 "$scripts/spawn.sh" --model opus --effort high unnamed-pane <<'BRIEF'
Task.
BRIEF
check "nor is Enter pressed in an idle pane herdr names no session for: the spawn fails and says so" \
  eval '[ "$status" -eq 1 ] && contains "has not begun its brief" && [ ! -s "$FAKE_LOG.keys" ] && [ ! -e "$FAKE_LOG.agent-get.w9:p5.then" ]'
rm -f "$FAKE_LOG.agent-get.w9:p5" "$FAKE_LOG.input-box" "$FAKE_LOG.keys"
for n in slow-start never-begins unnamed-pane; do run env FAKE_HERDR_CLOSE_ENDS=1 "$scripts/retire.sh" "$n"; done

# The sections above take over a minute; sessions from here on start now, or their start time would
# drift past registered_alive's window.
now_ms="$(date +%s)000"

# /restart keeps the process but rewrites its registry entry with a new startedAt; procStart still names the process.
# claude_proc_start <pid>: the procStart Claude Code records, /proc/<pid>/stat field 22 on Linux, else ps lstart in UTC.
claude_proc_start() {
  if [ -r "/proc/$1/stat" ]; then cut -d' ' -f22 "/proc/$1/stat"
  else LC_ALL=C TZ=UTC ps -o lstart= -p "$1" | sed 's/^ *//; s/ *$//'; fi
}
with_proc_start() { # with_proc_start <pid> <procStart>
  local f="$CLAUDE_CONFIG_DIR/sessions/$1.json"
  jq -c --arg ps "$2" '.procStart = $ps' "$f" > "$f.tmp"
  mv "$f.tmp" "$f"
}
restarted_ms="$(( $(date +%s) + 172800 ))000"
mkdir "$work/restarted"
rp="$work/restarted"
spawn; p_zr=$pid; session "$p_zr" zzr-1 "$rp" zeta-restarted "$restarted_ms"
with_proc_start "$p_zr" "$(claude_proc_start "$p_zr")"
spawn; p_zo=$pid; session "$p_zo" zzo-1 "$rp" zeta-other
check "a session whose procStart matches its process reads live though its startedAt is later" \
  registered_alive "$p_zr" "$restarted_ms" "$(claude_proc_start "$p_zr")"
check "one whose procStart names another process start does not" \
  eval '! registered_alive "$p_zr" "$now_ms" "Thu Jan  1 00:00:07 1970"'
check "one with no procStart and a drifted startedAt still does not" eval '! registered_alive "$p_zr" "$restarted_ms"'
check "with no procStart a close startedAt still reads live" registered_alive "$p_zo" "$now_ms"
claim_status zzr-1 "$p_zr"
check "a restarted session claims its project" [ "$status" -eq 0 ]
claim_status zzo-1 "$p_zo"
check "and another session is refused it, since the restarted one is still its holder" [ "$status" -eq 3 ]

# A worker in a tab or window is an interactive session, so waiting.sh's registry pass must leave it out too.
spawn; p_tw=$pid; session "$p_tw" twrk-1 "$work/wt-watch-worker" watch-worker
spawn; p_tw2=$pid; session "$p_tw2" twrk-2 "$alpha" watch-worker
transcript twrk-1 "$recent" assistant "Worker in a tab asks something."
transcript twrk-2 "$recent" assistant "Unrelated session with the same name asks."
jq -nc --arg d "$work/wt-watch-worker" '{name: "watch-worker", launcher: "herdr", dir: $d}' \
  > "$CLAUDE_CONFIG_DIR/anderton/workers/watch-worker.json"
echo '[]' > "$FAKE_AGENTS"
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh" --all)
check "waiting.sh leaves out a worker in a tab or window" eval '! contains "Worker in a tab asks something."'
check "but not another session that only shares its name" contains "Unrelated session with the same name asks."
registry "$p_tw" waiting permission
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh" --all)
check "waiting.sh lists a worker in a tab that is blocked on a prompt" contains "=== watch-worker (worker)  $work/wt-watch-worker  (waiting: permission"
rm "$CLAUDE_CONFIG_DIR/anderton/workers/watch-worker.json"

# Project epsilon: the project role plus named scopes, each with its own holder.
mkdir "$work/epsilon"
epsilon="$work/epsilon"
spawn; p_eh=$pid; session "$p_eh" eeh-1 "$epsilon" epsilon-host
spawn; p_ea=$pid; session "$p_ea" eea-1 "$epsilon" epsilon-fleet-a
spawn; p_eb=$pid; session "$p_eb" eeb-1 "$epsilon" epsilon-fleet-b
spawn; p_eo=$pid; session "$p_eo" eeo-1 "$epsilon" epsilon-other
transcript eeh-1 "$recent" assistant "Host Anderton question."
transcript eea-1 "$recent" assistant "Fleet A Anderton question."
transcript eeb-1 "$recent" assistant "Fleet B Anderton question."
transcript eeo-1 "$recent" assistant "Ordinary epsilon question."

claim_status eeh-1 "$p_eh"
check "the project role is claimed with no scope" [ "$status" -eq 0 ]
claim_status eea-1 "$p_ea" --scope fleet-a
check "a scope is claimed while another session holds the project role" [ "$status" -eq 0 ]
check "the scope's record names its scope" [ "$(jq -r .scope "$(holder_path "$epsilon" fleet-a)")" = fleet-a ]
check "the project role's record is untouched" [ "$(jq -r .sessionId "$(holder_path "$epsilon")")" = eeh-1 ]
claim_status eeb-1 "$p_eb" --scope fleet-a
check "a second session is refused a held scope" [ "$status" -eq 3 ]
check "the refusal names the scope and its holder" \
  contains "Anderton for $epsilon, project fleet-a is held by live session 'epsilon-fleet-a'"
claim_status eeb-1 "$p_eb" --scope fleet-b
check "another scope in the same project is claimed" [ "$status" -eq 0 ]
claim_status eea-1 "$p_ea" --scope fleet-a
check "a scope's holder re-claims its scope" [ "$status" -eq 0 ]
claim_status eeh-1 "$p_eh" --scope fleet-c
check "the project role's holder is refused a scope" [ "$status" -eq 3 ]
check "that refusal names the role it holds" contains "already holds the repository role"
check "and records nothing for the scope" [ ! -e "$(holder_path "$epsilon" fleet-c)" ]
claim_status eea-1 "$p_ea" --take-over
check "a scope's holder is refused the project role, --take-over included" [ "$status" -eq 3 ]
check "that refusal names its scope" contains "already holds project fleet-a"
spawn; p_ep=$pid; session "$p_ep" eep-1 "$epsilon" epsilon-fleet-p
claim_status eep-1 "$p_ep" --project fleet-p
check "--project claims a named project, as --scope did" [ "$status" -eq 0 ]
check "and says so" contains "Anderton for $epsilon, project fleet-p claimed"
check "keeping the record where --scope put it" [ "$(jq -r .scope "$(holder_path "$epsilon" fleet-p)")" = fleet-p ]
claim_status eeo-1 "$p_eo" --project
check "--project without a name is a usage error" [ "$status" -eq 2 ]

# report-gate.sh: any session in a project messaging the project's holder. A session holding no role needs a kind; a
# scope's holder needs none, and is held only for a word-for-word repeat.
gate eeo-1 "$epsilon" epsilon-host '"Got it, on it."'
check "report-gate holds an acknowledgement to the project's holder from a session that is not a worker" [ "$status" -eq 2 ]
check "and names the holder in the kinds" contains 'Not sent. Message "epsilon-host" only when'
check "offering such a session DIRECTION" contains "DIRECTION: a person's instruction"
gate eeo-1 "$epsilon" "epsilon-host [e1h2]" '"Still waiting on CI."'
check "to the holder named with its listing ref" [ "$status" -eq 2 ]
gate eeo-1 "$epsilon" "uds:/run/user/1000/cc-socks/$p_eh.sock" '"Thanks!"'
check "to the holder's socket address" [ "$status" -eq 2 ]
send eeo-1 "$epsilon" epsilon-host '"DIRECTION: Riley says hold off merging the cache change."'
check "lets a person's direction through" [ "$status" -eq 0 ]
check "and records none of its sends as an Anderton's, since it holds no role" [ ! -e "$CLAUDE_CONFIG_DIR/anderton/role-sends/eeo-1" ]
send eeo-1 "$epsilon" epsilon-host '"QUESTION: merge the cache change today? I recommend yes."'
check "lets a question to the holder through" [ "$status" -eq 0 ]
check "printing nothing" [ -z "$out" ]
send eeo-1 "$epsilon" epsilon-host '"QUESTION: merge the cache change today? I recommend yes."'
check "holds the same question sent again" [ "$status" -eq 2 ]
check "saying it repeats" contains "repeats, word for word"
send eeo-1 "$epsilon" epsilon-host '"QUESTION:\nmerge the export change too?"'
send eeo-1 "$epsilon" epsilon-host '"QUESTION:\nand the cache change, now that CI is green?"'
check "lets a second question through that shares only its first line" [ "$status" -eq 0 ]
gate eeo-1 "$epsilon" epsilon-fleet-a '"Got it."'
check "leaves a message to a scope's holder alone" [ "$status" -eq 0 ]
# A named project's Anderton writing to the project's holder: what it should send there is the skill's call, not a label's.
send eea-1 "$epsilon" epsilon-host '"Please deploy the export fix, merged as https://example.invalid/pr/7"'
check "lets a scope's holder ask the project's holder to deploy without a kind" [ "$status" -eq 0 ]
check "silently" [ -z "$out" ]
send eea-1 "$epsilon" epsilon-host '"LOOKUP: does the nightly backup include session transcripts?"'
check "lets it ask a host fact only the project's holder can read" [ "$status" -eq 0 ]
check "without a word" [ -z "$out" ]
send eea-1 "$epsilon" epsilon-host '"DEPLOY: ship the export fix, merged as https://example.invalid/pr/7"'
check "lets a scope's holder ask the project's holder to deploy" [ "$status" -eq 0 ]
check "silently" [ -z "$out" ]
send eea-1 "$epsilon" "uds:/run/user/1000/cc-socks/$p_eh.sock" '"DEPLOY: ship the export fix, merged as https://example.invalid/pr/7"'
check "but holds the same deploy sent again" [ "$status" -eq 2 ]
# Exec'd in place by an update, before its next turn rebinds its claim, a scope's holder still writes as one.
ea_reg="$CLAUDE_CONFIG_DIR/sessions/$p_ea.json"
cp "$ea_reg" "$work/ea-reg.bak"
jq -c '.startedAt += 172800000' "$work/ea-reg.bak" > "$ea_reg"
gate eea-1 "$epsilon" epsilon-host '"The export schedule moved to Thursday."'
check "a scope's holder exec'd in place still writes to the project's holder without a kind" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
mv "$work/ea-reg.bak" "$ea_reg"
send eea-1 "$epsilon" epsilon-host '"ANSWER: yes, the backfill can wait."'
check "and lets it answer the project's holder" [ "$status" -eq 0 ]
gate eea-1 "$epsilon" epsilon-host '"RESULT: export fixed, PR https://example.invalid/pr/6"'
check "and a RESULT:, which between Andertons is a message like any other" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
gate eeh-1 "$epsilon" epsilon-fleet-a '"RESULT: the export moved to Thursday."'
check "the other way too, from the repository's holder to a project's holder" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
gate eea-1 "$epsilon" epsilon-fleet-b '"RESULT: the export moved to Thursday."'
check "and between two projects' holders" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
gate eea-1 "$epsilon" epsilon-host '"DEPLOY:"'
check "and no Anderton sends another a kind with nothing after it" eval '[ "$status" -eq 2 ] && contains "nothing after it"'
gate eeh-1 "$epsilon" epsilon-fleet-a '"QUESTION:"'
check "the repository's holder included" eval '[ "$status" -eq 2 ] && contains "nothing after it"'
send eea-1 "$epsilon" epsilon-host '"ANSWER: yes, the backfill can wait."'
check "an answer is never a repeat" [ "$status" -eq 0 ]
send eeb-1 "$epsilon" epsilon-host '"DEPLOY: ship the export fix, merged as https://example.invalid/pr/7"'
check "another scope's holder keeps its own record" [ "$status" -eq 0 ]
gate eeh-1 "$epsilon" epsilon-other '"Got it."'
check "leaves the project's holder alone" [ "$status" -eq 0 ]
check "without a word" [ -z "$out" ]
gate eeo-1 "$beta" epsilon-host '"Got it."'
check "judges a session by the directory it started in, not the one it reports now" [ "$status" -eq 2 ]
spawn; p_far=$pid; session "$p_far" far-1 "$beta" far-session
gate far-1 "$beta" epsilon-host '"Got it."'
check "leaves a session in another project alone" [ "$status" -eq 0 ]

# A worker the scope's holder started, reporting to it and to the project's holder.
spawn; p_ew=$pid; session "$p_ew" eew-1 "$epsilon" eps-worker
jq -nc --arg d "$epsilon" '{name: "eps-worker", dir: $d, spawner: "epsilon-fleet-a"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/eps-worker.json"
send eew-1 "$epsilon" epsilon-fleet-a '"RESULT: export fixed, PR https://example.invalid/pr/2"'
check "a worker reports to the scope's holder that started it" [ "$status" -eq 0 ]
send eew-1 "$epsilon" epsilon-host '"RESULT: export fixed, PR https://example.invalid/pr/2"'
check "and the same report to the project's holder is not a repeat" [ "$status" -eq 0 ]
send eew-1 "$epsilon" epsilon-host '"RESULT: export fixed, PR https://example.invalid/pr/2"'
check "though sending it there twice is" [ "$status" -eq 2 ]
gate eew-1 "$epsilon" epsilon-host '"DIRECTION: ship it."'
check "a worker writing to the project's holder still has only the four kinds" [ "$status" -eq 2 ]

# The repository's Anderton writing to a named project's Anderton is never held or rewritten.
gate eeh-1 "$epsilon" epsilon-fleet-a '"ANSWER the export can move to Thursday; the backup window is clear."'
check "report-gate lets the repository's holder answer a project's holder without the kind's colon" [ "$status" -eq 0 ]
check "unchanged" [ -z "$out" ]
gate eeh-1 "$epsilon" "uds:/run/user/1000/cc-socks/$p_ea.sock" '"Can you ask the owner which day the export should run?"'
check "or with no kind, by socket address" [ "$status" -eq 0 ]
check "unchanged" [ -z "$out" ]
gate eeh-1 "$epsilon" eps-worker '"Got it, thanks."'
check "leaves the repository's holder's message to a worker alone" [ "$status" -eq 0 ]
check "unchanged" [ -z "$out" ]
gate eeh-1 "$epsilon" eps-worker '"RESULT: upstream deploy completed"'
check "a RESULT: from the repository's holder to a worker included" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
gate eea-1 "$epsilon" eps-worker '"DIRECTION: fix the dashboard next."'
check "leaves a project's holder's message to its worker alone" [ "$status" -eq 0 ]
check "unchanged" [ -z "$out" ]
send eea-1 "$epsilon" epsilon-host '"DEPLOY: ship the export move, merged as https://example.invalid/pr/9"'
check "and its deploy to the repository's holder" [ "$status" -eq 0 ]
check "unchanged" [ -z "$out" ]
gate eea-1 "$epsilon" epsilon-fleet-b '"Got it."'
check "and its message to another project's holder" [ "$status" -eq 0 ]
check "unchanged" [ -z "$out" ]

# A holder that is also recorded as a worker is judged as a holder.
jq -nc --arg d "$epsilon" '{name: "epsilon-host", dir: $d, spawner: "epsilon-other"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/epsilon-host.json"
gate eeh-1 "$epsilon" epsilon-other '"Got it."'
check "the project's holder recorded as a worker is still never held" [ "$status" -eq 0 ]
jq -nc --arg d "$epsilon" '{name: "epsilon-fleet-a", dir: $d, spawner: "epsilon-host"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/epsilon-fleet-a.json"
send eea-1 "$epsilon" epsilon-host '"Deploy the dashboard fix, merged as https://example.invalid/pr/8"'
check "a scope's holder recorded as the project's holder's worker needs no kind to write to it" [ "$status" -eq 0 ]
jq -nc --arg d "$epsilon" '{name: "epsilon-fleet-a", dir: $d, spawner: "epsilon-other", spawnerSession: "eeo-1"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/epsilon-fleet-a.json"
send eea-1 "$epsilon" epsilon-other '"QUESTION: keep the export schedule? I recommend yes."'
check "reporting to the session that started it, it has a worker's kinds" [ "$status" -eq 0 ]
gate eea-1 "$epsilon" epsilon-other '"Got it."'
check "and is held like a worker" [ "$status" -eq 2 ]
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/epsilon-host.json" "$CLAUDE_CONFIG_DIR/anderton/workers/epsilon-fleet-a.json"

# An Anderton in another repository is reached the same way, though the sender is recorded as its worker.
mkdir "$work/eta"
eta="$work/eta"
spawn; p_wg=$pid; wg_at="$(date +%s)000"; session "$p_wg" ewg-1 "$eta" eta-ops "$wg_at"
claim_status ewg-1 "$p_wg" --project team:fixture-ops
check "a project's Anderton claims its role in another repository" [ "$status" -eq 0 ]
jq -nc --arg d "$epsilon" '{name: "epsilon-fleet-a", dir: $d, spawner: "eta-ops", spawnerSession: "ewg-1"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/epsilon-fleet-a.json"
send eea-1 "$epsilon" eta-ops '"The export schedule moved to Thursday; your queue job can drop its Wednesday run."'
check "a project's Anderton writes to another project's Anderton in another repository with no kind" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
send eea-1 "$epsilon" eta-ops '"RESULT: the export fix is merged, https://example.invalid/pr/11"'
check "or with a RESULT:" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
send eea-1 "$epsilon" "uds:/run/user/1000/cc-socks/$p_wg.sock" '"RESULT: the export fix is merged, https://example.invalid/pr/11"'
check "but the same message again, by socket, is held as a repeat" eval '[ "$status" -eq 2 ] && contains "repeats, word for word"'
session "$p_wg" ewg-2 "$eta" eta-ops "$wg_at"
send eea-1 "$epsilon" eta-ops '"RESULT: the export fix is merged, https://example.invalid/pr/11"'
check "though not to the same process once it runs a new session, after /clear" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/epsilon-fleet-a.json"

# A busy host has dozens of sessions and holders. The gate must not start a process for each: under load that ran it past
# its timeout, and Claude Code refused the sends.
mkdir -p "$work/counted"
real_jq=$(command -v jq) real_ps=$(command -v ps)
printf '#!/bin/sh\necho jq >> "%s"\nexec "%s" "$@"\n' "$work/counted/log" "$real_jq" > "$work/counted/jq"
printf '#!/bin/sh\necho ps >> "%s"\nexec "%s" "$@"\n' "$work/counted/log" "$real_ps" > "$work/counted/ps"
chmod +x "$work/counted/jq" "$work/counted/ps"
starts() { # starts <gate arguments>: the gate's verdict in $status, and the jq and ps processes it started in $started
  : > "$work/counted/log"
  gate_input=$("$real_jq" -nc --arg sid "$1" --arg cwd "$2" --arg to "$3" --arg msg "$4" \
    '{session_id: $sid, cwd: $cwd, hook_event_name: "PreToolUse", tool_input: {to: $to, message: $msg}}')
  set +e
  out=$(printf '%s' "$gate_input" | PATH="$work/counted:$PATH" "$scripts/report-gate.sh" 2>&1)
  status=$?
  set -e
  started=$(grep -c . "$work/counted/log")
}
# As spawn.sh records a worker now; a record without the scope reads each holder before its spawner's.
cp "$CLAUDE_CONFIG_DIR/anderton/workers/eps-worker.json" "$work/eps-worker.bak"
jq -c '.spawnerScope = "fleet-a" | .spawnerSession = "eea-1"' "$work/eps-worker.bak" > "$CLAUDE_CONFIG_DIR/anderton/workers/eps-worker.json"
starts eea-1 "$epsilon" eta-ops "The export moved to Friday."
peer_few=$started
starts eew-1 "$epsilon" epsilon-fleet-a "Still waiting on CI."
worker_few=$started
for n in $(seq 1 20); do
  # Above any pid Linux or macOS gives a process.
  session "$((9000000 + n))" "crowd-$n" "$epsilon" "crowd-$n"
  "$real_jq" -nc --argjson pid "$((9000000 + n))" --arg root "$epsilon" --arg n "$n" \
    '{pid: $pid, sessionId: "crowd-\($n)", root: $root, scope: "crowd-\($n)", name: "crowd-\($n)"}' \
    > "$CLAUDE_CONFIG_DIR/anderton/crowd-$n.json"
done
starts eea-1 "$epsilon" eta-ops "The export moved to Friday."
check "an Anderton's message to another starts no more processes with 20 more sessions and holders ($peer_few, $started)" \
  eval '[ "$status" -eq 0 ] && [ "$peer_few" -gt 0 ] && [ "$started" -eq "$peer_few" ]'
starts eew-1 "$epsilon" epsilon-fleet-a "Still waiting on CI."
check "nor does a worker's, still held without its kind ($worker_few, $started)" \
  eval '[ "$status" -eq 2 ] && [ "$worker_few" -gt 0 ] && [ "$started" -eq "$worker_few" ]'
# One unreadable file among them hides none of the others.
printf '{"pid":' > "$CLAUDE_CONFIG_DIR/sessions/9000000.json"
printf '{"pid":' > "$CLAUDE_CONFIG_DIR/anderton/crowd-0.json"
gate eew-1 "$epsilon" epsilon-fleet-a '"Still waiting on CI."'
check "with a registry entry and a holder record cut short, a worker's acknowledgement is still held" [ "$status" -eq 2 ]
# A holder record that is broken after a valid start makes no one an Anderton.
{ jq -c --arg root "$epsilon" '{pid, startedAt, sessionId, root: $root, scope: "crowd-0"}' "$CLAUDE_CONFIG_DIR/sessions/$p_eo.json"; printf '{'; } \
  > "$CLAUDE_CONFIG_DIR/anderton/crowd-0.json"
gate eeo-1 "$epsilon" epsilon-host '"Still waiting on CI."'
check "and one broken after a valid start gives its session no role: its acknowledgement is held" [ "$status" -eq 2 ]
rm -f "$CLAUDE_CONFIG_DIR"/sessions/90000??.json "$CLAUDE_CONFIG_DIR"/anderton/crowd-*.json
mv "$work/eps-worker.bak" "$CLAUDE_CONFIG_DIR/anderton/workers/eps-worker.json"

# Without ps, a holder cannot be proven live, so nothing is held, a scope's holder's repeat included.
send eea-1 "$epsilon" epsilon-host '"Relay from #fleet:\nMira asks: one more?"'
mkdir -p "$work/nops"
printf '#!/bin/sh\nexit 1\n' > "$work/nops/ps"
chmod +x "$work/nops/ps"
PATH="$work/nops:$PATH" ANDERTON_PROCESS_TABLE=ps gate eeo-1 "$epsilon" epsilon-host '"Got it."'
check "without ps, a message to the holder is allowed" [ "$status" -eq 0 ]
PATH="$work/nops:$PATH" ANDERTON_PROCESS_TABLE=ps gate eea-1 "$epsilon" epsilon-host '"Relay from #fleet:\nMira asks: one more?"'
check "without ps, a scope's holder's repeat is allowed" [ "$status" -eq 0 ]

# A holder record whose process has gone, and whose pid a later session now has, names no holder.
holder_file=$(holder_path "$epsilon")
cp "$holder_file" "$work/epsilon-holder.bak"
jq -c '.startedAt = 1 | .sessionId = "gone-1"' "$holder_file" > "$holder_file.tmp" && mv "$holder_file.tmp" "$holder_file"
gate eeo-1 "$epsilon" epsilon-host '"Got it."'
check "a stale holder record holds nothing" [ "$status" -eq 0 ]
gate eeo-1 "$epsilon" "uds:/run/user/1000/cc-socks/$p_eh.sock" '"Got it."'
check "by socket either" [ "$status" -eq 0 ]
mv "$work/epsilon-holder.bak" "$holder_file"
claim_status eeo-1 "$p_eo" --scope
check "--scope without a name is a usage error" [ "$status" -eq 2 ]

out=$(env CLAUDE_PID="$p_eh" "$scripts/waiting.sh")
check "from the project role, leaves out an ordinary session it did not start" eval '! contains "Ordinary epsilon question."'
check "leaves out every scope's holder" eval '! contains "Fleet A Anderton question." && ! contains "Fleet B Anderton question."'
check "leaves out the project role's holder" eval '! contains "Host Anderton question."'
out=$(env CLAUDE_PID="$p_eo" "$scripts/waiting.sh")
check "from an ordinary session, lists the ordinary session" contains "Ordinary epsilon question."
check "from an ordinary session, still leaves out every holder" eval '! contains "Anderton question."'

# Two claims by one session for different scopes at once: the one-role check must see the other's record.
now_ms="$(date +%s)000"
mkdir "$work/zeta"
zeta="$work/zeta"
spawn; p_z=$pid; session "$p_z" zzzz-1 "$zeta" zeta-session
both=0
for i in 1 2 3 4 5; do
  rm -f "$(holder_path "$zeta" "x$i")" "$(holder_path "$zeta" "y$i")"
  env CLAUDE_CODE_SESSION_ID=zzzz-1 CLAUDE_PID="$p_z" "$scripts/claim.sh" --scope "x$i" > "$work/zx" 2>&1 &
  a=$!
  env CLAUDE_CODE_SESSION_ID=zzzz-1 CLAUDE_PID="$p_z" "$scripts/claim.sh" --scope "y$i" > "$work/zy" 2>&1 &
  b=$!
  wait "$a" || true
  wait "$b" || true
  if [ -e "$(holder_path "$zeta" "x$i")" ] && [ -e "$(holder_path "$zeta" "y$i")" ]; then
    both=$((both + 1))
    echo "both claimed in round $i:"
    cat "$work/zx" "$work/zy"
  fi
  rm -f "$(holder_path "$zeta" "x$i")" "$(holder_path "$zeta" "y$i")"
done
check "concurrent claims of two scopes by one session never both succeed" [ "$both" -eq 0 ]

# watch.sh, the Stop hook, in a project of its own.
watched="$work/watched"
mkdir -p "$watched"
git -C "$watched" init -q
spawn; p_wh=$pid
spawn; p_wa=$pid
spawn; p_wb=$pid
session "$p_wh" wh-1 "$watched" holder
session "$p_wa" wa-1 "$watched" other
session "$p_wb" wb-1 "$watched" scope-lead
for id in wh-1 wa-1 wb-1; do transcript "$id" "$recent" asking "Before the question."; done
# "other" is a worker the repository's Anderton started; each Anderton hears only about the sessions it started.
jq -nc --arg d "$watched" '{name: "other", dir: $d, spawner: "holder"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/other.json"
(cd "$watched" && env CLAUDE_PID="$p_wh" CLAUDE_CODE_SESSION_ID=wh-1 "$scripts/claim.sh" >/dev/null)
(cd "$watched" && env CLAUDE_PID="$p_wb" CLAUDE_CODE_SESSION_ID=wb-1 "$scripts/claim.sh" --scope lead >/dev/null)
holder_file=$(jq -rn --arg d "$CLAUDE_CONFIG_DIR/anderton" --arg k "$(project_key "$(project_root "$watched")")" '"\($d)/\($k).json"')
watcher_file="${holder_file%.json}.watch"
watch_in() { printf '{"session_id":"%s","cwd":"%s","hook_event_name":"Stop"}' "$1" "$2"; }
watch_run() { # watch_run <session id>: sets $out and $status
  set +e
  out=$(watch_in "$1" "$watched" | "$scripts/watch.sh" 2>&1)
  status=$?
  set -e
}
watch_start() { # watch_start <session id>: runs the watch in the background, sets $watcher_pid
  watch_in "$1" "$watched" | "$scripts/watch.sh" > "$work/watch.out" 2>&1 &
  watcher_pid=$!
  sleepers="$sleepers $watcher_pid"
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if [ -s "$watcher_file" ]; then return; fi
    sleep 0.1
  done
}

registry "$p_wa" waiting "permission prompt"
registry "$p_wb" idle
snapshot=$(cat "$CLAUDE_CONFIG_DIR/sessions/$p_wa.json")
export ANDERTON_WATCH_TICK=0.05
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "--blocked lists a session blocked on a person" contains "=== other (worker)  $watched  (waiting: permission prompt"
check "--blocked prints the header alone, not the session's text" eval '! contains "Ship it today?" && ! contains "Before the question." && ! contains "Read it with prompt.sh"'
check "--blocked leaves out a session that is not blocked" eval '! contains "scope-lead"'
watch_run wh-1
check "the holder's watch exits 2, which wakes it" [ "$status" -eq 2 ]
check "and names the blocked session" contains "=== other (worker)  $watched  (waiting: permission prompt"
check "and says nothing was answered" contains "Nothing has been answered or approved."
check "and that the user answers a prompt in the Anderton's tab, read with prompt.sh" contains "Read a Claude permission prompt with prompt.sh <name> and put it to the user, who answers it in your tab."
check "and carries none of the session's text" eval '! contains "Ship it today?" && ! contains "Before the question."'
check "it leaves the blocked session's registry entry as it was" [ "$snapshot" = "$(cat "$CLAUDE_CONFIG_DIR/sessions/$p_wa.json")" ]
check "it removes its watch file when it exits" [ ! -e "$watcher_file" ]

# A session no Anderton started is a tab the user opened and reads: it reports to no Anderton, and only the repository's
# Anderton hears when it blocks on a permission prompt, which prompt.sh lets that Anderton answer.
spawn; p_wt=$pid
session "$p_wt" wt-1 "$watched" hand-tab "$(date +%s)000"
transcript wt-1 "$recent" asking "A question in a tab the user opened."
registry "$p_wt" waiting "permission prompt"
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "the repository's Anderton lists a session it did not start only as one no Anderton answers for" \
  eval 'contains "=== hand-tab  $watched  (waiting: permission prompt" && ! contains "=== hand-tab (worker)"'
out=$(cd "$watched" && env CLAUDE_PID="$p_wb" "$scripts/waiting.sh" --blocked)
check "and a project's Anderton does not hear of it" eval '! contains "=== hand-tab"'
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "while still listing its own blocked worker" contains "=== other (worker)  $watched  (waiting: permission prompt"
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh")
check "nor one whose turn ended with a question" eval '! contains "A question in a tab the user opened."'
out=$(cd "$watched" && env CLAUDE_PID="$p_wt" "$scripts/waiting.sh" --blocked)
check "a session holding no role still sees it" contains "=== hand-tab  $watched  (waiting: permission prompt"

# The user can ask an Anderton to adopt a session it did not start; it then answers for it as for its own worker.
adopt() { # adopt <caller pid> <caller session id> <name>: sets $out and $status
  set +e
  out=$(cd "$watched" && env CLAUDE_PID="$1" CLAUDE_CODE_SESSION_ID="$2" "$scripts/adopt.sh" "$3" 2>&1)
  status=$?
  set -e
}
adopt "$p_wt" wt-1 other
check "a session holding no role cannot adopt one" eval '[ "$status" -eq 1 ] && contains "only a session holding an Anderton role"'
adopt "$p_wh" wh-1 scope-lead
check "nor can an Anderton adopt another Anderton" eval '[ "$status" -eq 1 ] && contains "holds an Anderton role of its own"'
adopt "$p_wh" wh-1 no-such-session
check "nor a session that is not live" eval '[ "$status" -eq 1 ] && contains "no live session is named no-such-session"'
adopt "$p_wh" wh-1 hand-tab
check "the repository's Anderton adopts a session the user opened" [ "$status" -eq 0 ]
check "recorded as reporting to it" [ "$(jq -r '"\(.spawner) \(.adopted)"' "$CLAUDE_CONFIG_DIR/anderton/workers/hand-tab.json")" = "holder true" ]
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "and then hears when it blocks" contains "=== hand-tab (worker)  $watched  (waiting: permission prompt"
adopt "$p_wb" wb-1 hand-tab
check "a second Anderton cannot adopt it too" eval '[ "$status" -eq 1 ] && contains "already reports to holder"'
# The adoption follows the session, not its name: /clear keeps it, and a new session of that name gains nothing.
jq -c '.sessionId = "wt-2"' "$CLAUDE_CONFIG_DIR/sessions/$p_wt.json" > "$work/reg.tmp" && mv "$work/reg.tmp" "$CLAUDE_CONFIG_DIR/sessions/$p_wt.json"
transcript wt-2 "$recent" asking "A question after /clear."
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "an adopted session is still its Anderton's after /clear" contains "=== hand-tab (worker)  $watched"
wt_reg="$CLAUDE_CONFIG_DIR/sessions/$p_wt.json"
cp "$wt_reg" "$work/wt-reg.bak"
jq -c '.sessionId = "wt-reuse" | .startedAt = (.startedAt + 5000)' "$work/wt-reg.bak" > "$wt_reg"
transcript wt-reuse "$recent" asking "A later process given the same pid."
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "a later process given the adopted session's pid is not adopted" eval '! contains "=== hand-tab (worker)"'
out=$(cd "$watched" && env CLAUDE_PID="$p_wa" "$scripts/waiting.sh" --blocked)
check "while it is still a live session" contains "=== hand-tab  $watched"
mv "$work/wt-reg.bak" "$wt_reg"
registry "$p_wt" idle
spawn; p_im=$pid; session "$p_im" im-1 "$watched" hand-tab "$(date +%s)000"
transcript im-1 "$recent" asking "A new session reusing the name."
registry "$p_im" waiting "permission prompt"
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "a new session reusing an adopted session's name is not adopted with it" eval '! contains "=== hand-tab (worker)"'
out=$(cd "$watched" && env CLAUDE_PID="$p_wa" "$scripts/waiting.sh" --blocked)
check "it is an ordinary session to a caller holding no role" contains "=== hand-tab  $watched"
kill "$p_im" 2>/dev/null || true
wait "$p_im" 2>/dev/null || true
registry "$p_wt" waiting "permission prompt"
adopted_sid=$(jq -r .sessionId "$CLAUDE_CONFIG_DIR/anderton/workers/hand-tab.json")
adopted_t="$CLAUDE_CONFIG_DIR/projects/p/$adopted_sid.jsonl"
[ ! -e "$adopted_t" ] || cp "$adopted_t" "$work/adopted.bak"
jq -nc --arg sid "$adopted_sid" '{type: "assistant", sessionId: $sid, uuid: "adopted-1", timestamp: "2026-01-01T00:00:00Z",
  message: {stop_reason: "end_turn", content: [{type: "text", text: "RESULT: the page is done.\nOpen: the footer link is dead"}]}}' > "$adopted_t"
set +e
out=$(env CLAUDE_CODE_SESSION_ID=wh-1 CLAUDE_PID="$p_wh" "$scripts/retire.sh" hand-tab 2>&1)
status=$?
set -e
check "retire.sh holds an adopted session's release while its last RESULT: leaves an item open" \
  eval '[ "$status" -eq 4 ] && contains "  - the footer link is dead" && [ -e "$CLAUDE_CONFIG_DIR/anderton/workers/hand-tab.json" ]'
if [ -e "$work/adopted.bak" ]; then mv "$work/adopted.bak" "$adopted_t"; else rm "$adopted_t"; fi
set +e
out=$(env CLAUDE_CODE_SESSION_ID=wh-1 CLAUDE_PID="$p_wh" "$scripts/retire.sh" hand-tab 2>&1)
status=$?
set -e
check "retire.sh releases an adopted session" eval '[ "$status" -eq 0 ] && contains "keeps running and no longer reports to holder"'
check "removing only its record" [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/hand-tab.json" ]
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "after which it reports to no Anderton, and its permission prompt reaches only the repository's" \
  eval '! contains "=== hand-tab (worker)" && contains "=== hand-tab  $watched  (waiting: permission prompt"'
out=$(cd "$watched" && env CLAUDE_PID="$p_wb" "$scripts/waiting.sh" --blocked)
check "  and not the Anderton that adopted it" eval '! contains "=== hand-tab"'
registry "$p_wt" idle

# A block already reported wakes no one: the watch keeps running, and a second copy, the newest Stop's, waits for it.
watch_start wh-1
sleep 1
check "a block already reported does not end the watch" [ -s "$watcher_file" ]
watch_in wh-1 "$watched" | "$scripts/watch.sh" > "$work/second.out" 2>&1 &
second=$!
sleepers="$sleepers $second"
sleep 1.5
check "a second watch for the same holder waits, saying nothing, while the first keeps the lock" \
  eval 'kill -0 "$second" && [ ! -s "$work/second.out" ] && [ "$(cut -d" " -f1 "$watcher_file")" = "$watcher_pid" ]'
now_ms=$((now_ms + 1000))
registry "$p_wa" waiting "input needed"
set +e; wait "$watcher_pid"; status=$?; set -e
check "the same session blocking again wakes the holder" eval '[ "$status" -eq 2 ] && grep -qF "(waiting: input needed" "$work/watch.out"'
for _ in $(seq 1 50); do [ "$(cut -d" " -f1 "$watcher_file" 2>/dev/null)" != "$second" ] || break; sleep 0.1; done
check "  and the waiting watch then takes the job, telling nothing already told" \
  eval '[ "$(cut -d" " -f1 "$watcher_file")" = "$second" ] && kill -0 "$second" && [ ! -s "$work/second.out" ]'
kill "$second" 2>/dev/null || true
wait "$second" 2>/dev/null || true

watch_gone() { # watch_gone <pid>: true once the watch has left, within three seconds
  for _ in $(seq 1 30); do
    kill -0 "$1" 2>/dev/null || return 0
    sleep 0.1
  done
  return 1
}
watch_owner() { owner=""; { read -r owner _ < "$watcher_file"; } 2>/dev/null || true; }

# A scan that misses a block cannot make it new again. Only a new start time can.
block_file="$CLAUDE_CONFIG_DIR/sessions/$p_wa.json"
block=$(cat "$block_file")
watch_start wh-1
sleep 0.5
printf '%s\n' "$block" | jq -c '.status = "idle"' > "$block_file.tmp"
mv "$block_file.tmp" "$block_file"
sleep 1
printf '%s\n' "$block" > "$block_file.tmp"
mv "$block_file.tmp" "$block_file"
sleep 1
check "a block one scan missed does not wake the holder when it returns" kill -0 "$watcher_pid"
check "and says nothing" [ ! -s "$work/watch.out" ]
now_ms=$((now_ms + 1000))
registry "$p_wa" waiting "input needed"
set +e; wait "$watcher_pid"; status=$?; set -e
check "the same session with a new start time does wake it" [ "$status" -eq 2 ]
check "once" [ "$(grep -c '^=== other ' "$work/watch.out")" -eq 1 ]

# ps cuts its output at COLUMNS even into a pipe, which must not make a live watch look dead.
watch_start wh-1
first=$watcher_pid
watch_in wh-1 "$watched" | COLUMNS=20 "$scripts/watch.sh" > "$work/watch2.out" 2>&1 &
second=$!
sleepers="$sleepers $second"
sleep 1.5
check "a second watch waits however narrow the terminal" kill -0 "$second"
watch_owner
check "and the first keeps the lock" [ "$owner" = "$first" ]

# Only the newest Stop's watch waits: the one before it leaves, saying nothing.
watch_in wh-1 "$watched" | "$scripts/watch.sh" > "$work/watch3.out" 2>&1 &
third=$!
sleepers="$sleepers $third"
check "a newer Stop's watch sends the one waiting before it away" watch_gone "$second"
set +e; wait "$second"; status=$?; set -e
check "  which leaves quietly" eval '[ "$status" -eq 0 ] && [ ! -s "$work/watch2.out" ]'
check "  while the newest waits" kill -0 "$third"

# The lock is the kernel's, held while its watch runs: what its file says, or its removal, neither takes it away.
printf '%s %s\n' "$p_wb" "$p_wh" > "$watcher_file"
sleep 1
check "a watch whose file was overwritten keeps its lock and keeps watching" kill -0 "$first"
rm -f "$watcher_file"
for _ in $(seq 1 30); do
  [ ! -s "$watcher_file" ] || break
  sleep 0.1
done
watch_owner
check "  and names itself again in a file removed" [ "$owner" = "$first" ]
now_ms=$((now_ms + 1000))
registry "$p_wa" waiting "permission prompt"
set +e; wait "$first"; status=$?; set -e
check "  and it wakes the holder" [ "$status" -eq 2 ]
kill "$third" 2>/dev/null || true
wait "$third" 2>/dev/null || true

# Claude Code starts a hook under `sh -c`. Killing that wrapper leaves the script running with no one to hear its exit.
watch_wrapped() { # sets $wrapper_pid, and $watcher_pid to the script under it
  watch_in wh-1 "$watched" | sh -c '"$0"; exit $?' "$scripts/watch.sh" > "$work/watch.out" 2>&1 &
  wrapper_pid=$!
  sleepers="$sleepers $wrapper_pid"
  owner=""
  for _ in $(seq 1 30); do
    watch_owner
    if [ -n "$owner" ]; then break; fi
    sleep 0.1
  done
  watcher_pid=$owner
  sleepers="$sleepers $watcher_pid"
}
kill_wrapper() {
  kill -9 "$wrapper_pid"
  wait "$wrapper_pid" 2>/dev/null || true
}
watch_wrapped
kill_wrapper
check "a watch that lost its hook leaves" watch_gone "$watcher_pid"
# Its lock helper, which ended it, removes its file once it has gone, when bash did not on the way out.
for _ in $(seq 1 30); do [ -e "$watcher_file" ] || break; sleep 0.1; done
check "and frees its lock" [ ! -e "$watcher_file" ]

# Between scans the orphan cannot notice for itself, so only the next Stop can.
export ANDERTON_WATCH_TICK=2
watch_wrapped
export ANDERTON_WATCH_TICK=0.05
for _ in $(seq 1 30); do
  if pgrep -P "$watcher_pid" -x sleep > /dev/null; then break; fi
  sleep 0.1
done
kill_wrapper
now_ms=$((now_ms + 1000))
registry "$p_wa" waiting "permission prompt"
watch_run wh-1
check "the next Stop replaces it, so the holder still hears a new block" eval '[ "$status" -eq 2 ] && [ -n "$out" ]'
check "and it leaves too" watch_gone "$watcher_pid"

# The reported list is capped, and the newest block survives the cap.
reported_file="${holder_file%.json}.$p_wh.reported"
seq 1 300 | sed 's/^/=== long gone /' >> "$reported_file"
now_ms=$((now_ms + 1000))
registry "$p_wa" waiting "input needed"
watch_run wh-1
check "the reported list stays capped" [ "$(wc -l < "$reported_file")" -le 200 ]
check "and keeps the newest block" grep -qF "=== other (worker)  $watched  (waiting: input needed" "$reported_file"

# A named project's Anderton is a tab the user answers directly, so no other session hears about it,
# blocked or not.
registry "$p_wb" waiting "permission prompt"
watch_start wh-1
sleep 1
check "the repository's Anderton is not woken for a blocked project Anderton" eval 'kill -0 "$watcher_pid" 2>/dev/null && [ ! -s "$work/watch.out" ]'
kill "$watcher_pid" 2>/dev/null || true
wait "$watcher_pid" 2>/dev/null || true
rm -f "$watcher_file"
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh")
check "plain waiting.sh leaves out a blocked project Anderton" eval '! contains "=== scope-lead"'
check "while still listing the other session waiting in the repository" contains "=== other (worker)  $watched"
out=$(cd "$watched" && env CLAUDE_PID="$p_wa" "$scripts/waiting.sh" --blocked)
check "--blocked never lists the project's holder" eval '! contains "=== holder "'
check "nor a blocked project Anderton" eval '! contains "=== scope-lead"'
registry "$p_wb" idle

# A named project's Anderton hears about the workers it started; the repository's hears about them only once it is gone.
spawn; p_ww=$pid; session "$p_ww" ww-1 "$watched" lead-worker "$(date +%s)000"
jq -nc --arg d "$watched" '{name: "lead-worker", dir: $d, spawner: "scope-lead"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/lead-worker.json"
transcript ww-1 "$recent" asking "Before the worker's question."
registry "$p_ww" waiting "permission prompt"
watch_run wb-1
check "a named project's Anderton runs its own watch, which wakes it for its blocked worker" [ "$status" -eq 2 ]
check "naming that worker" contains "=== lead-worker (worker)  $watched  (waiting: permission prompt"
check "and never a blocked session the repository's Anderton answers for" eval '! contains "=== other "'
# A new block the repository's Anderton does answer for wakes its watch in the same scan as the worker's block.
now_ms=$((now_ms + 1000))
registry "$p_wa" waiting "input needed"
watch_run wh-1
check "the repository's Anderton's watch, woken in that scan" eval '[ "$status" -eq 2 ] && contains "=== other (worker)  $watched"'
check "never names the project's worker" eval '! contains "lead-worker"'
out=$(cd "$watched" && env CLAUDE_PID="$p_wb" "$scripts/waiting.sh" --blocked)
check "its list leaves out sessions the repository's Anderton answers for" eval '! contains "=== other "'
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "the repository's Anderton no longer hears about that worker" eval '! contains "lead-worker"'
check "but still hears about every other session" contains "=== other (worker)  $watched"
scope_file=$(holder_path "$(project_root "$watched")" lead)
cp "$scope_file" "$work/scope-holder.bak"
jq -c '.startedAt = 1 | .sessionId = "gone-1"' "$scope_file" > "$scope_file.tmp" && mv "$scope_file.tmp" "$scope_file"
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "once the project's Anderton is gone, its worker reaches the repository's" contains "=== lead-worker (worker)"
mv "$work/scope-holder.bak" "$scope_file"
out=$(cd "$watched" && env CLAUDE_PID="$p_wa" "$scripts/waiting.sh" --blocked)
check "a session holding no role still sees every blocked session" contains "=== lead-worker (worker)"
registry "$p_ww" idle

# A listing of the background sessions that fails after printing is no answer: none is kept for the other watches, and the
# holder is told. The watch runs without pipefail, as this shell does not.
mkdir -p "$work/bad-listing"
printf '#!/bin/sh\necho "[]"\nexit 1\n' > "$work/bad-listing/claude"
chmod +x "$work/bad-listing/claude"
agents_cache="$CLAUDE_CONFIG_DIR/anderton/.blocked-agents"
list_agents() { ANDERTON_AGENTS_MAX_AGE=20 bash -c '. "$1/session-lib.sh" && list_blocked_agents && printf "%s\n" "$blocked_agents"' _ "$scripts"; }
rm -f "$agents_cache"
set +e; out=$(PATH="$work/bad-listing:$PATH" list_agents); status=$?; set -e
check "a listing that prints and then fails is a failure, and is not kept" eval '[ "$status" -ne 0 ] && [ -z "$out" ] && [ ! -e "$agents_cache" ]'
echo '[{"kind":"background","name":"bg-late","sessionId":"bg-late","cwd":"/","state":"blocked"}]' > "$FAKE_AGENTS"
out=$(list_agents)
check "so the next one to ask sees a session blocked by then" contains '"bg-late"'
echo '[]' > "$FAKE_AGENTS"
out=$(list_agents)
check "whose answer the ones after it read while it is fresh" contains '"bg-late"'
echo '[{"kind":"background","name":"bg-new","sessionId":"bg-new","cwd":"/","state":"blocked"}]' > "$FAKE_AGENTS"
for cached in "$(date +%s)" "$(date +%s)
" "$(date +%s)
[{\"name\":\"bg-la" "$(date +%s)
[{\"name\":\"bg-la
" "$(($(date +%s) - 20))
[]
"; do
  printf '%s' "$cached" > "$agents_cache"
  out=$(list_agents)
  check "but not one cut off, or 20 seconds old ($(printf '%s' "$cached" | tr '\n' '|' | cut -c1-30))" \
    contains '"bg-new"'
done
echo '[]' > "$FAKE_AGENTS"
rm -f "$agents_cache"
PATH="$work/bad-listing:$PATH" watch_start wh-1
for _ in $(seq 1 100); do kill -0 "$watcher_pid" 2>/dev/null || break; sleep 0.1; done
check "and the holder hears that they could not be listed" grep -qF "=== Background sessions could not be listed" "$work/watch.out"
kill "$watcher_pid" 2>/dev/null || true
rm -f "$watcher_file"

# Everywhere but the holder, and on any failure, it exits 0 and prints nothing.
watch_run wa-1
check "another session's hook exits 0 with no output" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
check "and starts no watch" [ ! -e "$watcher_file" ]
set +e; out=$(printf 'not json' | "$scripts/watch.sh" 2>&1); status=$?; set -e
check "input it cannot read exits 0 with no output" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
unclaimed="$work/unclaimed"
mkdir -p "$unclaimed"
git -C "$unclaimed" init -q
set +e; out=$(watch_in wa-1 "$unclaimed" | "$scripts/watch.sh" 2>&1); status=$?; set -e
check "a project with no holder exits 0 with no output" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'

# /clear keeps the holder's process and gives it a new session id; the id in the record goes stale.
jq -c '.sessionId = "wh-2"' "$CLAUDE_CONFIG_DIR/sessions/$p_wh.json" > "$work/reg.tmp"
mv "$work/reg.tmp" "$CLAUDE_CONFIG_DIR/sessions/$p_wh.json"
now_ms=$((now_ms + 1000))
registry "$p_wa" waiting "permission prompt"
watch_run wh-2
check "the holder is still watched after /clear" [ "$status" -eq 2 ]
now_ms=$((now_ms + 1000))
registry "$p_wa" waiting "permission prompt"
spawn dead
echo "$pid" > "$watcher_file"
watch_run wh-2
check "a watch file left by a dead process does not stop the next watch" [ "$status" -eq 2 ]

watch_start wh-2
mv "$holder_file" "$holder_file.gone"
set +e; wait "$watcher_pid"; status=$?; set -e
check "the watch ends with no output once the session stops holding the role" eval '[ "$status" -eq 0 ] && [ ! -s "$work/watch.out" ]'
mv "$holder_file.gone" "$holder_file"

# A take-over during the old holder's watch: the new holder's watch outlasts it rather than leaving to it.
export ANDERTON_WATCH_TICK=2
watch_start wh-2
export ANDERTON_WATCH_TICK=0.05
out=$(cd "$watched" && env CLAUDE_PID="$p_wa" CLAUDE_CODE_SESSION_ID=wa-1 "$scripts/claim.sh" --take-over 2>&1)
check "a take-over of another holder says whom it took the role from and how to hand it back" \
  eval 'contains "Took it over from claude session wh-2" && contains "that session runs $(printf %q "$scripts/claim.sh") --take-over"'
check "and logs it" eval 'contains "Logged it in" &&
  jq -e "select(.from.sessionId == \"wh-2\" and .to.sessionId == \"wa-1\")" "$CLAUDE_CONFIG_DIR/anderton/takeovers.log" >/dev/null'
spawn; p_tw=$pid; session "$p_tw" tw-1 "$watched" taker-worker "$(date +%s)000"
transcript tw-1 "$recent" asking "Before the question."
jq -nc --arg d "$watched" '{name: "taker-worker", dir: $d, spawner: "other"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/taker-worker.json"
now_ms=$((now_ms + 1000))
registry "$p_tw" waiting "permission prompt"
watch_run wa-1
check "a new holder's watch replaces the old holder's" [ "$status" -eq 2 ]
check "and reports to the new holder" contains "=== taker-worker (worker)"
registry "$p_tw" idle
(cd "$watched" && env CLAUDE_PID="$p_wh" CLAUDE_CODE_SESSION_ID=wh-2 "$scripts/claim.sh" --take-over >/dev/null)
unset ANDERTON_WATCH_TICK
# The log names the holder the claim recorded, though the registry has since given its pid to another session. A
# project named with a space is handed back as one argument, and a take-over the log cannot record is made all the same.
qa="$work/qa"
mkdir -p "$qa"
git -C "$qa" init -q
spawn; p_qa1=$pid; session "$p_qa1" qa-1 "$qa" qa-one "$(date +%s)000"
spawn; p_qa2=$pid; session "$p_qa2" qa-2 "$qa" qa-two "$(date +%s)000"
spawn; p_qa3=$pid; session "$p_qa3" qa-3 "$qa" qa-three "$(date +%s)000"
(cd "$qa" && env CLAUDE_PID="$p_qa1" CLAUDE_CODE_SESSION_ID=qa-1 "$scripts/claim.sh" --project 'Release QA' >/dev/null)
session "$p_qa1" qa-later "$qa" qa-later "$(date +%s)000"
out=$(cd "$qa" && env CLAUDE_PID="$p_qa2" CLAUDE_CODE_SESSION_ID=qa-2 "$scripts/claim.sh" --project 'Release QA' --take-over 2>&1)
check "a take-over logs the holder the claim names, not the session now at its pid" eval 'contains "from claude session qa-1" &&
  jq -e --argjson pid "$p_qa1" "select(.from.sessionId == \"qa-1\" and .from.pid == \$pid and .to.sessionId == \"qa-2\")" \
    "$CLAUDE_CONFIG_DIR/anderton/takeovers.log" >/dev/null'
check "and the hand-back keeps a project name with a space as one argument" contains "claim.sh --project Release\\ QA --take-over"
chmod a-w "$CLAUDE_CONFIG_DIR/anderton/takeovers.log"
set +e
out=$(cd "$qa" && env CLAUDE_PID="$p_qa3" CLAUDE_CODE_SESSION_ID=qa-3 "$scripts/claim.sh" --project 'Release QA' --take-over 2>&1)
status=$?
set -e
chmod u+w "$CLAUDE_CONFIG_DIR/anderton/takeovers.log"
check "a take-over the log cannot record is still made, with a warning and no word of logging it" \
  eval '[ "$status" -eq 0 ] && contains "claimed by session qa-3" && contains "could not log the take-over" &&
    ! printf "%s" "$out" | grep -qi "logged it"'
qa_claim="$CLAUDE_CONFIG_DIR/anderton/$(jq -r 'select(.to.sessionId == "qa-2") | .key' "$CLAUDE_CONFIG_DIR/anderton/takeovers.log").json"
printf '{' > "$qa_claim"
set +e
out=$(cd "$qa" && env CLAUDE_PID="$p_qa2" CLAUDE_CODE_SESSION_ID=qa-2 "$scripts/claim.sh" --project 'Release QA' --take-over 2>&1)
status=$?
set -e
check "a take-over of a claim it cannot read is made, from an unknown holder" \
  eval '[ "$status" -eq 0 ] && contains "claimed by session qa-2" && contains "Took it over from unknown session"'
# From a checkout whose path has a space, the printed hand-back is escaped, and runs as printed.
spaced="$work/plugin copy"
mkdir -p "$spaced"
cp -R "$scripts" "$spaced/scripts"
out=$(cd "$qa" && env CLAUDE_PID="$p_qa3" CLAUDE_CODE_SESSION_ID=qa-3 "$spaced/scripts/claim.sh" --project 'Release QA' --take-over 2>&1)
hand_back=$(printf '%s\n' "$out" | sed -n 's/.*To hand it back, that session runs \(.*\) once the user says so\.$/\1/p')
check "from a checkout path with a space, the hand-back names claim.sh escaped" \
  eval '[ "$hand_back" = "$(printf %q "$spaced/scripts/claim.sh") --project Release\\ QA --take-over" ]'
set +e
out=$(cd "$qa" && env CLAUDE_PID="$p_qa2" CLAUDE_CODE_SESSION_ID=qa-2 bash -c "$hand_back" 2>&1)
status=$?
set -e
check "and the displaced session takes the role back by running it as printed" \
  eval '[ "$status" -eq 0 ] && contains "claimed by session qa-2" && contains "Took it over from claude session qa-3"'

# The role's handoff DB: the first claim opens it (0600), and later claims preserve its rows and updated_at.
handed="$work/handed"
mkdir -p "$handed"
git -C "$handed" init -q
spawn; p_ho1=$pid; session "$p_ho1" ho-1 "$handed" ho-one "$(date +%s)000"
spawn; p_ho2=$pid; session "$p_ho2" ho-2 "$handed" ho-two "$(date +%s)000"
spawn; p_ho3=$pid; session "$p_ho3" ho-3 "$handed" ho-three "$(date +%s)000"
handoff_of() { printf '%s/%s.db' "$ANDERTON_HANDOFF_DIR" "$(basename "$(holder_path "$(project_root "$handed")" "${1:-}")" .json)"; }
handed_claim() { # handed_claim <n> [args...]: session ho-<n> claims; sets $out and $status
  local n=$1 p
  shift
  eval "p=\$p_ho$n"
  set +e
  out=$(cd "$handed" && env CLAUDE_PID="$p" CLAUDE_CODE_SESSION_ID="ho-$n" "$scripts/claim.sh" "$@" 2>&1)
  status=$?
  set -e
}
handed_claim 1
check "a claim makes the role's handoff DB, for its user alone" eval '[ "$status" -eq 0 ] &&
  [ "$(ls -l "$(handoff_of)" | cut -c1-10)" = -rw------- ]'
check "and names it" contains "Handoff DB: $(handoff_of) (0 open, 0 blocked; updated $(date -u +%Y-)"
(cd "$handed" && env CLAUDE_PID="$p_ho1" CLAUDE_CODE_SESSION_ID=ho-1 "$scripts/handoff.sh" upsert --id item-one --kind work --title "Keep me" >/dev/null)
orig_events=$(cd "$handed" && "$scripts/handoff.sh" --root "$handed" log --json --item item-one)
handoff_item_preserved() {
  local shown events
  shown=$(cd "$handed" && "$scripts/handoff.sh" --root "$handed" show --json) || return 1
  events=$(cd "$handed" && "$scripts/handoff.sh" --root "$handed" log --json --item item-one) || return 1
  printf '%s' "$shown" | jq -e 'any(.items[]; .id == "item-one" and .title == "Keep me" and .status == "open")' >/dev/null &&
    [ "$events" = "$orig_events" ]
}
python3 -c 'import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("UPDATE meta SET value = ? WHERE key = ?", ("2026-01-02T03:04:05Z", "updated_at"))
c.commit(); c.close()' "$(handoff_of)"
kept_handoff() { [ "$status" -eq 0 ] &&
  contains "Handoff DB: $(handoff_of) (1 open, 0 blocked; updated 2026-01-02T03:04:05Z). Run handoff.sh show." &&
  handoff_item_preserved; }
handed_claim 1
check "a re-claim keeps its contents and says when it last changed" kept_handoff
handed_claim 1 --rebind
check "so does a rebind" kept_handoff
handed_claim 2 --take-over
check "and a take-over" kept_handoff
out=$(cd "$handed" && env CLAUDE_PID="$p_ho2" CLAUDE_CODE_SESSION_ID=ho-2 "$scripts/waiting.sh" --handoff 2>&1) || true
check "its holder finds it without a claim" [ "$out" = "Handoff DB: $(handoff_of) (1 open, 0 blocked; updated 2026-01-02T03:04:05Z)." ]
handed_claim 3 --project audit
check "a project's role has its own" eval '[ "$status" -eq 0 ] && [ "$(handoff_of audit)" != "$(handoff_of)" ] &&
  contains "Handoff DB: $(handoff_of audit) " && [ -f "$(handoff_of audit)" ] && handoff_item_preserved'
: > "$work/not-a-directory"
export ANDERTON_HANDOFF_DIR="$work/not-a-directory/handoff"
handed_claim 2
check "a handoff DB that cannot be opened is a warning, and the claim stands" eval '[ "$status" -eq 0 ] &&
  contains "claimed by session ho-2" && contains "Warning: could not open the handoff DB $(handoff_of)"'
export ANDERTON_HANDOFF_DIR="$work/handoff"

# A holder from an earlier version has its record in the machine-wide file and may have no anderton directory.
# The worker still blocked from the checks above would lose its record with that directory, and the repository's Anderton
# rightly hears of a blocked session nobody answers for, which wakes it: it is idle here, so the watch has nothing to tell.
jq -c '.status = "idle" | .waitingFor = null' "$CLAUDE_CONFIG_DIR/sessions/$p_wa.json" > "$work/reg.tmp"
mv "$work/reg.tmp" "$CLAUDE_CONFIG_DIR/sessions/$p_wa.json"
export ANDERTON_WATCH_TICK=0.05
mv "$CLAUDE_CONFIG_DIR/anderton" "$work/anderton.aside"
jq -c '{pid, startedAt, sessionId}' "$CLAUDE_CONFIG_DIR/sessions/$p_wh.json" > "$CLAUDE_CONFIG_DIR/anderton.json"
watch_in wh-2 "$watched" | "$scripts/watch.sh" > "$work/watch.out" 2>&1 &
watcher_pid=$!
sleepers="$sleepers $watcher_pid"
sleep 1
check "a legacy holder with no anderton directory is still watched" kill -0 "$watcher_pid"
kill -0 "$watcher_pid" 2>/dev/null || sed 's/^/  watch said: /' "$work/watch.out"
# The waiting.sh pass a watch runs in a subshell outlives the watch and writes under the anderton directory: it ends
# before that directory goes. The watch is stopped first, so no pass starts after its children are listed.
kill -STOP "$watcher_pid" 2>/dev/null || true
watch_kids=$(pgrep -P "$watcher_pid" 2>/dev/null || true)
kill "$watcher_pid" 2>/dev/null || true
kill -CONT "$watcher_pid" 2>/dev/null || true
wait "$watcher_pid" 2>/dev/null || true
for k in $watch_kids; do
  for _ in $(seq 1 100); do kill -0 "$k" 2>/dev/null || break; sleep 0.1; done
done
rm -rf "$CLAUDE_CONFIG_DIR/anderton" "$CLAUDE_CONFIG_DIR/anderton.json"
mv "$work/anderton.aside" "$CLAUDE_CONFIG_DIR/anderton"
unset ANDERTON_WATCH_TICK

# A role's probe: claim.sh records it, and watch.sh runs it on its interval and wakes the holder with what it prints.
export ANDERTON_WATCH_TICK=0.05
probed="$work/probed"
mkdir -p "$probed"
git -C "$probed" init -q
probe_record=$(holder_path "$(project_root "$probed")")
probe_dir="${probe_record%.json}.probe"
bookmark="$probe_dir/bookmarks/n"
spawn; p_ph=$pid; session "$p_ph" ph-1 "$probed" prober "$(date +%s)000"
spawn; p_ph2=$pid; session "$p_ph2" ph-2 "$probed" taker "$(date +%s)000"
# The fake probe reads its bookmark n and, by $work/probe.mode, prints the next item and stages it, prints nothing,
# repeats itself, or fails. Like a real probe, it stages a bookmark only for what it read in full.
cat > "$work/probe.sh" <<FAKE
#!/usr/bin/env bash
echo run >> "$work/probe.runs"
trap 'echo done >> "$work/probe.dones"' EXIT
b=\$(cat "\$ANDERTON_PROBE_STATE/n" 2>/dev/null || echo 0)
case \$(cat "$work/probe.mode") in
  quiet) ;;
  news) echo "item \$((b + 1))"; echo \$((b + 1)) > "\$ANDERTON_PROBE_STAGE/n" ;;
  same) echo "item same" ;;
  same-moving) echo "item same"; echo \$((b + 1)) > "\$ANDERTON_PROBE_STAGE/n" ;;
  big) head -c 10000 /dev/zero | tr '\\0' x; echo; echo tail-marker; echo \$((b + 1)) > "\$ANDERTON_PROBE_STAGE/n" ;;
  fail) echo "probe failing: slack: HTTP 500" >&2; exit 1 ;;
  fail-other) echo "probe failing: archive: database is locked" >&2; exit 1 ;;
  partial) echo \$((b + 1)) > "\$ANDERTON_PROBE_STAGE/n"; echo "probe failing: slack: HTTP 500" >&2; exit 1 ;;
  hang) echo \$((b + 1)) > "\$ANDERTON_PROBE_STAGE/n"; sleep 30 & echo \$! > "$work/probe.child"; wait ;;
  hang-noterm) sh -c 'trap "" TERM; exec sleep 30' & echo \$! > "$work/probe.child"; wait ;;
  leftover) sleep 30 & echo \$! > "$work/probe.child" ;;
  unread) echo "item \$((b + 1)) half read"; echo \$((b + 1)) > "\$ANDERTON_PROBE_STAGE/n"; exit 125 ;;
  print-hang) echo "item \$((b + 1)) before the hang"; echo \$((b + 1)) > "\$ANDERTON_PROBE_STAGE/n"; sleep 30 ;;
  dir) echo "item dir"; mkdir "\$ANDERTON_PROBE_STAGE/slack" ;;
esac
FAKE
chmod +x "$work/probe.sh"
probe_claim() { # probe_claim <claim.sh args...>: as the holder, sets $out and $status
  set +e
  out=$(cd "$probed" && env CLAUDE_PID="$p_ph" CLAUDE_CODE_SESSION_ID=ph-1 "$scripts/claim.sh" "$@" 2>&1)
  status=$?
  set -e
}
probe_claim --probe "$work/probe.sh" --probe-every 5
check "a probe interval under 10 seconds is refused" eval '[ "$status" -eq 2 ] && [ ! -e "$probe_record" ]'
probe_claim --probe-every 30
check "an interval with no probe is refused" [ "$status" -eq 2 ]
probe_claim --probe "$work/probe.sh"
check "claim.sh --probe records the command, every 60 seconds by default" eval \
  '[ "$status" -eq 0 ] && [ "$(jq -c .probe "$probe_record")" = "{\"command\":\"$work/probe.sh\",\"every\":60}" ]'
probe_claim
check "a claim that names no probe keeps the role's, and says so" eval \
  '[ "$(jq -r .probe.command "$probe_record")" = "$work/probe.sh" ] && contains "Probe kept: $work/probe.sh, every 60 seconds"'
probe_claim --rebind
check "and so does a rebind" [ "$(jq -r .probe.command "$probe_record")" = "$work/probe.sh" ]
set +e
out=$(cd "$probed" && env CLAUDE_PID="$p_ph2" CLAUDE_CODE_SESSION_ID=ph-2 "$scripts/claim.sh" --take-over 2>&1)
set -e
check "and a take-over, telling the new holder what it runs" eval \
  '[ "$(jq -r .pid "$probe_record")" = "$p_ph2" ] && [ "$(jq -r .probe.command "$probe_record")" = "$work/probe.sh" ] && contains "Probe kept: $work/probe.sh"'
probe_claim --take-over
probe_claim --no-probe
check "--no-probe removes it" eval '[ "$status" -eq 0 ] && [ "$(jq -r "has(\"probe\")" "$probe_record")" = false ]'
probe_claim --probe "$work/probe.sh" --probe-every 60

probe_due() { rm -f "$probe_dir/last"; }
probe_runs() { if [ -e "$work/probe.runs" ]; then wc -l < "$work/probe.runs" | tr -d ' '; else echo 0; fi; }
probe_dones() { if [ -e "$work/probe.dones" ]; then wc -l < "$work/probe.dones" | tr -d ' '; else echo 0; fi; }
probe_run() { # probe_run: with the probe due, runs the holder's watch to its end (30 seconds at most); sets $out and $status
  local w
  probe_due
  watch_in ph-1 "$probed" | env ANDERTON_DIGEST_EVERY=0 "$scripts/watch.sh" > "$work/probe.out" 2>&1 &
  w=$!
  sleepers="$sleepers $w"
  for _ in $(seq 1 300); do
    kill -0 "$w" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$w" 2>/dev/null; then
    kill "$w" 2>/dev/null || true
    wait "$w" 2>/dev/null || true
    status=124 out="the watch did not end"
    return
  fi
  set +e; wait "$w"; status=$?; set -e
  out=$(cat "$work/probe.out")
}
probe_watch() { # probe_watch [not-due]: runs the holder's watch until its probe has run to its end and the watch has
  # acted on it; true while the watch is still running then, and sets $out
  local before
  [ "${1:-}" = not-due ] || probe_due
  before=$(probe_dones)
  watch_in ph-1 "$probed" | env ANDERTON_DIGEST_EVERY=0 "$scripts/watch.sh" > "$work/probe.out" 2>&1 &
  watcher_pid=$!
  sleepers="$sleepers $watcher_pid"
  for _ in $(seq 1 100); do
    [ "$(probe_dones)" -le "$before" ] || break
    sleep 0.1
  done
  # Until the watch has acted on that run: it removes the run's directory once it has, or it has ended.
  for _ in $(seq 1 100); do
    if [ ! -d "$probe_dir/run.$watcher_pid" ] || ! kill -0 "$watcher_pid" 2>/dev/null; then break; fi
    sleep 0.1
  done
  sleep 0.2
  out=$(cat "$work/probe.out")
  [ "$(probe_dones)" -gt "$before" ] || [ "${1:-}" = not-due ] || out="the probe never ran"
  if kill -0 "$watcher_pid" 2>/dev/null; then
    kill "$watcher_pid" 2>/dev/null || true
    wait "$watcher_pid" 2>/dev/null || true
    return 0
  fi
  wait "$watcher_pid" 2>/dev/null || true
  return 1
}

echo quiet > "$work/probe.mode"
check "a probe that prints nothing wakes no one" eval 'probe_watch && [ -z "$out" ]'
check "and runs once per interval, not once per scan" [ "$(probe_runs)" -eq 1 ]
check "nor again in the next watch, before its interval is up" eval 'probe_watch not-due && [ "$(probe_runs)" -eq 1 ]'
export ANDERTON_WATCH_RENEW=2
probe_run
check "a watch with nothing to tell still wakes its holder before Claude Code's time limit ends it" eval '[ "$status" -eq 2 ] && contains "renewing before" && ! contains "found something new"'
unset ANDERTON_WATCH_RENEW

echo news > "$work/probe.mode"
probe_run
check "a probe that prints something wakes the holder with it" eval '[ "$status" -eq 2 ] && contains "item 1" && contains "Nothing has been answered or approved."'
check "and its bookmark advances once the holder has been told" [ "$(cat "$bookmark")" = 1 ]
probe_run
check "so the next wake carries only what is new" eval '[ "$status" -eq 2 ] && contains "item 2" && ! contains "item 1"'

echo same > "$work/probe.mode"
probe_run
check "a probe that prints without advancing wakes the holder once" eval '[ "$status" -eq 2 ] && contains "item same"'
check "and not again with the same words" eval 'probe_watch && [ -z "$out" ]'
echo same-moving > "$work/probe.mode"
probe_run
check "the same words that move a bookmark are new, and wake it" eval '[ "$status" -eq 2 ] && contains "item same"'

echo big > "$work/probe.mode"
probe_run
check "a long report is cut, and says where the whole of it is" eval \
  '[ "$status" -eq 2 ] && contains "(cut at 6000 bytes; the whole output is in $probe_dir/last-output)" && [ "${#out}" -lt 6600 ] && grep -q tail-marker "$probe_dir/last-output"'

echo 4 > "$bookmark"
echo fail > "$work/probe.mode"
check "a failed run wakes no one at first" eval 'probe_watch && [ -z "$out" ]'
check "nor a second" eval 'probe_watch && [ -z "$out" ]'
probe_run
check "the third failure in a row wakes the holder, naming the source once" eval \
  '[ "$status" -eq 2 ] && contains "probe failing: slack: HTTP 500 (3 runs" && ! contains "probe failing: probe failing" && contains "nothing new is not a quiet day"'
check "a fourth, the same, does not wake it again" eval 'probe_watch && [ -z "$out" ]'
echo fail-other > "$work/probe.mode"
check "nor a different failure within the hour" eval 'probe_watch && [ -z "$out" ]'
touch -t 202001010000 "$probe_dir/alerted"
probe_run
check "but a different failure an hour on does" eval '[ "$status" -eq 2 ] && contains "probe failing: archive: database is locked"'
echo quiet > "$work/probe.mode"
probe_watch || true
echo fail > "$work/probe.mode"
probe_watch || true
probe_watch || true
check "a probe that fails and recovers by turns does not alert again within the hour" eval 'probe_watch && [ -z "$out" ]'
echo partial > "$work/probe.mode"
probe_watch || true
check "a failed run that printed nothing keeps the bookmarks of what it read" [ "$(cat "$bookmark")" = 5 ]
echo news > "$work/probe.mode"
probe_run
check "a run that succeeds after failures wakes with its news" eval '[ "$status" -eq 2 ] && contains "item 6"'
check "and starts the failure count again" [ ! -e "$probe_dir/failures" ]
echo fail > "$work/probe.mode"
probe_watch || true
probe_claim --probe "$work/probe.sh --other"
check "a different probe starts with no failures of the old one's" eval '[ ! -e "$probe_dir/failures" ] && [ ! -e "$probe_dir/last" ]'
probe_claim --probe "$work/probe.sh"

rm -f "$probe_dir/alerted"
echo hang > "$work/probe.mode"
export ANDERTON_PROBE_TIMEOUT=1 ANDERTON_PROBE_FAILURES=1
probe_run
check "a probe that runs past its timeout counts as failing" eval '[ "$status" -eq 2 ] && contains "probe failing: timed out after 1s"'
check "and what it started is stopped" eval '! kill -0 "$(cat "$work/probe.child")" 2>/dev/null'
check "and what it staged is dropped" [ "$(cat "$bookmark")" = 6 ]
rm -f "$probe_dir/failures" "$probe_dir/alerted"
echo print-hang > "$work/probe.mode"
probe_run
check "what a run printed before it hung is not delivered, so it cannot wake the holder on every run" eval \
  '[ "$status" -eq 2 ] && contains "probe failing: timed out after 1s" && ! contains "before the hang" && [ "$(cat "$bookmark")" = 6 ]'
check "and the next such run wakes no one" eval 'probe_watch && [ -z "$out" ]'
unset ANDERTON_PROBE_TIMEOUT
rm -f "$probe_dir/failures" "$probe_dir/alerted"
# 125 is a run its supervisor ended unread: a failed run, with nothing it staged committed and nothing it printed told.
echo unread > "$work/probe.mode"
probe_run
check "a run its supervisor ended unread is a failure that commits nothing" eval \
  '[ "$status" -eq 2 ] && contains "probe failing: ended before the probe finished" && ! contains "half read" && [ "$(cat "$bookmark")" = 6 ]'
rm -f "$probe_dir/failures" "$probe_dir/alerted"
# A time limit that is not a number starts no probe, and fails the run.
echo news > "$work/probe.mode"
# shellcheck disable=SC2034 # read by the check's eval
runs_before=$(grep -c . "$work/probe.runs")
ANDERTON_PROBE_TIMEOUT=soon probe_run
check "a time limit that is not a number fails the run, starting no probe" eval \
  '[ "$status" -eq 2 ] && contains "is not a number of seconds" && [ "$(grep -c . "$work/probe.runs")" = "$runs_before" ] && [ "$(cat "$bookmark")" = 6 ]'
rm -f "$probe_dir/failures" "$probe_dir/alerted"
echo dir > "$work/probe.mode"
probe_run
check "a stage holding a directory is a failed run, not news" eval '[ "$status" -eq 2 ] && contains "staged something other than a plain file" && ! contains "item dir"'
rm -f "$probe_dir/failures" "$probe_dir/alerted"
echo hang > "$work/probe.mode"
rm -f "$probe_dir/failures" "$probe_dir/alerted" "$work/probe.child"
export ANDERTON_PROBE_TIMEOUT=60
probe_due
watch_in ph-1 "$probed" | "$scripts/watch.sh" > "$work/probe.out" 2>&1 &
watcher_pid=$!
sleepers="$sleepers $watcher_pid"
for _ in $(seq 1 100); do
  [ ! -s "$work/probe.child" ] || break
  sleep 0.1
done
kill "$watcher_pid" 2>/dev/null || true
wait "$watcher_pid" 2>/dev/null || true
sleep 0.5
check "a watch that is stopped stops its probe too" eval '[ -s "$work/probe.child" ] && ! kill -0 "$(cat "$work/probe.child")" 2>/dev/null'
# A run its watch left behind is only cleared away: its own supervisor alone signals its probe's group, so a group file
# an earlier version wrote, naming a group that is now someone else's, ends nothing.
(exit 0) & gone_watch=$!
wait "$gone_watch"
python3 -c 'import subprocess, sys; print(subprocess.Popen(["sleep", "60"], start_new_session=True).pid)' > "$work/other-group.pid"
other_group=$(cat "$work/other-group.pid")
sleepers="$sleepers $other_group"
mkdir -p "$probe_dir/run.$gone_watch"
echo "$other_group" > "$probe_dir/run.$gone_watch/group"
echo quiet > "$work/probe.mode"
probe_run
check "a run left behind never ends a process group its probe no longer leads" eval 'kill -0 "$other_group" 2>/dev/null && [ ! -d "$probe_dir/run.$gone_watch" ]'
kill "$other_group" 2>/dev/null || true
echo hang > "$work/probe.mode"
# Killed outright, a watch runs no trap, as when a signal lands before it has named its probe's group: the probe ends
# all the same, once it finds its watch gone.
rm -f "$work/probe.child"
probe_due
watch_in ph-1 "$probed" | "$scripts/watch.sh" > "$work/probe.out" 2>&1 &
watcher_pid=$!
sleepers="$sleepers $watcher_pid"
for _ in $(seq 1 100); do
  [ ! -s "$work/probe.child" ] || break
  sleep 0.1
done
kill -KILL "$watcher_pid" 2>/dev/null || true
wait "$watcher_pid" 2>/dev/null || true
for _ in $(seq 1 50); do
  if [ -s "$work/probe.child" ] && ! kill -0 "$(cat "$work/probe.child")" 2>/dev/null; then break; fi
  sleep 0.1
done
check "a watch killed outright, with no trap run, stops its probe too" \
  eval '[ -s "$work/probe.child" ] && ! kill -0 "$(cat "$work/probe.child")" 2>/dev/null'
probe_child_gone() { # probe_child_gone: true once the probe's child has ended, within five seconds
  local _
  for _ in $(seq 1 50); do
    if [ -s "$work/probe.child" ] && ! kill -0 "$(cat "$work/probe.child")" 2>/dev/null; then return 0; fi
    sleep 0.1
  done
  return 1
}
probe_child_started() {
  local _
  for _ in $(seq 1 100); do
    [ ! -s "$work/probe.child" ] || return 0
    sleep 0.1
  done
  return 1
}
# Killed outright and never reaped, a watch still shows its pid and start time: as a zombie it counts as gone.
rm -f "$work/probe.child"
probe_due
watch_in ph-1 "$probed" > "$work/probe-stop.json"
python3 -c 'import subprocess, sys, time
p = subprocess.Popen(sys.argv[2:], stdin=open(sys.argv[1]), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
print(p.pid, flush=True)
time.sleep(3600)' "$work/probe-stop.json" "$scripts/watch.sh" > "$work/unreaped-watch.pid" &
unreaping_parent=$!
sleepers="$sleepers $unreaping_parent"
probe_child_started
kill -KILL "$(cat "$work/unreaped-watch.pid")" 2>/dev/null || true
check "a watch killed and left unreaped stops its probe too" eval 'probe_child_gone'
kill "$unreaping_parent" 2>/dev/null || true
# A probe's child that ignores TERM outlives the TERM the watch's trap sends its group, and is then KILLed.
echo hang-noterm > "$work/probe.mode"
rm -f "$work/probe.child"
probe_due
watch_in ph-1 "$probed" | "$scripts/watch.sh" > "$work/probe.out" 2>&1 &
watcher_pid=$!
sleepers="$sleepers $watcher_pid"
probe_child_started
kill "$watcher_pid" 2>/dev/null || true
wait "$watcher_pid" 2>/dev/null || true
check "a probe's child that ignores TERM is ended once its watch has gone" eval 'probe_child_gone'
# A process table that never answers (ps hangs, as it can on macOS) counts as the watch gone within seconds: the
# supervisor ends its probe rather than wait on it for good.
mkdir -p "$work/hung-ps"
printf '#!/bin/sh\nexec sleep 30\n' > "$work/hung-ps/ps"
chmod +x "$work/hung-ps/ps"
supervisor=$(awk "/^probe_supervisor='/{f=1;next} f&&/^'\$/{exit} f" "$scripts/watch.sh")
rm -f "$work/probe.child"
started_at=$(date +%s)
(PATH="$work/hung-ps:$PATH" ANDERTON_PROCESS_TABLE=ps exec python3 -c "$supervisor" "$$" unknown 0 \
  "sleep 30 & echo \$! > $work/probe.child; wait") &
hung_supervisor=$!
sleepers="$sleepers $hung_supervisor"
probe_child_started
for _ in $(seq 1 250); do kill -0 "$hung_supervisor" 2>/dev/null || break; sleep 0.1; done
set +e
wait "$hung_supervisor"
# shellcheck disable=SC2034 # read by the check's eval
hung_status=$?
set -e
check "a supervisor that cannot read the process table ends its probe within seconds, as a run that ended unread" \
  eval '[ "$hung_status" -eq 125 ] && probe_child_gone && [ $(($(date +%s) - started_at)) -le 20 ]'
# Whatever ends a probe that has not ended on its own, here a process table that cannot be read at all (no ps to start),
# the run is one the supervisor ended: 125, so the watch commits nothing it staged.
mkdir -p "$work/no-ps"
ln -sf "$(command -v bash)" "$work/no-ps/bash"
ln -sf "$(command -v sleep)" "$work/no-ps/sleep"
rm -f "$work/staged-by-probe"
set +e
PATH="$work/no-ps" ANDERTON_PROCESS_TABLE=ps "$(command -v python3)" -c "$supervisor" "$$" unknown 0 \
  "echo staged > $work/staged-by-probe; sleep 5"
# shellcheck disable=SC2034 # read by the check's eval
unspawnable_status=$?
set -e
check "a probe ended because ps could not even start is a run the supervisor ended" eval '[ "$unspawnable_status" -eq 125 ]'
# Nothing a run started outlives it, though its watch runs on.
echo leftover > "$work/probe.mode"
rm -f "$work/probe.child"
probe_due
watch_in ph-1 "$probed" | "$scripts/watch.sh" > "$work/probe.out" 2>&1 &
watcher_pid=$!
sleepers="$sleepers $watcher_pid"
probe_child_started
check "a child a finished probe left running is ended with its run, while the watch keeps running" \
  eval 'probe_child_gone && kill -0 "$watcher_pid"'
kill "$watcher_pid" 2>/dev/null || true
wait "$watcher_pid" 2>/dev/null || true
echo hang > "$work/probe.mode"

# A watch from another install of the plugin, left running by an update and a reload, holds the role's lock like any
# watch of this version: a new Stop's watch never signals it. It keeps the job until it ends; an earlier version's,
# which holds no lock, is replaced (below, at the exec).
other_install="$work/cache/agent-anderton/0123abcd"
mkdir -p "$other_install/skills/anderton" "$other_install/hooks"
cp -R "$scripts" "$other_install/skills/anderton/scripts"
cp "$scripts/../../../hooks/hooks.json" "$other_install/hooks/hooks.json"
probe_lock="${probe_record%.json}.watch"
lock_owner() { local o=""; { read -r o _ < "$probe_lock"; } 2>/dev/null || true; printf '%s' "$o"; }
rm -f "$work/probe.child"
probe_due
watch_in ph-1 "$probed" | "$other_install/skills/anderton/scripts/watch.sh" > "$work/old.out" 2>&1 &
old_pid=$!
sleepers="$sleepers $old_pid"
for _ in $(seq 1 100); do
  [ ! -s "$work/probe.child" ] || break
  sleep 0.1
done
echo quiet > "$work/probe.mode"
watch_in ph-1 "$probed" | "$scripts/watch.sh" > "$work/probe.out" 2>&1 &
watcher_pid=$!
sleepers="$sleepers $watcher_pid"
sleep 1.5
check "a watch from another install of the plugin that holds the lock keeps the job, unsignalled, and the new one waits" \
  eval '[ -s "$work/probe.child" ] && kill -0 "$watcher_pid" && kill -0 "$old_pid" 2>/dev/null && [ "$(lock_owner)" = "$old_pid" ]'
check "  its probe running on" eval 'kill -0 "$(cat "$work/probe.child")" 2>/dev/null'
kill "$old_pid" 2>/dev/null || true
wait "$old_pid" 2>/dev/null || true
kill "$watcher_pid" 2>/dev/null || true
wait "$watcher_pid" 2>/dev/null || true
unset ANDERTON_PROBE_TIMEOUT ANDERTON_PROBE_FAILURES ANDERTON_WATCH_TICK

# The role follows the session: a resume runs it as a new process, a restart gives it a new start time,
# and /clear gives its process a new session id. Only the session that held the role takes it back.
export ANDERTON_WATCH_TICK=0.05
now_ms="$(date +%s)000"
resumed="$work/resumed"
mkdir -p "$resumed"
git -C "$resumed" init -q
resumed_record=$(holder_path "$(project_root "$resumed")")
spawn dead; p_old=$pid; session "$p_old" rs-1 "$resumed" resumer
spawn; p_rb=$pid; session "$p_rb" rb-1 "$resumed" asker
spawn; p_rx=$pid; session "$p_rx" rx-1 "$resumed" bystander
for id in rb-1 rx-1; do transcript "$id" "$recent" asking "Before the question."; done
jq -nc --arg d "$resumed" '{name: "asker", dir: $d, spawner: "resumer"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/asker.json"
(cd "$resumed" && env CLAUDE_PID="$p_old" CLAUDE_CODE_SESSION_ID=rs-1 "$scripts/claim.sh" >/dev/null)
registry "$p_rb" waiting "permission prompt"
resume_run() { # resume_run <session id>: sets $out and $status
  set +e
  out=$(watch_in "$1" "$resumed" | "$scripts/watch.sh" 2>&1)
  status=$?
  set -e
}
resume_run rx-1
check "another session's watch does not take a role whose holder is gone" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'
check "and leaves the record naming that holder" [ "$(jq -r .pid "$resumed_record")" = "$p_old" ]

spawn; p_new=$pid; session "$p_new" rs-1 "$resumed" resumer
resume_run rs-1
check "a resumed holder's watch takes its role back" [ "$(jq -r .pid "$resumed_record")" = "$p_new" ]
check "and wakes it for a session blocked on a person" eval '[ "$status" -eq 2 ] && contains "=== asker (worker)  $resumed"'

spawn; p_dup=$pid; session "$p_dup" rs-1 "$resumed" resumer
set +e
(cd "$resumed" && env CLAUDE_PID="$p_dup" CLAUDE_CODE_SESSION_ID=rs-1 "$scripts/claim.sh" --rebind >/dev/null 2>&1)
status=$?
set -e
check "a live holder's role is not rebound, even to a process with its session id" [ "$status" -eq 3 ]
check "and its record is untouched" [ "$(jq -r .pid "$resumed_record")" = "$p_new" ]
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_dup.json"

session "$p_new" rs-1 "$resumed" resumer $((now_ms + 5000))
now_ms=$((now_ms + 1000))
registry "$p_rb" waiting "input needed"
resume_run rs-1
check "a restarted holder's watch takes its role back" [ "$(jq -r .startedAt "$resumed_record")" = $((now_ms + 4000)) ]
check "and wakes it" eval '[ "$status" -eq 2 ] && contains "=== asker (worker)  $resumed"'

# A restart leaves the holder idle, with its watch gone. The resume hook starts one, though Claude Code may register the
# session only after it has run the hook.
registry "$p_rb" idle
registry "$p_new" idle
unwatched="is idle and has no running watch"
out=$(cd "$resumed" && env CLAUDE_PID="$p_rx" "$scripts/waiting.sh")
check "waiting.sh says a live, idle holder has no running watch" contains "=== Anderton resumer in $(project_root "$resumed") $unwatched"
out=$(cd "$resumed" && env CLAUDE_PID="$p_rx" "$scripts/waiting.sh" --blocked)
check "but wakes no watch for it" eval '! contains "$unwatched"'
registry "$p_new" busy
out=$(cd "$resumed" && env CLAUDE_PID="$p_rx" "$scripts/waiting.sh")
check "and says nothing of a busy one, whose turn will start a watch as it ends" eval '! contains "Anderton resumer in $(project_root "$resumed") $unwatched"'
registry "$p_new" idle
mv "$CLAUDE_CONFIG_DIR/sessions/$p_new.json" "$work/late-entry.json"
watch_in rs-1 "$resumed" | env CLAUDE_PID="$p_new" "$scripts/watch.sh" --claude-resume > "$work/resume-watch.out" 2>&1 &
resume_watch=$!
sleepers="$sleepers $resume_watch"
sleep 1
check "the resume hook waits for a session that is not registered yet" kill -0 "$resume_watch"
mv "$work/late-entry.json" "$CLAUDE_CONFIG_DIR/sessions/$p_new.json"
for _ in $(seq 1 100); do [ ! -s "${resumed_record%.json}.watch" ] || break; sleep 0.1; done
check "and starts a restarted holder's watch without a turn once it is" [ -s "${resumed_record%.json}.watch" ]
out=$(cd "$resumed" && env CLAUDE_PID="$p_rx" "$scripts/waiting.sh")
check "which waiting.sh then counts" eval '! contains "Anderton resumer in $(project_root "$resumed") $unwatched"'
started_becomes() { # started_becomes <startedAt>: registers it for the holder, and waits for the claim to follow
  session "$p_new" rs-1 "$resumed" resumer "$1"
  registry "$p_new" idle
  for _ in $(seq 1 100); do [ "$(jq -r .startedAt "$resumed_record")" != "$1" ] || return 0; sleep 0.1; done
  return 1
}
restarted_at=$(jq -r .startedAt "$resumed_record")
check "a start time registered after the watch began reaches the claim" started_becomes $((restarted_at + 500))
check "each time" started_becomes "$restarted_at"
spawn; p_twin=$pid; session "$p_twin" rs-1 "$resumed" resumer
set +e
out=$(watch_in rs-1 "$resumed" | env CLAUDE_PID="$p_twin" "$scripts/watch.sh" --claude-resume 2>&1)
status=$?
set -e
check "the same session resumed as a second process starts no watch on the holder's role" eval '[ "$status" -eq 0 ] && [ -z "$out" ] &&
  [ "$(jq -r .pid "$resumed_record")" = "$p_new" ] && kill -0 "$resume_watch"'
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_twin.json"
registry "$p_rb" waiting "tool approval"
for _ in $(seq 1 200); do kill -0 "$resume_watch" 2>/dev/null || break; sleep 0.1; done
kill "$resume_watch" 2>/dev/null || true
set +e; wait "$resume_watch"; status=$?; set -e
out=$(cat "$work/resume-watch.out")
check "and that watch wakes the holder" eval '[ "$status" -eq 2 ] && contains "=== asker (worker)  $resumed"'
set +e
out=$(watch_in rx-1 "$resumed" | env CLAUDE_PID="$p_rx" "$scripts/watch.sh" --claude-resume 2>&1)
status=$?
set -e
check "a resumed session with no role starts none" eval '[ "$status" -eq 0 ] && [ -z "$out" ]'

session "$p_new" rs-2 "$resumed" resumer $((now_ms + 4000))
now_ms=$((now_ms + 1000))
registry "$p_rb" waiting "permission prompt"
resume_run rs-2
check "after /clear the holder's watch still wakes it" [ "$status" -eq 2 ]
check "and the record takes the new session id" [ "$(jq -r .sessionId "$resumed_record")" = rs-2 ]
kill "$p_new" 2>/dev/null || true
wait "$p_new" 2>/dev/null || true
spawn; p_new2=$pid; session "$p_new2" rs-2 "$resumed" resumer "$(date +%s)000"
now_ms=$((now_ms + 1000))
registry "$p_rb" waiting "input needed"
resume_run rs-2
check "so a resume after /clear takes the role back too" eval '[ "$(jq -r .pid "$resumed_record")" = "$p_new2" ] && [ "$status" -eq 2 ]'
registry "$p_rb" idle
unset ANDERTON_WATCH_TICK

# A conversation Claude Code moves into the background goes on in a new session and process, and the old one stays open.
moved="$work/moved"
mkdir -p "$moved"
git -C "$moved" init -q
moved_record=$(holder_path "$(project_root "$moved")")
export ANDERTON_FOLLOW_WAIT=0.05
turn() { # turn <session id> [text]: one more turn in that session's transcript
  printf '{"type":"user","sessionId":"%s","timestamp":"%s","message":{"role":"user","content":"%s"}}\n' "$1" "$recent" "${2:-go on}" \
    >> "$CLAUDE_CONFIG_DIR/projects/p/$1.jsonl"
}
now_exact() { python3 -c 'import datetime; print(datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z")'; }
goes_on() { # goes_on <old id> <new id> [time]: what Claude Code 2.1.358 appends to the old transcript, the records after it included
  local at=${3:-$(now_exact)}
  printf '%s\n' "{\"type\":\"continued-in\",\"timestamp\":\"$at\",\"sessionId\":\"$1\",\"continuedInSessionId\":\"$2\"}" \
    "{\"type\":\"cost-state\",\"sessionId\":\"$1\"}" "{\"type\":\"queue-operation\",\"operation\":\"enqueue\",\"timestamp\":\"$recent\",\"sessionId\":\"$1\",\"content\":\"a report\"}" \
    >> "$CLAUDE_CONFIG_DIR/projects/p/$1.jsonl"
}
moved_session() { # moved_session <id>: a live session in the repository, with a turn behind it; sets $pid
  spawn
  session "$pid" "$1" "$moved" mover "$(date +%s)000"
  turn "$1"
}
forks() { # forks <pid> <id>: the hook of a session started as a copy; sets $out and $status
  set +e
  out=$(printf '{"session_id":"%s","cwd":"%s","hook_event_name":"SessionStart","source":"fork"}' "$2" "$moved" |
    env CLAUDE_PID="$1" "$scripts/watch.sh" --claude-resume 2>&1)
  status=$?
  set -e
}
holder_is() { [ "$(jq -r '"\(.pid) \(.sessionId) \(.claimId)"' "$moved_record")" = "$1 $2 $moved_claim" ]; }
moved_session mv-1; p_m1=$pid
moved_session mv-2; p_m2=$pid
(cd "$moved" && env CLAUDE_PID="$p_m1" CLAUDE_CODE_SESSION_ID=mv-1 "$scripts/claim.sh" --probe "$work/probe.sh" >/dev/null)
moved_claim=$(jq -r .claimId "$moved_record")
forks "$p_m2" mv-2
check "a copy /fork made, which the old transcript says nothing of, leaves the role where it is" \
  eval '[ "$status" -eq 0 ] && [ -z "$out" ] && holder_is "$p_m1" mv-1'
printf '{"type":"continued-in","timestamp":"2100-01-01T00:00:00Z","sessionId":"mv-0","continuedInSessionId":"mv-2"}\n' >> "$CLAUDE_CONFIG_DIR/projects/p/mv-1.jsonl"
forks "$p_m2" mv-2
check "nor does a record the holder's transcript was copied with" holder_is "$p_m1" mv-1
goes_on mv-1 mv-other
forks "$p_m2" mv-2
check "and so does one that names another session" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && holder_is "$p_m1" mv-1'
goes_on mv-1 mv-2
turn mv-1 "used here again"
forks "$p_m2" mv-2
check "a conversation used in the old session since keeps its role there" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && holder_is "$p_m1" mv-1'
goes_on mv-1 mv-2
registry "$p_m1" busy
forks "$p_m2" mv-2
check "and one in the middle of a turn there" holder_is "$p_m1" mv-1
registry "$p_m1" idle
spawn; p_m1b=$pid; session "$p_m1b" mv-1 "$moved" mover "$(date +%s)000"
registry "$p_m1b" busy
forks "$p_m2" mv-2
check "and one resumed in another process, in the middle of a turn" holder_is "$p_m1" mv-1
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_m1b.json"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/q"
cp "$CLAUDE_CONFIG_DIR/projects/p/mv-1.jsonl" "$CLAUDE_CONFIG_DIR/projects/q/mv-1.jsonl"
forks "$p_m2" mv-2
check "and one with two transcripts, which can't be told apart" holder_is "$p_m1" mv-1
rm -r "$CLAUDE_CONFIG_DIR/projects/q"
spawn dead; p_gone=$pid; session "$p_gone" mv-2 "$moved" mover
forks "$p_gone" mv-2
check "and a process that has ended gets no role through a live one of the same session" holder_is "$p_m1" mv-1
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_gone.json"
# A turn that starts in the old session after the first look: claim.sh asks for the time as it writes the new claim.
mkdir -p "$work/late-turn"
printf '#!/bin/sh\nif [ "$1" = -u ] && [ ! -e "%s" ]; then : > "%s"; echo "{\\"type\\":\\"user\\",\\"sessionId\\":\\"mv-1\\"}" >> "%s"; fi\nexec "%s" "$@"\n' \
  "$work/late-turn/done" "$work/late-turn/done" "$CLAUDE_CONFIG_DIR/projects/p/mv-1.jsonl" "$(command -v date)" > "$work/late-turn/date"
chmod +x "$work/late-turn/date"
set +e
(cd "$moved" && env PATH="$work/late-turn:$PATH" CLAUDE_PID="$p_m2" CLAUDE_CODE_SESSION_ID=mv-2 "$scripts/claim.sh" --rebind >/dev/null 2>&1); status=$?
set -e
check "and one that starts a turn there while the role is being moved" eval '[ -e "$work/late-turn/done" ] && [ "$status" -eq 3 ] && holder_is "$p_m1" mv-1'
goes_on mv-1 mv-2
forks "$p_m2" mv-2
check "a conversation moved into the background takes its role along, with its claim's id" holder_is "$p_m2" mv-2
check "and its probe" [ "$(jq -r .probe.command "$moved_record")" = "$work/probe.sh" ]
move_time=$(jq -r 'select(.type == "continued-in" and .continuedInSessionId == "mv-2") | .timestamp' "$CLAUDE_CONFIG_DIR/projects/p/mv-1.jsonl" | tail -n 1)
check "from the time of the move on, not of the claim" [ "$(jq -r .movesAfter "$moved_record")" = "$move_time" ]
(cd "$moved" && env CLAUDE_PID="$p_m2" CLAUDE_CODE_SESSION_ID=mv-2 "$scripts/claim.sh" --rebind >/dev/null)
check "which a rebind of the same session keeps" [ "$(jq -r .movesAfter "$moved_record")" = "$move_time" ]
check "and the new session hears so" eval '[ "$status" -eq 2 ] && contains "moved here from Claude Code session mv-1" && contains "There is nothing to claim"'
check "and the log names the move" eval '[ "$(tail -n 1 "$CLAUDE_CONFIG_DIR/anderton/takeovers.log" | jq -r "\"\(.from.sessionId) \(.to.sessionId) \(.followed)\"")" = "mv-1 mv-2 true" ]'
turn mv-1 "used here again, later"
set +e
out=$(watch_in mv-1 "$moved" | env CLAUDE_PID="$p_m1" "$scripts/watch.sh" 2>&1); status=$?
(cd "$moved" && env CLAUDE_PID="$p_m1" CLAUDE_CODE_SESSION_ID=mv-1 "$scripts/claim.sh" --rebind >/dev/null 2>&1); rebound=$?
(cd "$moved" && env CLAUDE_PID="$p_m1" CLAUDE_CODE_SESSION_ID=mv-1 "$scripts/claim.sh" >/dev/null 2>&1); claimed=$?
set -e
check "the old session, used again, is refused" [ "$status:$rebound:$claimed" = 0:3:3 ]
check "and does not take it back" eval '[ -z "$out" ] && holder_is "$p_m2" mv-2'
# Handed back to the old session by a take-over, with no turn there since the move: that move counts no more.
goes_on mv-1 mv-2
(cd "$moved" && env CLAUDE_PID="$p_m1" CLAUDE_CODE_SESSION_ID=mv-1 "$scripts/claim.sh" --take-over >/dev/null)
moved_claim=$(jq -r .claimId "$moved_record")
forks "$p_m2" mv-2
check "a take-over back stands against the move before it" holder_is "$p_m1" mv-1
goes_on mv-1 mv-2 "$(jq -r .movesAfter "$moved_record")"
forks "$p_m2" mv-2
check "and against one in the same millisecond" holder_is "$p_m1" mv-1
moves_logged() { grep -c '"followed":true' "$CLAUDE_CONFIG_DIR/anderton/takeovers.log" || true; }
rebind_as() { # rebind_as <pid> <id>: sets $status
  set +e
  (cd "$moved" && env CLAUDE_PID="$1" CLAUDE_CODE_SESSION_ID="$2" "$scripts/claim.sh" --rebind >/dev/null 2>&1); status=$?
  set -e
}
logged_before=$(moves_logged)
rebind_as "$p_m2" mv-2
check "asked for directly too" [ "$status" -eq 3 ]
check "with nothing logged" [ "$(moves_logged)" = "$logged_before" ]
# Another hook, or the owner, puts the new session in charge after this hook has found the move: only the call that made the
# move says so. head ends that search, so the stand-in for it does what the other one would.
overtaken() { # overtaken <claim.sh option>: runs the hook for mv-2, whose watch then runs; sets $out
  mkdir -p "$work/overtaken"
  printf '#!/bin/sh\nif [ ! -e "%s" ]; then : > "%s"; (cd "%s" && CLAUDE_PID=%s CLAUDE_CODE_SESSION_ID=mv-2 "%s" %s >/dev/null 2>&1); fi\nexec "%s" "$@"\n' \
    "$work/overtaken/done" "$work/overtaken/done" "$moved" "$p_m2" "$scripts/claim.sh" "$1" "$(command -v head)" > "$work/overtaken/head"
  chmod +x "$work/overtaken/head"
  rm -f "$work/overtaken/done" "${moved_record%.json}.watch"
  printf '{"session_id":"mv-2","cwd":"%s","hook_event_name":"SessionStart","source":"fork"}' "$moved" |
    env PATH="$work/overtaken:$PATH" CLAUDE_PID="$p_m2" ANDERTON_WATCH_TICK=0.05 "$scripts/watch.sh" --claude-resume > "$work/overtaken/out" 2>&1 &
  overtaken_watch=$!
  sleepers="$sleepers $overtaken_watch"
  for _ in $(seq 1 100); do [ ! -s "${moved_record%.json}.watch" ] || break; sleep 0.1; done
  kill "$overtaken_watch" 2>/dev/null || true
  wait "$overtaken_watch" 2>/dev/null || true
  out=$(cat "$work/overtaken/out")
}
goes_on mv-1 mv-2
overtaken --rebind
check "of two hooks that find the same move, one makes it, logs it once and tells of it" \
  eval '[ -e "$work/overtaken/done" ] && holder_is "$p_m2" mv-2 && [ -z "$out" ] && [ "$(moves_logged)" = "$((logged_before + 1))" ]'
(cd "$moved" && env CLAUDE_PID="$p_m1" CLAUDE_CODE_SESSION_ID=mv-1 "$scripts/claim.sh" --take-over >/dev/null)
goes_on mv-1 mv-2
overtaken --take-over
moved_claim=$(jq -r .claimId "$moved_record")
check "and after a take-over by the new session itself, none does" \
  eval '[ -e "$work/overtaken/done" ] && holder_is "$p_m2" mv-2 && [ -z "$out" ] && [ "$(moves_logged)" = "$((logged_before + 1))" ]'
(cd "$moved" && env CLAUDE_PID="$p_m1" CLAUDE_CODE_SESSION_ID=mv-1 "$scripts/claim.sh" --take-over >/dev/null)
moved_claim=$(jq -r .claimId "$moved_record")
goes_on mv-1 mv-2
second_move=$(now_exact)
forks "$p_m2" mv-2
check "and a new move counts again" holder_is "$p_m2" mv-2
# Moved on before the role followed it: that move counts, however late the claim. A session that has moved on itself gets
# nothing, though the one after it is still starting and not registered.
moved_session mv-late; p_ml=$pid
mv "$CLAUDE_CONFIG_DIR/sessions/$p_ml.json" "$work/mv-late.json"
goes_on mv-2 mv-late "$second_move"
forks "$p_ml" mv-late
check "a session not registered yet gets no role" holder_is "$p_m2" mv-2
mv "$work/mv-late.json" "$CLAUDE_CONFIG_DIR/sessions/$p_ml.json"
forks "$p_ml" mv-late
check "and once it is, one moved before the claim it follows was made" holder_is "$p_ml" mv-late
goes_on mv-late mv-2b
goes_on mv-2b mv-unregistered
moved_session mv-2b-other; p_m2b=$pid
jq -c '.sessionId = "mv-2b"' "$CLAUDE_CONFIG_DIR/sessions/$p_m2b.json" > "$work/bg.tmp" && mv "$work/bg.tmp" "$CLAUDE_CONFIG_DIR/sessions/$p_m2b.json"
forks "$p_m2b" mv-2b
check "a session that moved on to one still starting leaves the role to that one" holder_is "$p_ml" mv-late
turn mv-2b "used here again"
forks "$p_m2b" mv-2b
check "and used again since, it does not get it either" holder_is "$p_ml" mv-late
moved_session mv-unregistered; p_mu=$pid
forks "$p_mu" mv-unregistered
check "nor does that one then: every move on the way needs no turn after it" holder_is "$p_ml" mv-late
(cd "$moved" && env CLAUDE_PID="$p_m2" CLAUDE_CODE_SESSION_ID=mv-2 "$scripts/claim.sh" --take-over >/dev/null)
moved_claim=$(jq -r .claimId "$moved_record")
# Moved three times before the role followed at all, the last but one ended: only the newest live session gets it.
moved_session mv-3; p_m3=$pid
moved_session mv-4; p_m4=$pid
goes_on mv-2 mv-3
goes_on mv-3 mv-ended
goes_on mv-ended mv-4
forks "$p_m3" mv-3
check "a session whose own conversation went on, however far, in a live one gets no role" holder_is "$p_m2" mv-2
registry "$p_m4" idle
jq -c '.kind = "bg"' "$CLAUDE_CONFIG_DIR/sessions/$p_m4.json" > "$work/bg.tmp" && mv "$work/bg.tmp" "$CLAUDE_CONFIG_DIR/sessions/$p_m4.json"
set +e
out=$(watch_in mv-4 "$moved" | env CLAUDE_PID="$p_m4" "$scripts/watch.sh" 2>&1); status=$?
set -e
check "the newest does, over all moves, at a turn's end too" eval 'holder_is "$p_m4" mv-4 && [ "$status" -eq 2 ] && contains "session mv-2"'
# After /clear the holder's process runs a session its claim does not name yet: the move is recorded in that one's transcript.
jq -c '.sessionId = "mv-5"' "$CLAUDE_CONFIG_DIR/sessions/$p_m4.json" > "$work/bg.tmp" && mv "$work/bg.tmp" "$CLAUDE_CONFIG_DIR/sessions/$p_m4.json"
turn mv-5
moved_session mv-6; p_m6=$pid
goes_on mv-5 mv-6
forks "$p_m6" mv-6
check "a conversation cleared and then moved takes the role along" holder_is "$p_m6" mv-6
# A move that is found but refused, here while the old session still reads as in a turn, is tried again by the same hook.
# Its wait between two tries is where the old session comes to rest.
rests_between() { # rests_between <pid>: makes that session idle at the hook's first wait
  mkdir -p "$work/rests"
  rm -f "$work/rests/done"
  registry "$1" idle
  cp "$CLAUDE_CONFIG_DIR/sessions/$1.json" "$work/rests/idle.json"
  registry "$1" busy
  printf '#!/bin/sh\nif [ ! -e "%s" ]; then : > "%s"; cp "%s" "%s"; fi\nexec "%s" "$@"\n' "$work/rests/done" "$work/rests/done" \
    "$work/rests/idle.json" "$CLAUDE_CONFIG_DIR/sessions/$1.json" "$(command -v sleep)" > "$work/rests/sleep"
  chmod +x "$work/rests/sleep"
}
moved_session mv-7; p_m7=$pid
goes_on mv-6 mv-7
rests_between "$p_m6"
PATH="$work/rests:$PATH" forks "$p_m7" mv-7
check "a move refused at first is made by the same start of the session" \
  eval '[ -e "$work/rests/done" ] && [ "$status" -eq 2 ] && holder_is "$p_m7" mv-7'
moved_session mv-8; p_m8=$pid
goes_on mv-7 mv-8
jq -c '.kind = "bg"' "$CLAUDE_CONFIG_DIR/sessions/$p_m8.json" > "$work/bg.tmp" && mv "$work/bg.tmp" "$CLAUDE_CONFIG_DIR/sessions/$p_m8.json"
rests_between "$p_m7"
set +e
out=$(watch_in mv-8 "$moved" | env PATH="$work/rests:$PATH" CLAUDE_PID="$p_m8" "$scripts/watch.sh" 2>&1); status=$?
set -e
check "or by the same end of a turn" eval '[ -e "$work/rests/done" ] && [ "$status" -eq 2 ] && holder_is "$p_m8" mv-8'
goes_on mv-8 mv-unwritten
set +e
out=$("$scripts/claude-worker.py" continuation "$CLAUDE_CONFIG_DIR" "$moved_record" mv-8 mv-unwritten 2>&1); status=$?
set -e
check "a session with no transcript yet is no place a conversation is known to have gone to" eval '[ "$status" -eq 3 ] && [ -z "$out" ]'
for p in "$p_m1" "$p_m1b" "$p_m2" "$p_ml" "$p_m2b" "$p_mu" "$p_m3" "$p_m4" "$p_m6" "$p_m7" "$p_m8"; do
  kill "$p" 2>/dev/null || true
  wait "$p" 2>/dev/null || true
  rm -f "$CLAUDE_CONFIG_DIR/sessions/$p.json"
done
rm -f "$moved_record"

# Real workers of an Anderton whose conversation moves: their records name the new session from then on, and nobody else.
git -C "$moved" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
moved_session mw-1; p_w1=$pid
(cd "$moved" && env CLAUDE_PID="$p_w1" CLAUDE_CODE_SESSION_ID=mw-1 "$scripts/claim.sh" >/dev/null)
as_mover() { # as_mover <pid> <id> <command...>: in the repository; sets $out and $status
  local p=$1 id=$2
  shift 2
  set +e
  out=$(cd "$moved" && env CLAUDE_PID="$p" CLAUDE_CODE_SESSION_ID="$id" "$@" 2>&1)
  status=$?
  set -e
}
worker_pids=""
for name in mw-named mw-socket mw-stuck; do
  as_mover "$p_w1" mw-1 env "${tmux_env[@]}" FAKE_TMUX_WINDOW=@9 "$scripts/spawn.sh" --mode acceptEdits --model opus --effort high "$name" <<'BRIEF'
Fix the export.
BRIEF
  check "$name is started by the Anderton that will move" [ "$status" -eq 0 ]
  mw_sid=$(jq -r .claudeLaunchId "$CLAUDE_CONFIG_DIR/anderton/workers/$name.json")
  spawn; session "$pid" "$mw_sid" "$(jq -r .dir "$CLAUDE_CONFIG_DIR/anderton/workers/$name.json")" "$name" "$(date +%s)000"
  worker_pids="$worker_pids $pid"
done
mw_worker() { # mw_worker <name>: sets $hc_sid, $hc_t and $hc_dir to that worker's
  hc_sid=$(jq -r .claudeLaunchId "$CLAUDE_CONFIG_DIR/anderton/workers/$1.json")
  hc_dir=$(jq -r .dir "$CLAUDE_CONFIG_DIR/anderton/workers/$1.json")
  hc_t=$(ls "$CLAUDE_CONFIG_DIR"/projects/*/"$hc_sid.jsonl")
}
mw_says() { # mw_says <to>: the worker's RESULT:, through report-gate.sh and, when it lets it pass, into its transcript
  gate "$hc_sid" "$hc_dir" "$1" '"RESULT: export fixed\nOpen: none"'
  [ "$status" -eq 0 ] || return 0
  hc_add "$(jq -nc --arg to "$1" --arg id "$call" '{type: "assistant", message: {content: [{type: "tool_use", id: $id, name: "SendMessage",
    input: {to: $to, message: "RESULT: export fixed\nOpen: none"}}]}}')"
  hc_add "$(jq -nc --arg id "$call" '{type: "user", message: {role: "user", content: [{type: "tool_result", tool_use_id: $id,
    content: [{type: "text", text: "{\"success\":true,\"message\":\"sent\"}"}]}]}}')"
}
mw_told() { # mw_told <pid> <text>: a message the worker gets from the session that process runs
  hc_add "$(jq -nc --arg p "$1" --arg text "$2" '{type: "user", isMeta: true, origin: {kind: "peer", from: "uds:/run/user/1000/cc-socks/\($p).sock",
    verifiedPeerPid: $p, name: "mover", body: $text}, message: {role: "user", content: "Another Claude session sent a message:"}}')"
}
mw_retire() { : >"$FAKE_LOG.killed"; as_mover "$p_w2" mw-2 env "${tmux_env[@]}" FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" "$@"; }
moved_session mw-2; p_w2=$pid
mkdir "$CLAUDE_CONFIG_DIR/anderton/workers/mw-stuck.json.lock"
goes_on mw-1 mw-2
forks "$p_w2" mw-2
spawned_by() { jq -r '"\(.spawner) \(.spawnerSession)"' "$CLAUDE_CONFIG_DIR/anderton/workers/$1.json"; }
check "with the role, the records of its workers go to the new session" \
  [ "$(spawned_by mw-named), $(spawned_by mw-socket)" = "mover mw-2, mover mw-2" ]
check "which hears whom to tell" contains "These workers now report to this session: mw-named, mw-socket."
check "one whose record could not be changed keeps it, and does not stop the move" \
  [ "$(spawned_by mw-stuck) $(jq -r .sessionId "$moved_record")" = "mover mw-1 mw-2" ]
check "and is named, with the way out" contains "still name the earlier session: mw-stuck. For each, run $scripts/adopt.sh <name>."
as_mover "$p_w2" mw-2 "$scripts/adopt.sh" mw-stuck
check "which refuses while the record stays locked" eval '[ "$status" -eq 1 ] && contains "mw-stuck.json.lock"'
rmdir "$CLAUDE_CONFIG_DIR/anderton/workers/mw-stuck.json.lock"
as_mover "$p_w1" mw-1 "$scripts/adopt.sh" mw-stuck
check "does nothing for the earlier session" eval '[ "$status" -eq 1 ] && [ "$(spawned_by mw-stuck)" = "mover mw-1" ]'
as_mover "$p_w2" mw-2 "$scripts/adopt.sh" mw-stuck
check "and then sets it right" eval '[ "$status" -eq 0 ] && [ "$(spawned_by mw-stuck)" = "mover mw-2" ]'

mw_worker mw-socket
mw_says mover
check "with the old tab open under the same name, a worker's report by name is held back" [ "$status" -eq 2 ]
mw_says "uds:/run/user/1000/cc-socks/$p_w2.sock"
check "and one to the new session's address goes out" [ "$status" -eq 0 ]
mw_told "$p_w2" "Take the import too."
mw_retire mw-socket --ended "import: dropped"
check "what the new holder says is its Anderton's, and the report to it counts at retirement" [ "$status" -eq 0 ]

mw_worker mw-named
mw_says "uds:/run/user/1000/cc-socks/$p_w2.sock"
mw_told "$p_w1" "Take the import as well."
mw_retire mw-named
check "what the earlier session says after that is not" eval '[ "$status" -eq 4 ] && contains "Take the import as well."'
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_w1.json"
spawn; p_wn=$pid; session "$p_wn" mw-namesake "$work" mover "$(date +%s)000"
mw_says mover
check "with the old tab closed, a report by name is held back while another session has that name" [ "$status" -eq 2 ]
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_wn.json"
mw_says mover
check "and goes out once only the new holder has it" [ "$status" -eq 0 ]
mw_retire mw-named
check "ending the hold" [ "$status" -eq 0 ]
mw_retire mw-stuck --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --ended "nothing was open"
for p in $worker_pids "$p_w1" "$p_w2" "$p_wn"; do
  kill "$p" 2>/dev/null || true
  wait "$p" 2>/dev/null || true
  rm -f "$CLAUDE_CONFIG_DIR/sessions/$p.json"
done
rm -f "$moved_record" "$CLAUDE_CONFIG_DIR"/anderton/workers/mw-*
unset ANDERTON_FOLLOW_WAIT

# Claude Code's in-place update execs its process: the same pid, session and procStart, a new registry startedAt.
export ANDERTON_WATCH_TICK=0.05
now_ms="$(date +%s)000"
execd="$work/execd"
mkdir -p "$execd"
git -C "$execd" init -q
execd_record=$(holder_path "$(project_root "$execd")")
spawn; p_ex=$pid
execd_as() { # execd_as <session id> <startedAt ms> [procStart]: the holder's registry entry, replaced whole as Claude Code does
  local f="$CLAUDE_CONFIG_DIR/sessions/$p_ex.json"
  jq -nc --argjson pid "$p_ex" --argjson at "$2" --arg sid "$1" --arg cwd "$execd" --arg ps "${3:-$(claude_proc_start "$p_ex")}" \
    '{pid: $pid, startedAt: $at, sessionId: $sid, cwd: $cwd, name: "exec-holder", kind: "interactive", procStart: $ps}' > "$f.tmp"
  mv "$f.tmp" "$f"
}
execd_as ex-1 "$now_ms"
spawn; p_ea=$pid; session "$p_ea" ea-1 "$execd" exec-asker
transcript ea-1 "$recent" asking "Before the question."
jq -nc --arg d "$execd" '{name: "exec-asker", dir: $d, spawner: "exec-holder"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/exec-asker.json"
(cd "$execd" && env CLAUDE_PID="$p_ex" CLAUDE_CODE_SESSION_ID=ex-1 "$scripts/claim.sh" >/dev/null)
claim_ms=$(jq -r .startedAt "$execd_record")
exec_ms="$(( $(date +%s) + 172800 ))000"
execd_as ex-1 "$exec_ms"
check "a holder exec'd in place under the same session keeps its claim live" [ "$(claim_state "$execd_record")" = live ]
check "  and its tools still find its claim" \
  eval '[ "$(cd "$execd" && CLAUDE_PID="$p_ex" CLAUDE_CODE_SESSION_ID=ex-1 bash -c ". \"\$1/session-lib.sh\" && caller_claim \"\$(invoking_root)\"" _ "$scripts")" = "$execd_record" ]'
execd_as ex-other "$exec_ms"
check "its pid registered for another session does not hold it" [ "$(claim_state "$execd_record")" = gone ]
# A claim that records procStart proves its process by that (below); these judge an earlier version's, without it, by the
# registry entry.
cp "$execd_record" "$work/execd-record.bak"
jq -c 'del(.procStart)' "$work/execd-record.bak" > "$execd_record"
execd_as ex-1 "$exec_ms" "Thu Jan  1 00:00:07 1970"
check "nor does a stale entry of its session whose pid now runs another process" [ "$(claim_state "$execd_record")" = gone ]
check "  which leaves its role vacant" [ "$(role_liveness "$execd_record")" = vacant ]
jq -nc --argjson pid "$p_ex" --argjson at "$exec_ms" --arg cwd "$execd" \
  '{pid: $pid, startedAt: $at, sessionId: "ex-1", cwd: $cwd, name: "exec-holder"}' > "$CLAUDE_CONFIG_DIR/sessions/$p_ex.json"
check "  as does one an earlier Claude Code wrote with no procStart, once its pid runs something else" \
  [ "$(role_liveness "$execd_record")" = vacant ]
mv "$work/execd-record.bak" "$execd_record"
check "  but a claim that records its process's procStart stays live beside that entry, its startedAt bumped" \
  [ "$(claim_state "$execd_record")" = live ]

# A Claude claim records its holder's procStart, so the process that claimed, not the registry's startedAt, is the holder.
spawn; p_ps=$pid
psd="$work/procstart"
mkdir -p "$psd"
git -C "$psd" init -q
ps_record=$(holder_path "$(project_root "$psd")")
ps_as() { # ps_as <startedAt ms> [procStart]: the holder's registry entry, replaced whole as Claude Code does
  local f="$CLAUDE_CONFIG_DIR/sessions/$p_ps.json"
  jq -nc --argjson pid "$p_ps" --argjson at "$1" --arg cwd "$psd" --arg ps "${2:-$(claude_proc_start "$p_ps")}" \
    '{pid: $pid, startedAt: $at, sessionId: "ps-1", cwd: $cwd, name: "ps-holder", kind: "interactive", procStart: $ps}' > "$f.tmp"
  mv "$f.tmp" "$f"
}
ps_as "$now_ms"
(cd "$psd" && env CLAUDE_PID="$p_ps" CLAUDE_CODE_SESSION_ID=ps-1 "$scripts/claim.sh" >/dev/null)
check "a Claude claim records its holder's procStart" [ "$(jq -r '.procStart // empty' "$ps_record")" = "$(claude_proc_start "$p_ps")" ]
ps_as "$(( $(date +%s) + 172800 ))000"
check "an auto-update's new startedAt under the same pid and procStart leaves the holder live" [ "$(claim_state "$ps_record")" = live ]
check "  and its role live" [ "$(role_liveness "$ps_record")" = live ]
cp "$ps_record" "$work/ps-record.bak"
jq -c '.procStart = "Thu Jan  1 00:00:07 1970"' "$work/ps-record.bak" > "$ps_record"
check "a claim whose pid now runs another process than the one that claimed is gone, though the registry names its session" \
  [ "$(claim_state "$ps_record")" = gone ]
jq -c 'del(.procStart)' "$work/ps-record.bak" > "$ps_record"
check "a claim an earlier version wrote, with no procStart, is judged by the registry entry as before" [ "$(claim_state "$ps_record")" = live ]
ps_as "$(( $(date +%s) + 172800 ))000" "Thu Jan  1 00:00:07 1970"
check "  which, naming another process start, leaves it gone" [ "$(claim_state "$ps_record")" = gone ]
jq -c '.procStart = "Thu Jan  1 00:00:07 1970"' "$work/ps-record.bak" > "$ps_record"
jq -nc --argjson pid "$p_ps" --argjson at "$(( $(date +%s) - $(proc_age "$p_ps") ))000" --arg cwd "$psd" \
  '{pid: $pid, startedAt: $at, sessionId: "ps-1", cwd: $cwd, name: "ps-holder"}' > "$CLAUDE_CONFIG_DIR/sessions/$p_ps.json"
check "a role whose claim recorded another process start is vacant, though a registry entry with no procStart and a close startedAt names its session" \
  [ "$(role_liveness "$ps_record")" = vacant ]
spawn; p_ps2=$pid
jq -nc --argjson pid "$p_ps2" --argjson at "$(date +%s)000" --arg cwd "$psd" --arg ps "$(claude_proc_start "$p_ps2")" \
  '{pid: $pid, startedAt: $at, sessionId: "ps-1", cwd: $cwd, name: "ps-holder", procStart: $ps}' > "$CLAUDE_CONFIG_DIR/sessions/$p_ps2.json"
check "  but live once its session runs on in another process, as after claude --resume" [ "$(role_liveness "$ps_record")" = live ]
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_ps2.json"
mv "$work/ps-record.bak" "$ps_record"
# Worker ownership and permission routing judge the claim's process the same way.
jq -nc --argjson pid "$p_ps" --argjson at "$now_ms" --arg cwd "$psd" --arg ps "$(claude_proc_start "$p_ps")" \
  '{pid: $pid, startedAt: $at, sessionId: "ps-cleared", cwd: $cwd, name: "ps-holder", procStart: $ps}' > "$CLAUDE_CONFIG_DIR/sessions/$p_ps.json"
check "holds_process accepts the claim's own process under a new session id" holds_process "$CLAUDE_CONFIG_DIR/sessions/$p_ps.json" "$ps_record"
ps_scoped=$(holder_path "$(project_root "$psd")" ps-scope)
jq -c '.scope = "ps-scope"' "$ps_record" > "$ps_scoped"
jq -nc '{name: "ps-worker", spawner: "ps-holder", spawnerSession: "ps-1", spawnerScope: "ps-scope"}' > "$work/ps-worker.json"
check "spawner_holding finds the claim whose process runs" [ "$(spawner_holding "$work/ps-worker.json" "$(project_root "$psd")")" = "$ps_scoped" ]
cp "$ps_record" "$work/ps-record.bak"
jq -c '.procStart = "Thu Jan  1 00:00:07 1970"' "$work/ps-record.bak" > "$ps_record"
jq -c '.procStart = "Thu Jan  1 00:00:07 1970"' "$ps_scoped" > "$ps_scoped.tmp" && mv "$ps_scoped.tmp" "$ps_scoped"
check "holds_process refuses a claim whose pid now runs another process" \
  eval '! holds_process "$CLAUDE_CONFIG_DIR/sessions/$p_ps.json" "$ps_record"'
check "spawner_holding refuses it too" [ -z "$(spawner_holding "$work/ps-worker.json" "$(project_root "$psd")")" ]
jq -nc --argjson pid "$p_ps" --argjson at "$(( $(date +%s) - $(proc_age "$p_ps") ))000" --arg cwd "$psd" \
  '{pid: $pid, startedAt: $at, sessionId: "ps-1", cwd: $cwd, name: "ps-holder"}' > "$CLAUDE_CONFIG_DIR/sessions/$p_ps.json"
check "holds_process refuses it though that pid's registry entry carries the claim's own session id" \
  eval '! holds_process "$CLAUDE_CONFIG_DIR/sessions/$p_ps.json" "$ps_record"'
check "  and so does spawner_holding" [ -z "$(spawner_holding "$work/ps-worker.json" "$(project_root "$psd")")" ]
spawn; p_ps3=$pid
jq -nc --argjson pid "$p_ps3" --argjson at "$now_ms" --arg cwd "$psd" --arg ps "$(claude_proc_start "$p_ps3")" \
  '{pid: $pid, startedAt: $at, sessionId: "ps-1", cwd: $cwd, name: "ps-holder", procStart: $ps}' > "$CLAUDE_CONFIG_DIR/sessions/$p_ps3.json"
check "  while its session resumed in another process still holds for both" \
  eval 'holds_process "$CLAUDE_CONFIG_DIR/sessions/$p_ps3.json" "$ps_record" && [ "$(spawner_holding "$work/ps-worker.json" "$(project_root "$psd")")" = "$ps_scoped" ]'
rm -f "$CLAUDE_CONFIG_DIR/sessions/$p_ps3.json"
rm -f "$ps_scoped" "$work/ps-worker.json"
mv "$work/ps-record.bak" "$ps_record"

# Claude Code reads a watch's exit and wake through a socket pair per Stop hook, and its ends are close-on-exec.
# reply_channel <out file> <command...>: runs the command with stdout and stderr on one end of a socket pair, the other
# held by a separate process that copies what it reads into the file and stands for Claude Code's end; sets
# $channel_end to that process, which closing the channel means ending. The command's own parent is not that process.
reply_channel() {
  python3 -c 'import os, socket, sys
a, b = socket.socketpair()
if os.fork() == 0:
    a.close()
    os.dup2(b.fileno(), 1)
    os.dup2(b.fileno(), 2)
    os.execvp(sys.argv[2], sys.argv[2:])
b.close()
with open(sys.argv[1], "wb") as out:
    while True:
        data = a.recv(4096)
        if not data:
            break
        out.write(data)
        out.flush()' "$@" &
  channel_end=$!
  sleepers="$sleepers $channel_end"
}
until_gone() { # until_gone <pid>: true once that process has ended, within 30 seconds
  for _ in $(seq 1 300); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done
  return 1
}
watch_named() { # watch_named <pid>: true once the role's watch file names that process, within 10 seconds
  for _ in $(seq 1 100); do [ "$(cut -d" " -f1 "${execd_record%.json}.watch" 2>/dev/null)" != "$1" ] || return 0; sleep 0.1; done
  return 1
}

# The watch from before the exec, its reply channel closed, ends; the next Stop's watch, started at once, waits for it
# however long that takes: here the old watch's lock helper is held stopped for several seconds before it notices.
execd_as ex-1 "$claim_ms"
export ANDERTON_WATCH_TICK=30
rm -f "${execd_record%.json}.watch"
watch_in ex-1 "$execd" > "$work/execd-stop.json"
reply_channel "$work/execd-old.out" bash -c '"$1" < "$2"' stop-hook "$scripts/watch.sh" "$work/execd-stop.json"
for _ in $(seq 1 100); do [ ! -s "${execd_record%.json}.watch" ] || break; sleep 0.1; done
old_watch=$(cut -d" " -f1 "${execd_record%.json}.watch" 2>/dev/null)
for _ in $(seq 1 100); do
  if pgrep -P "${old_watch:-0}" -x sleep >/dev/null; then break; fi
  sleep 0.1
done
old_helper=$(pgrep -P "${old_watch:-0}" -f fcntl | head -n 1 || true)
check "fixture: the watch from before the exec holds the role's watch, asleep between scans" \
  eval '[ -n "$old_watch" ] && [ -n "$old_helper" ] && pgrep -P "$old_watch" -x sleep >/dev/null'
hold_up "$old_helper"
export ANDERTON_WATCH_TICK=0.05
execd_as ex-1 "$exec_ms"
registry "$p_ea" waiting "permission prompt"
kill "$channel_end"
watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/execd-new.out" 2>&1 &
new_watch=$!
sleepers="$sleepers $new_watch"
sleep 6
check "the next Stop's watch waits while the old one's helper is held up" eval 'kill -0 "$new_watch" && [ ! -s "$work/execd-new.out" ]'
kill -CONT "$old_helper"
until_gone "$new_watch" || kill "$new_watch" 2>/dev/null || true
set +e; wait "$new_watch"; status=$?; set -e
out=$(cat "$work/execd-new.out")
check "  and once it has gone, is the one watch, and wakes the holder" \
  eval '[ "$status" -eq 2 ] && contains "=== exec-asker (worker)  $execd" && ! kill -0 "$old_watch" 2>/dev/null'
check "  and rebinds the claim to the new start time" [ "$(jq -r .startedAt "$execd_record")" = "$exec_ms" ]
kill "$old_watch" 2>/dev/null || true
check "the watch whose reply channel Claude Code closed woke no one" eval '! grep -q "Anderton watch" "$work/execd-old.out"'
registry "$p_ea" idle

helper_of() { # helper_of <watch pid>: the pid of the lock helper it starts, once it has one and has named itself, within ten seconds
  local h="" _
  for _ in $(seq 1 100); do
    h=$(pgrep -P "$1" -f fcntl | head -n 1 || true)
    if [ -n "$h" ] && [ "$(cut -d" " -f1 "${execd_record%.json}.watch.next" 2>/dev/null)" = "$1" ]; then break; fi
    sleep 0.1
  done
  printf '%s' "$h"
}
# After an exec, two Stops of the new process wait behind the watch from before it. The newer names itself, then ends
# without taking its token away; the older, finding a token whose process has gone, names itself again and is the one
# watch once the watch from before the exec ends.
execd_as ex-1 "$claim_ms"
export ANDERTON_WATCH_TICK=30
rm -f "${execd_record%.json}.watch" "${execd_record%.json}.watch.next"
reply_channel "$work/seq-old.out" bash -c '"$1" < "$2"' stop-hook "$scripts/watch.sh" "$work/execd-stop.json"
for _ in $(seq 1 100); do [ ! -s "${execd_record%.json}.watch" ] || break; sleep 0.1; done
old_watch=$(cut -d" " -f1 "${execd_record%.json}.watch" 2>/dev/null)
for _ in $(seq 1 100); do
  if pgrep -P "${old_watch:-0}" -x sleep >/dev/null; then break; fi
  sleep 0.1
done
old_helper=$(pgrep -P "${old_watch:-0}" -f fcntl | head -n 1 || true)
check "fixture: the watch from before the exec holds the role's watch" eval '[ -n "$old_helper" ]'
hold_up "$old_helper"
export ANDERTON_WATCH_TICK=0.05
execd_as ex-1 "$exec_ms"
kill "$channel_end"
watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/seq-older.out" 2>&1 &
older=$!
sleepers="$sleepers $older"
older_helper=$(helper_of "$older")
check "fixture: the older Stop's watch waits" eval '[ -n "$older_helper" ] && [ "$(cut -d" " -f1 "${execd_record%.json}.watch.next")" = "$older" ]'
hold_up "$older_helper"
watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/seq-newer.out" 2>&1 &
newer=$!
sleepers="$sleepers $newer"
newer_helper=$(helper_of "$newer")
check "fixture: the newer Stop's watch names itself" eval '[ -n "$newer_helper" ] && [ "$(cut -d" " -f1 "${execd_record%.json}.watch.next")" = "$newer" ]'
kill -KILL "$newer_helper" "$newer" 2>/dev/null || true
wait "$newer" 2>/dev/null || true
check "fixture: the newer one has ended, its token left behind" \
  eval '! kill -0 "$newer" 2>/dev/null && [ "$(cut -d" " -f1 "${execd_record%.json}.watch.next")" = "$newer" ]'
kill -CONT "$older_helper"
sleep 1
check "the older waiter, finding a token whose process has gone, keeps waiting and names itself again" \
  eval 'kill -0 "$older" && [ "$(cut -d" " -f1 "${execd_record%.json}.watch.next")" = "$older" ]'
now_ms=$((now_ms + 1000))
registry "$p_ea" waiting "permission prompt"
kill -CONT "$old_helper"
until_gone "$older" || kill "$older" 2>/dev/null || true
set +e; wait "$older"; status=$?; set -e
check "  and once the watch from before the exec ends, is the one watch, and wakes the holder" \
  eval '[ "$status" -eq 2 ] && grep -qF "=== exec-asker (worker)  $execd" "$work/seq-older.out" && ! kill -0 "$old_watch" 2>/dev/null'
check "  taking its token away as it stopped waiting" [ ! -e "${execd_record%.json}.watch.next" ]
kill "$old_watch" 2>/dev/null || true
registry "$p_ea" idle

# The same, with the newer one killed but not reaped (its parent never waits for it): a process that has ended shows its
# start time until it is reaped, and still counts as gone.
execd_as ex-1 "$claim_ms"
export ANDERTON_WATCH_TICK=30
rm -f "${execd_record%.json}.watch" "${execd_record%.json}.watch.next"
reply_channel "$work/zseq-old.out" bash -c '"$1" < "$2"' stop-hook "$scripts/watch.sh" "$work/execd-stop.json"
for _ in $(seq 1 100); do [ ! -s "${execd_record%.json}.watch" ] || break; sleep 0.1; done
old_watch=$(cut -d" " -f1 "${execd_record%.json}.watch" 2>/dev/null)
for _ in $(seq 1 100); do
  if pgrep -P "${old_watch:-0}" -x sleep >/dev/null; then break; fi
  sleep 0.1
done
old_helper=$(pgrep -P "${old_watch:-0}" -f fcntl | head -n 1 || true)
check "fixture: the watch from before the exec holds the role's watch, again" eval '[ -n "$old_helper" ]'
hold_up "$old_helper"
export ANDERTON_WATCH_TICK=0.05
execd_as ex-1 "$exec_ms"
kill "$channel_end"
watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/zseq-older.out" 2>&1 &
older=$!
sleepers="$sleepers $older"
older_helper=$(helper_of "$older")
check "fixture: the older Stop's watch waits, again" eval '[ -n "$older_helper" ]'
hold_up "$older_helper"
python3 -c 'import subprocess, sys, time
p = subprocess.Popen(sys.argv[3:], stdin=open(sys.argv[1]), stdout=open(sys.argv[2], "w"), stderr=subprocess.STDOUT)
print(p.pid, flush=True)
time.sleep(3600)' "$work/execd-stop.json" "$work/zseq-newer.out" "$scripts/watch.sh" > "$work/zseq-newer.pid" &
unreaping=$!
sleepers="$sleepers $unreaping"
for _ in $(seq 1 100); do [ ! -s "$work/zseq-newer.pid" ] || break; sleep 0.1; done
newer=$(cat "$work/zseq-newer.pid")
newer_helper=$(helper_of "${newer:-0}")
check "fixture: the newer Stop's watch names itself, again" eval '[ -n "$newer_helper" ] && [ "$(cut -d" " -f1 "${execd_record%.json}.watch.next")" = "$newer" ]'
kill -KILL "$newer_helper" "$newer" 2>/dev/null || true
sleep 0.5
check "fixture: the newer one has ended, unreaped, its token left behind" \
  eval '[ "$(ps -o stat= -p "$newer" | cut -c1)" = Z ] && [ "$(cut -d" " -f1 "${execd_record%.json}.watch.next")" = "$newer" ]'
kill -CONT "$older_helper"
sleep 1
check "the older waiter, finding a token whose process has ended unreaped, keeps waiting and names itself again" \
  eval 'kill -0 "$older" && [ "$(cut -d" " -f1 "${execd_record%.json}.watch.next")" = "$older" ]'
now_ms=$((now_ms + 1000))
registry "$p_ea" waiting "input needed"
kill -CONT "$old_helper"
until_gone "$older" || kill "$older" 2>/dev/null || true
set +e; wait "$older"; status=$?; set -e
check "  and once the watch from before the exec ends, is the one watch, and wakes the holder" \
  eval '[ "$status" -eq 2 ] && grep -qF "=== exec-asker (worker)  $execd" "$work/zseq-older.out" && ! kill -0 "$old_watch" 2>/dev/null'
kill "$unreaping" "$old_watch" 2>/dev/null || true
registry "$p_ea" idle

# Each turn's Stop hook keeps running beside the earlier ones, so every turn the holder's watch did not end adds a
# Stop's watch beside it: only the newest waits.
watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/incumbent.out" 2>&1 &
incumbent=$!
sleepers="$sleepers $incumbent"
check "fixture: a watch holds the role's watch" watch_named "$incumbent"
turn_watches=""
for n in 1 2 3 4 5; do
  watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/turn$n.out" 2>&1 &
  newest=$!
  turn_watches="$turn_watches $newest"
  sleepers="$sleepers $newest"
  sleep 1
done
sleep 1.5
waiting=0
for w in $turn_watches; do if kill -0 "$w" 2>/dev/null; then waiting=$((waiting + 1)); fi; done
check "five turns' Stop hooks behind a live watch leave one waiting, the newest" \
  eval '[ "$waiting" -eq 1 ] && kill -0 "$newest" && kill -0 "$incumbent"'
# A watch that started before the newest but names itself after it, as a Stop held up across an exec could, does not
# send the newest away: the newest names itself again.
printf '%s %s\n' "$p_ex" "$(claude_proc_start "$p_ex")" > "${execd_record%.json}.watch.next.tmp"
mv -f "${execd_record%.json}.watch.next.tmp" "${execd_record%.json}.watch.next"
sleep 1
check "  and one that started earlier but named itself later does not send it away" \
  eval 'kill -0 "$newest" && [ "$(cut -d" " -f1 "${execd_record%.json}.watch.next")" = "$newest" ]'
now_ms=$((now_ms + 1000))
registry "$p_ea" waiting "input needed"
set +e; wait "$incumbent"; status=$?; set -e
check "  which takes the job once the watch before it has woken the holder" eval '[ "$status" -eq 2 ] && watch_named "$newest"'
kill "$newest" 2>/dev/null || true
wait "$newest" 2>/dev/null || true
registry "$p_ea" idle

# The newest waiter whose own reply channel closes leaves, and the watch it waited for keeps working.
watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/incumbent.out" 2>&1 &
incumbent=$!
sleepers="$sleepers $incumbent"
check "fixture: a watch holds the role's watch" watch_named "$incumbent"
# Its hook wrapper stays: only the channel closes.
reply_channel "$work/waiter.out" bash -c '"$1" < "$2"' stop-hook "$scripts/watch.sh" "$work/execd-stop.json"
sleep 2
waiter_wrapper=$(pgrep -P "$channel_end" | head -n 1 || true)
waiter=$(pgrep -P "${waiter_wrapper:-0}" -f watch.sh | head -n 1 || true)
check "the newest waiter waits while its reply channel is open" eval '[ -n "$waiter" ] && kill -0 "$waiter"'
kill "$channel_end" 2>/dev/null || true
check "  and leaves once it closes" until_gone "$waiter"
now_ms=$((now_ms + 1000))
registry "$p_ea" waiting "permission prompt"
set +e; wait "$incumbent"; status=$?; set -e
check "  while the watch it waited for keeps working, and wakes the holder" eval '[ "$status" -eq 2 ] && ! grep -q "Anderton watch" "$work/waiter.out"'
registry "$p_ea" idle

# A watch that holds the role's lock is never signalled by a new Stop's watch, whatever the file says of it: here the
# file names another holder's watch, from another install, as after the role moved between the new watch's check and
# its read. The new watch waits for the lock.
(exec -a "bash $work/other-install/watch.sh" sleep 3600) >/dev/null 2>&1 &
other_watch=$!
sleepers="$sleepers $other_watch"
python3 -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(3600)' "${execd_record%.json}.watch.flock" "$work/other-locked" &
other_lock=$!
sleepers="$sleepers $other_lock"
for _ in $(seq 1 50); do [ ! -e "$work/other-locked" ] || break; sleep 0.1; done
printf '%s %s %s %s\n' "$other_watch" another-holder "$$" "$(claude_proc_start "$other_watch")" > "${execd_record%.json}.watch"
watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/execd-wait.out" 2>&1 &
waiting_watch=$!
sleepers="$sleepers $waiting_watch"
sleep 4
check "a new watch never signals the watch holding the lock" eval 'kill -0 "$other_watch" && kill -0 "$waiting_watch"'
kill "$waiting_watch" "$other_lock" "$other_watch" 2>/dev/null || true
rm -f "${execd_record%.json}.watch"

# Two Stop hooks at once: one holds the role's watch, and it alone wakes the holder.
watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/race-a.out" 2>&1 &
race_a=$!
watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/race-b.out" 2>&1 &
race_b=$!
sleepers="$sleepers $race_a $race_b"
sleep 2
holder_watch=$(cut -d" " -f1 "${execd_record%.json}.watch" 2>/dev/null)
check "two Stop hooks at once leave one holding the role's watch" \
  eval '{ [ "$holder_watch" = "$race_a" ] || [ "$holder_watch" = "$race_b" ]; } && kill -0 "$holder_watch"'
now_ms=$((now_ms + 1000))
registry "$p_ea" waiting "input needed"
set +e; wait "$holder_watch"; status=$?; set -e
sleep 1
check "  which alone wakes the holder" \
  eval '[ "$status" -eq 2 ] && [ "$(cat "$work/race-a.out" "$work/race-b.out" | grep -c "^=== exec-asker ")" -eq 1 ]'
kill "$race_a" "$race_b" 2>/dev/null || true
wait "$race_a" "$race_b" 2>/dev/null || true
registry "$p_ea" idle

# Watches an earlier version of this script starts, run from the commit before these changes (the checkout needs its
# history: CI fetches it whole). They take no OS lock, only the file naming them.
legacy_commit=78be6840c7d63c0726933928657c56b7b037f3df
legacy="$work/legacy"
mkdir -p "$legacy"
git -C "$scripts/../../.." archive "$legacy_commit" skills/anderton/scripts | tar -x -C "$legacy"
legacy_start() { # legacy_start: the earlier version's Stop-hook watch for the exec'd holder; sets $legacy_watch
  watch_in ex-1 "$execd" | ANDERTON_WATCH_TICK=0.2 "$legacy/skills/anderton/scripts/watch.sh" > "$work/legacy.out" 2>&1 &
  legacy_watch=$!
  sleepers="$sleepers $legacy_watch"
  watch_named "$legacy_watch"
}
# One leaves at its next ownership check once the file names another watch, as this version's does when it renames its
# own file over the one an earlier watch made (watch.sh at that commit, line 926: each tick it exits when the file names
# another and cannot be made anew).
check "fixture: an earlier version's watch holds the role's watch" legacy_start
printf '%s %s %s %s\n' "$p_ea" another-watch 0 x > "${execd_record%.json}.watch.tmp"
mv -f "${execd_record%.json}.watch.tmp" "${execd_record%.json}.watch"
check "an earlier version's watch leaves once the file names another watch" until_gone "$legacy_watch"
kill "$legacy_watch" 2>/dev/null || true
set +e
wait "$legacy_watch"
# shellcheck disable=SC2034 # read by the check's eval
legacy_status=$?
set -e
check "  waking no one" eval '[ "$legacy_status" -eq 0 ] && [ ! -s "$work/legacy.out" ]'
rm -f "${execd_record%.json}.watch"
# And the next Stop's watch, which holds the lock it takes none of, stops one still running and takes over.
check "fixture: an earlier version's watch holds the role's watch again" legacy_start
now_ms=$((now_ms + 1000))
registry "$p_ea" waiting "permission prompt"
set +e
out=$(watch_in ex-1 "$execd" | "$scripts/watch.sh" 2>&1)
status=$?
set -e
check "an earlier version's watch is replaced" eval 'until_gone "$legacy_watch"'
check "  by the next Stop's watch, which wakes the holder" eval '[ "$status" -eq 2 ] && contains "=== exec-asker (worker)  $execd"'
registry "$p_ea" idle

# An earlier agy watch the file names is another runtime's, which claim.sh ends with its whole process group: a Claude
# watch never signals it, and waits until it has gone.
python3 -c 'import time; time.sleep(3600)' "$scripts/watch.sh" --agy "$execd_record" >/dev/null 2>&1 &
legacy_agy=$!
sleepers="$sleepers $legacy_agy"
printf '%s %s %s %s\n' "$legacy_agy" "agy-example@1" 0 "$(claude_proc_start "$legacy_agy")" > "${execd_record%.json}.watch"
now_ms=$((now_ms + 1000))
registry "$p_ea" waiting "input needed"
watch_in ex-1 "$execd" | "$scripts/watch.sh" > "$work/agy-wait.out" 2>&1 &
agy_waiter=$!
sleepers="$sleepers $agy_waiter"
sleep 3
check "a Claude watch never signals an earlier agy watch the file names" eval 'kill -0 "$legacy_agy" && kill -0 "$agy_waiter" && [ ! -s "$work/agy-wait.out" ]'
kill "$legacy_agy"
wait "$legacy_agy" 2>/dev/null || true
watch_gone "$agy_waiter" || { sleep 5; watch_gone "$agy_waiter"; } || kill "$agy_waiter" 2>/dev/null || true
set +e; wait "$agy_waiter"; status=$?; set -e
check "  and once it has gone, takes the role's watch and wakes the holder" \
  eval '[ "$status" -eq 2 ] && grep -qF "=== exec-asker (worker)  $execd" "$work/agy-wait.out"'
registry "$p_ea" idle
unset ANDERTON_WATCH_TICK

# A background session Claude Code also registers is one session, not two.
jq -nc --arg w "$watched" '[{kind: "background", name: "other", sessionId: "wa-1", cwd: $w, state: "blocked"}]' > "$FAKE_AGENTS"
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh")
check "a registered background session is listed once" [ "$(printf '%s\n' "$out" | grep -c '^=== other ')" -eq 1 ]
echo '[]' > "$FAKE_AGENTS"

# A background session an Anderton's record names is left out like any Anderton, with no registry entry too.
jq -nc --arg d "$watched" '{name: "bg-lead", dir: $d, spawner: "holder"}' > "$CLAUDE_CONFIG_DIR/anderton/workers/bg-lead.json"
transcript bgp-1 "$recent" asking "A background Anderton's question."
jq -nc --arg w "$watched" '[{kind: "background", name: "bg-lead", sessionId: "bgp-1", cwd: $w, state: "blocked"}]' > "$FAKE_AGENTS"
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "a blocked background worker reaches its Anderton" contains "=== bg-lead (worker)"
jq -nc --arg r "$(project_root "$watched")" '{root: $r, scope: "bg-proj", pid: 1, sessionId: "bgp-1"}' > "$(holder_path "$(project_root "$watched")" bg-proj)"
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "but not once it holds an Anderton role of its own" eval '! contains "bg-lead"'
rm -f "$(holder_path "$(project_root "$watched")" bg-proj)" "$CLAUDE_CONFIG_DIR/anderton/workers/bg-lead.json"
echo '[]' > "$FAKE_AGENTS"

# A worker is matched by the name it was started under. Renamed, it is released like a tab the user opened, and so
# is any other session opened in its worktree; an Anderton can adopt either.
mkdir -p "$watched/wt-renamed/src"
jq -nc --arg d "$watched/wt-renamed" '{name: "first-name", dir: $d, spawner: "holder", worktree: true}' > "$CLAUDE_CONFIG_DIR/anderton/workers/first-name.json"
spawn; p_rn=$pid; session "$p_rn" rn-1 "$watched/wt-renamed/src" second-name "$(date +%s)000"
transcript rn-1 "$recent" asking "A question from a session in a worker's worktree."
registry "$p_rn" waiting "permission prompt"
out=$(cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" --blocked)
check "a session in a worker's worktree under another name is not that worker" eval '! contains "second-name (worker)"'
adopt "$p_wb" wb-1 second-name
check "an Anderton can adopt it" [ "$status" -eq 0 ]
out=$(cd "$watched" && env CLAUDE_PID="$p_wb" "$scripts/waiting.sh" --blocked)
check "and then hears when it blocks" contains "=== second-name (worker)"
set +e
out=$(env CLAUDE_CODE_SESSION_ID=wb-1 CLAUDE_PID="$p_wb" "$scripts/retire.sh" second-name 2>&1)
status=$?
set -e
check "until it releases it" [ "$status" -eq 0 ]
registry "$p_rn" idle
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/first-name.json"

# The You Should Know plugin's store is a private format, read only when it has the shape expected.
store="$CLAUDE_CONFIG_DIR/plugins/store"
mkdir -p "$store"
ysk="$store/cc-plugin-you-should-know_builtin-abc123.json"
waiting() { (cd "$watched" && env CLAUDE_PID="$p_wh" "$scripts/waiting.sh" "$@"); }
printf '{"seen":["Old note.","New\\nnote."],"known":["Old note."]}' > "$ysk"
out=$(waiting)
check "prints a You Should Know note not yet reported" contains "- New note."
check "under its own heading" contains "=== You Should Know, not yet reported"
check "and not one already reported" eval '! contains "Old note."'
printf '{"seen":["Second store."],"known":[]}' > "$store/cc-plugin-you-should-know_builtin-def456.json"
out=$(waiting)
check "with each store's notes on lines of their own" eval 'grep -qx -- "- New note." <<<"$out" && grep -qx -- "- Second store." <<<"$out"'
rm "$store/cc-plugin-you-should-know_builtin-def456.json"
out=$(waiting --blocked)
check "--blocked leaves the notes out" eval '! contains "You Should Know"'
for bad in 'not json' '{"seen":["A note."]}' '{"seen":["A note."],"known":{"a":1}}' '["A note."]'; do
  printf '%s' "$bad" > "$ysk"
  set +e; out=$(waiting 2>&1); status=$?; set -e
  check "a store reading $bad prints no notes and no error" [ "$status" -eq 0 ]
  check "  and shows nothing of it" eval '! contains "A note." && ! contains "You Should Know" && ! contains "jq:"'
done
rm -f "$ysk"
out=$(waiting)
check "no store prints no notes" eval '! contains "You Should Know"'

# waiting.sh --blocked: the repository's Anderton hears a permission prompt no Anderton answers for, which prompt.sh
# lets it answer; prompt.sh itself is test/prompt.test.sh's.
now_ms="$(date +%s)000"
spawn
p_blocked=$pid
session "$p_blocked" blocked-1 "$watched" blocked-one
registry "$p_blocked" waiting "permission prompt"
mkdir -p "$CLAUDE_CONFIG_DIR/projects/unadopted"
echo '{"type":"user","message":{"content":"run the checks"}}' > "$CLAUDE_CONFIG_DIR/projects/unadopted/blocked-1.jsonl"
blocked_list() { # blocked_list <pid> <session id> [args...]: waiting.sh as that session; sets $out
  local p=$1 s=$2
  shift 2
  out=$(cd "$watched" && env CLAUDE_PID="$p" CLAUDE_CODE_SESSION_ID="$s" "$scripts/waiting.sh" "$@" 2>&1)
}
blocked_list "$p_wh" wh-1 --blocked
check "the repository's watch hears when a session nobody started blocks on a permission prompt" contains "=== blocked-one  $watched  (waiting: permission prompt"
blocked_list "$p_wb" wb-1 --blocked
check "  which a project's Anderton does not" eval '! contains "=== blocked-one "'
blocked_list "$p_wh" wh-1
check "  and the repository's waiting list still leaves that session out" eval '! contains "=== blocked-one "'
registry "$p_blocked" waiting "input needed"
blocked_list "$p_wh" wh-1 --blocked
check "  as its watch does when the session waits on anything but a permission prompt" eval '! contains "=== blocked-one "'
registry "$p_blocked" waiting "permission prompt"
(cd "$watched" && env CLAUDE_PID="$p_wb" CLAUDE_CODE_SESSION_ID=wb-1 "$scripts/adopt.sh" blocked-one >/dev/null)
blocked_list "$p_wh" wh-1 --blocked
check "once a project's Anderton adopts it, the repository's watch no longer hears of it" eval '! contains "=== blocked-one "'
blocked_list "$p_wb" wb-1 --blocked
check "  while the adopting Anderton's watch does" contains "=== blocked-one"
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/blocked-one.json"
registry "$p_blocked" idle
rm -rf "$CLAUDE_CONFIG_DIR/projects/unadopted"

# waiting.sh's Ready to retire: a recorded worker whose work is finished, so its record never outlives its PR.
rho="$work/rho"
git init -q --bare "$work/rho-origin.git"
git init -q "$rho"
git -C "$rho" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
git -C "$rho" remote add origin "$work/rho-origin.git"
git -C "$rho" push -q origin HEAD:refs/heads/main 2>/dev/null
git -C "$rho" fetch -q origin
spawn; p_rl=$pid; session "$p_rl" rl-1 "$rho" rho-lead "$(date +%s)000"
spawn; p_rs=$pid; session "$p_rs" rs-1 "$rho" rho-scope "$(date +%s)000"
(cd "$rho" && env CLAUDE_PID="$p_rl" CLAUDE_CODE_SESSION_ID=rl-1 "$scripts/claim.sh" >/dev/null)
(cd "$rho" && env CLAUDE_PID="$p_rs" CLAUDE_CODE_SESSION_ID=rs-1 "$scripts/claim.sh" --scope side >/dev/null)
rho_worker() { # rho_worker <name> [spawner]: a worker record and its worktree at origin/main, as spawn.sh makes them
  mkdir -p "$CLAUDE_CONFIG_DIR/anderton/workers"
  git -C "$rho" worktree add -q --detach "$work/wt-$1" origin/main
  jq -nc --arg name "$1" --arg dir "$work/wt-$1" --arg root "$rho" --arg base "$(git -C "$work/wt-$1" rev-parse HEAD)" --arg spawner "${2:-rho-lead}" \
    '{name: $name, launcher: "bg", id: ("id-" + $name), dir: $dir, root: $root, base: $base, worktree: true, spawner: $spawner}' \
    > "$CLAUDE_CONFIG_DIR/anderton/workers/$1.json"
  fake-prompt-transcript "rho-$1" "$work/wt-$1" "Task.
You are a worker the Anderton session \"${2:-rho-lead}\" started for the task above, in $work/wt-$1."
}
rho_commit() { # rho_commit <name> [committer date]: a commit in that worker's worktree
  GIT_COMMITTER_DATE="${2:-}" git -C "$work/wt-$1" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m "$1"
}
rho_worker gone-wt
git -C "$rho" worktree remove "$work/wt-gone-wt"
rho_worker landed
rho_commit landed "$(iso $((now_s - 2 * 86400)))"
git -C "$work/wt-landed" push -q origin HEAD:refs/heads/main 2>/dev/null
rho_worker fresh
rho_worker dirty
rho_commit dirty
git -C "$work/wt-dirty" push -q origin HEAD:refs/heads/main 2>/dev/null
echo draft > "$work/wt-dirty/notes.txt"
rho_worker busy-done
rho_commit busy-done
git -C "$work/wt-busy-done" push -q origin HEAD:refs/heads/main 2>/dev/null
spawn; p_bd=$pid; session "$p_bd" bd-1 "$work/wt-busy-done" busy-done "$(date +%s)000"
registry "$p_bd" busy
rho_worker squashed
git -C "$work/wt-squashed" checkout -q -b feat-squash
rho_commit squashed
git -C "$work/wt-squashed" push -q origin HEAD:refs/heads/feat-squash 2>/dev/null
printf '[{"number":12,"state":"MERGED","mergedAt":"%s","closedAt":"%s","headRefOid":"%s"}]\n' "$(iso $((now_s - 3 * 86400)))" \
  "$(iso $((now_s - 3 * 86400)))" "$(git -C "$work/wt-squashed" rev-parse HEAD)" > "$FAKE_GH/feat-squash.json"
rho_worker reused
git -C "$work/wt-reused" checkout -q -b feat-reused
rho_commit reused
printf '[{"number":14,"state":"MERGED","mergedAt":"%s","closedAt":"%s","headRefOid":"%s"}]\n' "$recent" "$recent" \
  "$(git -C "$work/wt-reused" rev-parse HEAD)" > "$FAKE_GH/feat-reused.json"
rho_commit reused
git -C "$work/wt-reused" push -q origin HEAD:refs/heads/feat-reused 2>/dev/null
rho_worker renamed
rho_commit renamed
git -C "$work/wt-renamed" push -q origin HEAD:refs/heads/main 2>/dev/null
spawn; p_rn2=$pid; session "$p_rn2" rn-2 "$work/wt-renamed/sub" renamed-by-user "$(date +%s)000"
registry "$p_rn2" busy
rho_worker backport
git -C "$work/wt-backport" checkout -q -b feat-backport
rho_commit backport
git -C "$work/wt-backport" push -q origin HEAD:refs/heads/main 2>/dev/null
printf '[{"number":15,"state":"OPEN","mergedAt":null,"closedAt":null,"headRefOid":"%s"}]\n' "$(git -C "$work/wt-backport" rev-parse HEAD)" \
  > "$FAKE_GH/feat-backport.json"
rho_worker bg-busy
rho_commit bg-busy
git -C "$work/wt-bg-busy" push -q origin HEAD:refs/heads/main 2>/dev/null
rho_worker open-pr
git -C "$work/wt-open-pr" checkout -q -b feat-open
rho_commit open-pr
git -C "$work/wt-open-pr" push -q origin HEAD:refs/heads/feat-open 2>/dev/null
printf '[{"number":13,"state":"OPEN","mergedAt":null,"closedAt":null,"headRefOid":"%s"},{"number":9,"state":"CLOSED","mergedAt":null,"closedAt":"2020-01-01T00:00:00Z","headRefOid":"%s"}]\n' \
  "$(git -C "$work/wt-open-pr" rev-parse HEAD)" "$(git -C "$work/wt-open-pr" rev-parse HEAD)" > "$FAKE_GH/feat-open.json"
rho_worker side-done rho-scope
# Workers whose real work is in another repository's worktree: their own stays at its base.
two_days_ago=$(iso $((now_s - 2 * 86400)))
rho_worker stale
spawn; p_st=$pid; session "$p_st" st-1 "$work/wt-stale" stale "$(date +%s)000"
registry "$p_st" idle
printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"Opened the PR elsewhere."}]}}\n' "$two_days_ago" \
  > "$CLAUDE_CONFIG_DIR/projects/p/st-1.jsonl"
rho_worker lately
spawn; p_la=$pid; session "$p_la" la-1 "$work/wt-lately" lately "$(date +%s)000"
registry "$p_la" idle
printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"Still on it."}]}}\n' "$five_min_ago" \
  > "$CLAUDE_CONFIG_DIR/projects/p/la-1.jsonl"
rho_worker no-session
jq -c --arg at "$(iso $((now_s - 3 * 86400)))" '.startedAt = $at' "$CLAUDE_CONFIG_DIR/anderton/workers/no-session.json" > "$work/ns.tmp"
mv "$work/ns.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/no-session.json"
rho_worker reborn
jq -c --arg at "$recent" '.startedAt = $at' "$CLAUDE_CONFIG_DIR/anderton/workers/reborn.json" > "$work/rb.tmp"
mv "$work/rb.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/reborn.json"
spawn dead; session "$pid" rb-old "$work/elsewhere" reborn
printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"An earlier worker by this name."}]}}\n' "$two_days_ago" \
  > "$CLAUDE_CONFIG_DIR/projects/p/rb-old.jsonl"
rho_worker review-wait
git -C "$work/wt-review-wait" checkout -q -b feat-review-wait
rho_commit review-wait
git -C "$work/wt-review-wait" push -q origin HEAD:refs/heads/feat-review-wait 2>/dev/null
printf '[{"number":16,"state":"OPEN","mergedAt":null,"closedAt":null,"headRefOid":"%s"}]\n' "$(git -C "$work/wt-review-wait" rev-parse HEAD)" \
  > "$FAKE_GH/feat-review-wait.json"
jq -c --arg at "$two_days_ago" '.startedAt = $at' "$CLAUDE_CONFIG_DIR/anderton/workers/review-wait.json" > "$work/rw.tmp"
mv "$work/rw.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/review-wait.json"
rho_worker busy-old
spawn; p_bo=$pid; session "$p_bo" bo-1 "$work/wt-busy-old" busy-old "$(date +%s)000"
registry "$p_bo" busy
printf '{"type":"assistant","timestamp":"%s","message":{"content":[{"type":"text","text":"Long build."}]}}\n' "$two_days_ago" \
  > "$CLAUDE_CONFIG_DIR/projects/p/bo-1.jsonl"
jq -c --arg at "$two_days_ago" '.startedAt = $at' "$CLAUDE_CONFIG_DIR/anderton/workers/gone-wt.json" > "$work/gw.tmp"
mv "$work/gw.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/gone-wt.json"
git -C "$rho" worktree remove "$work/wt-side-done"
git -C "$rho" fetch -q origin
jq -nc --arg d "$work/wt-bg-busy" '[{kind: "background", name: "bg-renamed", id: "id-bg-busy", sessionId: "bgb-1", cwd: "/elsewhere", state: "working"}]' > "$FAKE_AGENTS"
out=$(cd "$rho" && env CLAUDE_PID="$p_rl" "$scripts/waiting.sh")
check "waiting.sh has a Ready to retire section" contains "=== Ready to retire"
check "listing a worker whose worktree was removed out from under its record" contains "- gone-wt: worktree gone"
check "and one whose commit is merged upstream, with when it landed" contains "- landed: branch merged into origin/main 2d ago"
check "and one whose PR was squash-merged, from gh" contains "- squashed: PR #12 merged 3d ago"
check "naming the uncommitted work of a finished worker" contains "- dirty: branch merged into origin/main just now, but has uncommitted work"
check "never a busy worker" eval '! contains "busy-done"'
check "nor a worker still at the commit it started from" eval '! contains "fresh"'
check "nor one with a PR still open" eval '! contains "open-pr"'
check "nor another Anderton's worker" eval '! contains "side-done"'
check "nor a reused branch whose merged PR is behind its HEAD" eval '! contains "reused"'
check "nor a busy worker its user renamed" eval '! contains "renamed"'
check "nor one on origin/main with a PR to another branch still open" eval '! contains "backport"'
check "and a worker idle a day with nothing finished here, from its session's last activity" contains "- stale: idle 2d, no finished work found — check its PR"
check "or, with no session found, from when it started" contains "- no-session: idle 3d, no finished work found — check its PR"
check "but not one active within the day" eval '! contains "lately"'
check "nor a busy one, however long since its last entry" eval '! contains "busy-old"'
check "nor a new worker reusing the name of one whose old session went idle long ago" eval '! contains "reborn"'
check "nor one idle a day while its PR waits open on review" eval '! contains "review-wait"'
check "a finished worker keeps its own reason, not the idle one" eval 'contains "- gone-wt: worktree gone" && ! contains "gone-wt: idle"'
check "nor a background worker working under another name" eval '! contains "bg-busy"'
echo '[]' > "$FAKE_AGENTS"
out=$(cd "$rho" && env CLAUDE_PID="$p_rl" FAKE_AGENTS="$work/no-such-agents.json" "$scripts/waiting.sh" 2>&1 || true)
check "when claude agents fails, no worker is judged ready, since a busy one would read as idle" eval '! contains "Ready to retire" && contains "claude agents failed"'
out=$(cd "$rho" && env CLAUDE_PID="$p_rs" "$scripts/waiting.sh")
check "which that Anderton is shown" eval 'contains "- side-done: worktree gone" && ! contains "gone-wt"'
out=$(cd "$rho" && env CLAUDE_PID="$p_rl" "$scripts/waiting.sh" --blocked)
check "--blocked, for watch.sh, prints no Ready to retire section" eval '! contains "Ready to retire"'
out=$(env CLAUDE_PID="$p_lead" "$scripts/waiting.sh")
check "another project's Anderton is not shown them" eval '! contains "gone-wt"'
# A worker idle since its last RESULT:, with nothing sent to it since, is finished though nothing else says so.
finished_worker() { # finished_worker <name> <session id> [open item]: a worker whose transcript ends in a RESULT: delivered 30m ago
  local t="$CLAUDE_CONFIG_DIR/projects/p/$2.jsonl" at_s
  at_s=$(date +%s)
  rho_worker "$1"
  jq -c --arg id "$2" --arg t "$t" '.claudeSession = {id: $id, transcript: $t} | .spawnerSession = "rl-1"' \
    "$CLAUDE_CONFIG_DIR/anderton/workers/$1.json" > "$work/fw.tmp"
  mv "$work/fw.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/$1.json"
  {
    jq -nc --arg id "$2" --arg at "$(iso $((at_s - 2400)))" --arg text "Task.
You are a worker the Anderton session \"rho-lead\" started for the task above, in $work/wt-$1." \
      '{type: "user", sessionId: $id, uuid: ($id + "-brief"), timestamp: $at, message: {role: "user", content: $text}}'
    jq -nc --arg id "$2" --arg at "$(iso $((at_s - 1800)))" --arg open "${3:-none}" \
      '{type: "assistant", sessionId: $id, uuid: ($id + "-send"), timestamp: $at, message: {stop_reason: "tool_use",
        content: [{type: "tool_use", name: "SendMessage", id: ($id + "-tool"),
          input: {to: "rho-lead", message: "RESULT: example change done, PR #77 open.\nDetails follow.\nOpen: \($open)"}}]}}'
    jq -nc --arg id "$2" --arg at "$(iso $((at_s - 1800)))" \
      '{type: "user", sessionId: $id, uuid: ($id + "-sent"), timestamp: $at, toolUseResult: {success: true},
        message: {role: "user", content: [{type: "tool_result", tool_use_id: ($id + "-tool"), content: "{\"success\":true}"}]}}'
  } > "$t"
}
launched_worker() { # launched_worker <name> <session id>: a worker started 10m ago whose first message was not its brief
  rho_worker "$1"
  jq -c --arg id "$2" --arg at "$(iso $(($(date +%s) - 600)))" '.claudeLaunchId = $id | .startedAt = $at' \
    "$CLAUDE_CONFIG_DIR/anderton/workers/$1.json" > "$work/lw.tmp"
  mv "$work/lw.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/$1.json"
  fake-prompt-transcript "$2" "$work/wt-$1" "Also look at the example export."
}
launched_worker unbegun ub-1
launched_worker begun-late bl-1
launched_worker begun-enqueued be-1
jq -nc --arg text "Task.
You are a worker the Anderton session \"rho-lead\" started for the task above, in $work/wt-begun-enqueued." \
  '{type: "queue-operation", operation: "enqueue", sessionId: "be-1", content: $text}' >> "$CLAUDE_CONFIG_DIR/projects/p/be-1.jsonl"
launched_worker begun-queued bq-1
jq -nc --arg text "Task.
You are a worker the Anderton session \"rho-lead\" started for the task above, in $work/wt-begun-queued." \
  '{type: "attachment", sessionId: "bq-1", attachment: {type: "queued_command", prompt: $text}}' >> "$CLAUDE_CONFIG_DIR/projects/p/bq-1.jsonl"
fake-prompt-transcript bl-1 "$work/wt-begun-late" "Task.
You are a worker the Anderton session \"earlier-lead\" started for the task above, in $work/wt-begun-late."
finished_worker fin-nopr fn-1
finished_worker fin-pr fp-1
git -C "$work/wt-fin-pr" checkout -q -b feat-fin-pr
rho_commit fin-pr
git -C "$work/wt-fin-pr" push -q origin HEAD:refs/heads/feat-fin-pr 2>/dev/null
printf '[{"number":77,"state":"OPEN","mergedAt":null,"closedAt":null,"headRefOid":"%s"}]\n' "$(git -C "$work/wt-fin-pr" rev-parse HEAD)" \
  > "$FAKE_GH/feat-fin-pr.json"
finished_worker fin-told fn-3
jq -nc --arg at "$(iso $(($(date +%s) - 1500)))" --argjson pid "$p_rl" \
  '{type: "user", sessionId: "fn-3", uuid: "fn-3-told", timestamp: $at, origin: {kind: "peer", verifiedPeerPid: $pid, name: "rho-lead"},
    message: {role: "user", content: "Next: also update the example docs."}}' >> "$CLAUDE_CONFIG_DIR/projects/p/fn-3.jsonl"
finished_worker fin-blocked fb-1
spawn; p_fb=$pid; session "$p_fb" fb-1 "$work/wt-fin-blocked" fin-blocked "$(date +%s)000"
registry "$p_fb" waiting "permission prompt"
finished_worker fin-queued fq-1
jq -nc --arg at "$(iso $(($(date +%s) - 1500)))" \
  '{type: "queue-operation", operation: "enqueue", sessionId: "fq-1", timestamp: $at,
    content: "Direction d-1 from your Anderton. Also cover the example edge case."}' >> "$CLAUDE_CONFIG_DIR/projects/p/fq-1.jsonl"
finished_worker fin-final ff-1
jq -nc --arg at "$(iso $(($(date +%s) - 1700)))" \
  '{type: "assistant", sessionId: "ff-1", uuid: "ff-1-final", timestamp: $at,
    message: {stop_reason: "end_turn", content: [{type: "text", text: "ANSWER: the example config is in place."}]}}' \
  >> "$CLAUDE_CONFIG_DIR/projects/p/ff-1.jsonl"
send_report() { # send_report <session id> <to> <message> <delivered: true|false|none> [<tag> [<age s>]]: a later
  # SendMessage and its result (none: the session ended before Claude Code recorded one); each tag names one send
  local t="$CLAUDE_CONFIG_DIR/projects/p/$1.jsonl" at id="$1-${5:-late}"
  at=$(iso $(($(date +%s) - ${6:-1600})))
  jq -nc --arg sid "$1" --arg id "$id" --arg at "$at" --arg to "$2" --arg m "$3" '{type: "assistant", sessionId: $sid,
    uuid: $id, timestamp: $at, message: {stop_reason: "tool_use",
    content: [{type: "tool_use", name: "SendMessage", id: "\($id)-tool", input: {to: $to, message: $m}}]}}' >> "$t"
  if [ "$4" = none ]; then
    :
  elif [ "$4" = true ]; then
    jq -nc --arg sid "$1" --arg id "$id" --arg at "$at" '{type: "user", sessionId: $sid, uuid: "\($id)-sent", timestamp: $at,
      toolUseResult: {success: true}, message: {role: "user",
      content: [{type: "tool_result", tool_use_id: "\($id)-tool", content: "{\"success\":true}"}]}}' >> "$t"
  else
    jq -nc --arg sid "$1" --arg id "$id" --arg at "$at" '{type: "user", sessionId: $sid, uuid: "\($id)-held", timestamp: $at,
      message: {role: "user", content: [{type: "tool_result", tool_use_id: "\($id)-tool", is_error: true,
      content: "The native SendMessage was held. Your Codex Anderton will read this milestone from your transcript."}]}}' >> "$t"
  fi
}
finished_worker fin-asked fa-1
send_report fa-1 rho-lead "QUESTION: which example file should it cover?" true
finished_worker fin-blockrep fb2-1
send_report fb2-1 rho-lead "BLOCKED: the example service is down." false
finished_worker fin-elsewhere fe-1
send_report fe-1 rho-lead "QUESTION: may it also cover the example edge case?" true ask 1700
send_report fe-1 other-session "ANSWER: the example list has four entries." true answer 1600
entry() { # entry <session id> <tag> <age s> <final|notification|continuation|human> [<text>]: a later transcript entry
  local at
  at=$(iso $(($(date +%s) - $3)))
  case $4 in
    final) jq -nc --arg sid "$1" --arg id "$1-$2" --arg at "$at" --arg m "$5" '{type: "assistant", sessionId: $sid, uuid: $id,
      timestamp: $at, message: {stop_reason: "end_turn", content: [{type: "text", text: $m}]}}' ;;
    notification) jq -nc --arg sid "$1" --arg id "$1-$2" --arg at "$at" '{type: "user", sessionId: $sid, uuid: $id,
      timestamp: $at, origin: {kind: "task-notification"}, message: {role: "user", content: "Background task example-1 finished."}}' ;;
    continuation) jq -nc --arg sid "$1" --arg id "$1-$2" --arg at "$at" '{type: "user", sessionId: $sid, uuid: $id,
      timestamp: $at, origin: {kind: "auto-continuation"}, message: {role: "user", content: "Continue."}}' ;;
    human) jq -nc --arg sid "$1" --arg id "$1-$2" --arg at "$at" --arg m "$5" '{type: "user", sessionId: $sid, uuid: $id,
      timestamp: $at, origin: {kind: "human"}, message: {role: "user", content: $m}}' ;;
  esac >> "$CLAUDE_CONFIG_DIR/projects/p/$1.jsonl"
}
# The worker's last tagged line decides, whoever it went to; only a person or a direction after it says otherwise.
finished_worker fin-q-bg fqb-1
send_report fqb-1 rho-lead "QUESTION: which example file?" true ask 1700
entry fqb-1 bg 1650 notification
entry fqb-1 report 1600 final "RESULT: the example file is covered."
finished_worker fin-qf-bg fqf-1
entry fqf-1 ask 1700 final "QUESTION: which example file?"
entry fqf-1 bg 1650 notification
entry fqf-1 report 1600 final "RESULT: the example file is covered."
finished_worker fin-bf-auto fbf-1
entry fbf-1 ask 1700 final "BLOCKED: the example service is down."
entry fbf-1 go 1650 continuation
entry fbf-1 report 1600 final "RESULT: the example service is back and the change is done."
finished_worker fin-q-repl fqr-1
send_report fqr-1 rho-lead "QUESTION: which example file?" true ask 1700
send_report fqr-1 rho-next "RESULT: the example file is covered." true report 1600
finished_worker fin-q-same fqs-1
send_report fqs-1 rho-lead "QUESTION: should it also cover the example edge case?" true ask 1600
entry fqs-1 report 1600 final "RESULT: the example file is covered; the edge case is left for you."
finished_worker fin-qf-last fql-1
entry fql-1 ask 1600 final "QUESTION: should it also cover the example edge case?"
finished_worker fin-bf-last fbl-1
entry fbl-1 stuck 1600 final "BLOCKED: the example service is down."
finished_worker fin-human fh2-1
entry fh2-1 ask 1500 human "Please also check the example config."
finished_worker fin-directed fd-1
jq -nc --arg at "$(iso $(($(date +%s) - 1500)))" \
  '{type: "user", sessionId: "fd-1", uuid: "fd-1-direction", timestamp: $at, origin: {kind: "task-notification"},
    message: {role: "user", content: "Direction d-2 from your Anderton. Also cover the example edge case."}}' \
  >> "$CLAUDE_CONFIG_DIR/projects/p/fd-1.jsonl"
finished_worker fin-crashed fc-1
spawn dead; p_fc=$pid; session "$p_fc" fc-1 "$work/wt-fin-crashed" fin-crashed "$(date +%s)000"
registry "$p_fc" waiting "permission prompt"
finished_worker fin-takeover ft-1
send_report ft-1 rho-next "RESULT: the follow-up example is done." true
finished_worker fin-held fh-1
send_report fh-1 rho-lead "ANSWER: the example list has four entries." false
finished_worker fin-cut fx-1
send_report fx-1 rho-lead "RESULT: the cut-off example is done." none
finished_worker fin-merged fm-1
rho_commit fin-merged
finished_worker fin-open fo-1 "the example cache is never cleared"
git -C "$work/wt-fin-open" checkout -q --detach "$(git -C "$work/wt-fin-merged" rev-parse HEAD)"
git -C "$work/wt-fin-merged" push -q origin HEAD:refs/heads/main 2>/dev/null
git -C "$rho" fetch -q origin
out=$(cd "$rho" && env CLAUDE_PID="$p_rl" "$scripts/waiting.sh")
check "a worker idle since its RESULT: with no PR is listed finished, not closed, with its last line" \
  eval 'contains "- finished, not closed: fin-nopr (3" && contains "m), last line: RESULT: example change done, PR #77 open."'
check "  and one whose PR is still open, labelled so" eval 'contains "- finished, not closed: fin-pr (3" && contains "m, PR open), last line: RESULT:"'
check "  but not one its Anderton has sent a message since" eval '! contains "fin-told"'
check "  nor one with a direction queued for its next turn" eval '! contains "fin-queued"'
check "  nor one sent a direction since" eval '! contains "fin-directed"'
check "  nor one that asked a QUESTION: since, delivered" eval '! contains "fin-asked"'
check "  nor one that reported BLOCKED: since, though the send was held" eval '! contains "fin-blockrep"'
check "  nor one a person wrote to since" eval '! contains "fin-human"'
check "  nor one whose last tagged line, after its RESULT:, is a QUESTION: final reply" eval '! contains "fin-qf-last"'
check "  nor one whose last tagged line, after its RESULT:, is a BLOCKED: final reply" eval '! contains "fin-bf-last"'
check "  but one whose last tagged line answered another session, though its question to its Anderton came first" \
  contains "- finished, not closed: fin-elsewhere ("
check "  and one whose RESULT: final reply follows its question and a background task's notice" \
  contains "- finished, not closed: fin-q-bg ("
check "  and one whose question was itself a final reply" contains "- finished, not closed: fin-qf-bg ("
check "  and one whose BLOCKED: final reply, then an automatic continuation, came before its RESULT:" \
  contains "- finished, not closed: fin-bf-auto ("
check "  and one that asked its Anderton, then reported to the Anderton that took it over" \
  contains "- finished, not closed: fin-q-repl ("
check "  and one that asked and reported in the same turn" contains "- finished, not closed: fin-q-same ("
check "  nor one waiting on a person since, a block, told as one" eval '! contains "finished, not closed: fin-blocked"'
check "  and one whose last report was a final reply, as an Anderton that reads final replies hears it" \
  contains "- finished, not closed: fin-final ("
check "  but one whose session that waited has ended is, its entry left behind saying nothing now" \
  contains "- finished, not closed: fin-crashed ("
check "  and one that reported to the Anderton that took it over" \
  contains "- finished, not closed: fin-takeover (2"
check "    with that report as its last line" contains "last line: RESULT: the follow-up example is done."
check "  and one whose report report-gate.sh held for a transcript-reading Anderton" \
  contains "last line: ANSWER: the example list has four entries."
check "  and one whose session ended before its send's result was recorded" \
  contains "last line: RESULT: the cut-off example is done."
check "  while one whose work has landed stays listed ready to retire, not again here" \
  eval 'contains "- fin-merged: branch merged into origin/main" && ! contains "finished, not closed: fin-merged"'
check "  and one that landed with an item open is listed with it, not ready to retire" \
  eval 'printf "%s\n" "$out" | sed -n "/^=== Finished, open items/,/^===* Fin.*not closed/p" | grep -A1 "^- fin-open: branch merged" | grep -qF "    - the example cache is never cleared" &&
    ! printf "%s\n" "$out" | sed -n "/^=== Ready to retire/,/^=== Finished, open/p" | grep -q "^- fin-open"'
probe_state="$work/finished-state" probe_stage="$work/finished-stage"
mkdir -p "$probe_state" "$probe_stage"
finished_probe() { out=$(cd "$rho" && env CLAUDE_PID="$p_rl" ANDERTON_PROBE_STATE="$probe_state" ANDERTON_PROBE_STAGE="$probe_stage" "$scripts/waiting.sh" --finished-probe); }
finished_probe
check "the watch's probe tells the Anderton of each finished worker" \
  eval 'contains "Worker fin-nopr has been idle 3" && contains "since its last report and is not closed. Its last line:" && contains "since its last report and is not closed, PR open." && ! contains "fin-told"'
check "  ready to retire or not" contains "Worker fin-merged has been idle"
check "  and of one that has not begun its brief, though it took another message, but not of one that has" \
  eval 'contains "Worker unbegun was started 1" && contains "m ago and has not begun its brief." && ! contains "begun-late" && ! contains "begun-queued" && ! contains "begun-enqueued"'
check "  but not one waiting on a person" eval '! contains "fin-blocked"'
mv "$probe_stage"/* "$probe_state"/
finished_probe
check "  once" eval '[ -z "$out" ]'
read -r told_at _ < "$probe_state/finished-fin-nopr"
printf '%s %s\n' "$told_at" "$(( $(date +%s) - 3600 ))" > "$probe_state/finished-fin-nopr"
finished_probe
check "  and again an hour later while it stays" eval 'contains "Worker fin-nopr has been idle" && ! contains "fin-pr"'
# A transcript is read again only once it, the record or its Anderton's processes change.
jq -c '.state.report.line = "RESULT: as the cache has it."' "$probe_state/state-fin-nopr" > "$work/state-cache"
mv "$work/state-cache" "$probe_state/state-fin-nopr"
rm -f "$probe_state/finished-fin-nopr"
finished_probe
check "  reading a worker's transcript once, while it stays unchanged" contains "Its last line: RESULT: as the cache has it."
jq -nc --arg at "$(iso $(($(date +%s) - 1900)))" '{type: "system", sessionId: "fn-1", uuid: "fn-1-later", timestamp: $at}' \
  >> "$CLAUDE_CONFIG_DIR/projects/p/fn-1.jsonl"
rm -f "$probe_state/finished-fin-nopr"
finished_probe
check "  and again once it changes" eval 'contains "fin-nopr" && ! contains "as the cache has it"'
rm -rf "$probe_state" "$probe_stage"
# A block wakes the watch first, as it should; with none left, the finished workers do.
registry "$p_fb" idle
printf '{"session_id":"rl-1","cwd":"%s","hook_event_name":"Stop"}' "$rho" > "$work/rho-stop.json"
set +e
watch_began=$(date +%s)
out=$(cd "$rho" && env CLAUDE_PID="$p_rl" ANDERTON_WATCH_TICK=0.2 ANDERTON_DIGEST_EVERY=0 "$scripts/watch.sh" < "$work/rho-stop.json" 2>&1)
status=$?
set -e
echo "     (the watch woke after $(( $(date +%s) - watch_began ))s, status $status)"
check "and its watch wakes the Anderton with it" eval '[ "$status" -eq 2 ] && contains "Worker fin-nopr has been idle 3"'
[ "$status" -eq 2 ] || printf '%s\n' "$out" | tail -n 20
for n in fin-nopr fin-pr fin-told fin-blocked fin-queued fin-final fin-crashed fin-takeover fin-held fin-cut fin-asked fin-blockrep fin-elsewhere fin-q-bg fin-qf-bg fin-bf-auto fin-q-repl fin-q-same fin-qf-last fin-bf-last fin-human fin-directed fin-merged fin-open gone-wt landed fresh dirty busy-done squashed reused renamed backport bg-busy open-pr side-done stale lately no-session busy-old reborn review-wait; do
  rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/$n.json"
  [ ! -d "$work/wt-$n" ] || git -C "$rho" worktree remove --force "$work/wt-$n"
done

scheduler="$work/scheduler"
mkdir -p "$scheduler" "${probe_record%.json}.codex-probe" "$probe_dir"
cp "$scripts/watch.sh" "$scripts/session-lib.sh" "$scheduler/"
cat >"$scheduler/waiting.sh" <<'FAKE'
#!/usr/bin/env bash
if [ "$1" = --codex-workers ]; then echo worker.json; fi
FAKE
cat >"$scheduler/codex-workers.sh" <<'FAKE'
#!/usr/bin/env bash
echo "Codex milestone"
FAKE
chmod +x "$scheduler/waiting.sh" "$scheduler/codex-workers.sh"
probe_claim --take-over --probe "$work/probe.sh"
# A Codex worker record exists, so only the order, not the absence of any Codex worker, keeps the Codex probe back.
printf '{"name":"sched-codex","provider":"codex"}\n' >"$CLAUDE_CONFIG_DIR/anderton/workers/sched-codex.json"
echo news >"$work/probe.mode"
echo 1 >"$probe_dir/last"
echo 2 >"${probe_record%.json}.codex-probe/last"
set +e
out=$(watch_in ph-1 "$probed" | env ANDERTON_WATCH_TICK=1 ANDERTON_DIGEST_EVERY=0 "$scheduler/watch.sh" 2>&1)
status=$?
set -e
check "a due custom probe and a due Codex probe both report in the same wake" eval \
  '[ "$status" -eq 2 ] && contains "item " && contains "Codex milestone"'

# A session already blocked is reported at once, never held behind a slow custom probe that can run for minutes.
cat >"$scheduler/waiting.sh" <<'FAKE'
#!/usr/bin/env bash
case $1 in
  --blocked) echo "=== held-worker  /elsewhere  (waiting: permission, since 2026-01-01T00:00:00Z)" ;;
esac
FAKE
cat >"$work/slow-custom.sh" <<FAKE
#!/usr/bin/env bash
: >"$work/custom-probe.ran"
sleep 5
echo "Slow custom item"
FAKE
chmod +x "$work/slow-custom.sh"
probe_claim --probe "$work/slow-custom.sh"
echo 0 >"$probe_dir/last"
set +e
out=$(watch_in ph-1 "$probed" | env ANDERTON_WATCH_TICK=1 ANDERTON_DIGEST_EVERY=0 "$scheduler/watch.sh" 2>&1)
status=$?
set -e
check "the watch reports a blocked session without running a due slow custom probe first" eval \
  '[ "$status" -eq 2 ] && contains "=== held-worker" && [ ! -e "$work/custom-probe.ran" ]'
probe_claim --probe "$work/probe.sh"
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/sched-codex.json"

# retire.sh keeps what git worktree remove would delete, whatever git's display settings say, and a worktree git
# cannot compare with its base.
rho_worker untracked-wt
git -C "$rho" config status.showUntrackedFiles no
echo draft >"$work/wt-untracked-wt/notes.md"
run "$scripts/retire.sh" untracked-wt
check "retire.sh keeps an untracked file that status.showUntrackedFiles=no hides" \
  eval '[ "$status" -eq 3 ] && [ -f "$work/wt-untracked-wt/notes.md" ] && contains "uncommitted changes"'
git -C "$rho" config --unset status.showUntrackedFiles
rm -f "$work/wt-untracked-wt/notes.md"
run "$scripts/retire.sh" untracked-wt
check "it retires that worker once the file is gone" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-untracked-wt" ]'
rho_worker hidden-edit
echo v1 >"$work/wt-hidden-edit/tracked.txt"
git -C "$work/wt-hidden-edit" add tracked.txt
rho_commit hidden-edit
git -C "$work/wt-hidden-edit" push -q origin HEAD:refs/heads/hidden-edit 2>/dev/null
git -C "$work/wt-hidden-edit" update-index --assume-unchanged tracked.txt
echo v2 >"$work/wt-hidden-edit/tracked.txt"
run "$scripts/retire.sh" hidden-edit
check "and an edit to a file marked assume-unchanged, which status hides" \
  eval '[ "$status" -eq 3 ] && [ "$(cat "$work/wt-hidden-edit/tracked.txt" 2>/dev/null)" = v2 ] && contains "assume-unchanged or skip-worktree"'
git -C "$work/wt-hidden-edit" update-index --no-assume-unchanged tracked.txt
git -C "$work/wt-hidden-edit" update-index --skip-worktree tracked.txt
run "$scripts/retire.sh" hidden-edit
check "or to one marked skip-worktree outside a sparse checkout" \
  eval '[ "$status" -eq 3 ] && [ "$(cat "$work/wt-hidden-edit/tracked.txt" 2>/dev/null)" = v2 ]'
git -C "$rho" config core.sparseCheckout true
git -C "$rho" config sparse.expectFilesOutsideOfPatterns true
run "$scripts/retire.sh" hidden-edit
check "or inside a sparse checkout that leaves that file on disk" \
  eval '[ "$status" -eq 3 ] && [ "$(cat "$work/wt-hidden-edit/tracked.txt" 2>/dev/null)" = v2 ]'
rm -f "$work/wt-hidden-edit/tracked.txt"
run "$scripts/retire.sh" hidden-edit
check "and one whose skip-worktree file is absent from disk, as a sparse checkout leaves it: the flag alone keeps it" \
  eval '[ "$status" -eq 3 ] && [ -d "$work/wt-hidden-edit" ]'
git -C "$rho" config --unset core.sparseCheckout
git -C "$rho" config --unset sparse.expectFilesOutsideOfPatterns
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/hidden-edit.json"
[ ! -d "$work/wt-hidden-edit" ] || git -C "$rho" worktree remove --force "$work/wt-hidden-edit"
rho_worker index-unread
real_git=$(command -v git)
mkdir -p "$work/git-fails"
printf '#!/usr/bin/env bash\nfor a; do [ "$a" != ls-files ] || exit 128; done\nexec "%s" "$@"\n' "$real_git" >"$work/git-fails/git"
chmod +x "$work/git-fails/git"
run env PATH="$work/git-fails:$PATH" "$scripts/retire.sh" index-unread
check "a worktree whose index flags git cannot list is kept" eval '[ "$status" -eq 3 ] && [ -d "$work/wt-index-unread" ] && contains "git could not"'
run "$scripts/retire.sh" index-unread
check "and a clean worktree with no flagged files still retires" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-index-unread" ]'
rho_worker bad-base
good_base=$(jq -r .base "$CLAUDE_CONFIG_DIR/anderton/workers/bad-base.json")
jq -c '.base = "0000000000000000000000000000000000000001"' "$CLAUDE_CONFIG_DIR/anderton/workers/bad-base.json" >"$work/bb.tmp"
mv "$work/bb.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/bad-base.json"
run "$scripts/retire.sh" bad-base
check "and a worktree git cannot compare with its recorded base, rather than reading the failure as no commits" \
  eval '[ "$status" -eq 3 ] && [ -d "$work/wt-bad-base" ] && contains "git could not"'
if [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/bad-base.json" ]; then
  jq -c --arg b "$good_base" '.base = $b' "$CLAUDE_CONFIG_DIR/anderton/workers/bad-base.json" >"$work/bb.tmp"
  mv "$work/bb.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/bad-base.json"
  run "$scripts/retire.sh" bad-base
fi
check "it retires that worker once its base reads again" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-bad-base" ]'

# A Codex worker belongs to the Anderton session that started it, renamed or not.
cx_record="$CLAUDE_CONFIG_DIR/anderton/workers/cx-side.json"
jq -nc --arg root "$rho" --arg dir "$work/wt-cx-side" \
  '{name: "cx-side", provider: "codex", launcher: "tmux", root: $root, dir: $dir, worktree: true, spawner: "rho-scope", spawnerSession: "rs-1"}' >"$cx_record"
rs_entry="$CLAUDE_CONFIG_DIR/sessions/$p_rs.json"
jq -c '.name = "rho-renamed"' "$rs_entry" >"$work/rs.tmp"
mv "$work/rs.tmp" "$rs_entry"
out=$(cd "$rho" && env CLAUDE_PID="$p_rs" "$scripts/waiting.sh" --codex-workers)
check "a project's Anderton renamed after it started a Codex worker still owns it" [ "$out" = "$cx_record" ]
out=$(cd "$rho" && env CLAUDE_PID="$p_rl" "$scripts/waiting.sh" --codex-workers)
check "and the repository's Anderton does not take it over" [ -z "$out" ]
jq -c '.name = "rho-scope" | .sessionId = "rs-after-clear"' "$rs_entry" >"$work/rs.tmp"
mv "$work/rs.tmp" "$rs_entry"
(cd "$rho" && env CLAUDE_PID="$p_rs" CLAUDE_CODE_SESSION_ID=rs-after-clear "$scripts/claim.sh" --scope side >/dev/null)
out=$(cd "$rho" && env CLAUDE_PID="$p_rs" "$scripts/waiting.sh" --codex-workers)
check "a legacy Codex worker follows its named project Anderton after /clear changes the spawner session ID" [ "$out" = "$cx_record" ]
rm -f "$cx_record"

# Retiring a Codex worker. Ownership and the daemon's answer are faked; finding the worker's pane by its recorded id,
# the title check and the worktree checks are retire.sh's own.
codexdir="$work/codex-scripts"
mkdir -p "$codexdir"
cp "$scripts/retire.sh" "$scripts/session-lib.sh" "$scripts/worker.sh" "$scripts/codex-workers.sh" "$scripts/claude-worker.py" "$scripts/worker_reports.py" "$codexdir/"
cat >"$codexdir/waiting.sh" <<FAKE
#!/usr/bin/env bash
# The owned record first and another after a pause, as the real lister writes them one by one.
echo "$CLAUDE_CONFIG_DIR/anderton/workers/cx-tab.json"
sleep 0.3
echo "$CLAUDE_CONFIG_DIR/anderton/workers/cx-herdr.json"
FAKE
# The daemon's inactive answer: yes, or with $FAKE_INACTIVE_PASSES yes only that many times in a row. With
# $FAKE_RETITLE_AT, that call also retitles every pane, as a user switching conversations during it would.
cat >"$codexdir/codex-worker.py" <<'FAKE'
#!/usr/bin/env bash
# The thread's messages since its last report: none, or with $FAKE_INBOUND those it holds.
# With $FAKE_INBOUND_FROM, only from that call on, as a turn typed while retire.sh works.
if [ "$1" = inbound-since-report ]; then
  calls=$(( $(cat "$FAKE_LOG.inbound" 2>/dev/null || echo 0) + 1 ))
  echo "$calls" >"$FAKE_LOG.inbound"
  if [ -n "${FAKE_INBOUND:-}" ] && [ "$calls" -ge "${FAKE_INBOUND_FROM:-1}" ]; then printf '%s\n' "$FAKE_INBOUND"; exit 4; fi
  # With $FAKE_ACTIVE_AFTER_SCAN, a turn starts in the thread just after the second read.
  if [ -n "${FAKE_ACTIVE_AFTER_SCAN:-}" ] && [ "$calls" -ge 2 ]; then : >"$FAKE_LOG.became-active"; fi
  echo '{"messages":[]}'
  exit 0
fi
# Its last RESULT:, none unless $FAKE_LAST_RESULT holds one.
if [ "$1" = last-result ]; then printf '%s\n' "${FAKE_LAST_RESULT:-}"; exit "${FAKE_LAST_RESULT_EXIT:-0}"; fi
if [ "$1" = message ]; then
  printf '%s\n' "$@" >>"$FAKE_LOG.direction"
  exit "${FAKE_DIRECTION_EXIT:-0}"
fi
# Its latest turn; with $FAKE_TURN_AFTER_SCAN, another that came and failed just after the second read.
if [ "$1" = last-turn ]; then
  [ -z "${FAKE_TURN_UNREAD:-}" ] || exit 1
  if [ -n "${FAKE_TURN_AFTER_SCAN:-}" ] && [ "$(cat "$FAKE_LOG.inbound" 2>/dev/null || echo 0)" -ge 2 ]; then echo "turn-2 failed"; exit 0; fi
  echo "turn-1 ${FAKE_LAST_TURN:-completed}"
  exit 0
fi
if [ "$1" = state ]; then
  [ -d "$2.lock" ] && [ "${3:-}" = --prune ] || exit 1
  echo '{"type":"idle"}'
  exit 0
fi
n=$(cat "$FAKE_LOG.inactive" 2>/dev/null || echo 0)
echo $((n + 1)) >"$FAKE_LOG.inactive"
[ ! -e "$FAKE_LOG.became-active" ] || exit 1
if [ "$((n + 1))" = "${FAKE_RETITLE_AT:-}" ]; then
  for f in "$FAKE_LOG.panes-open" "$FAKE_LOG.herdr-panes"; do
    [ ! -f "$f" ] || { awk '{ $NF = "019a0000-9999-7222-8333-44445..."; print }' "$f" >"$f.tmp" && mv "$f.tmp" "$f"; }
  done
fi
[ -z "${FAKE_INACTIVE_PASSES:-}" ] || [ "$n" -lt "$FAKE_INACTIVE_PASSES" ]
FAKE
chmod +x "$codexdir/waiting.sh" "$codexdir/codex-worker.py"
cx_thread=019a0000-1111-7222-8333-444455556666
cx_title="${cx_thread:0:29}..."
tmux_pane() { # tmux_pane <pane id> [title]: that pane, open in the fake Codex tmux server, titled so
  awk -v p="$1" '$3 != p' "$FAKE_LOG.panes-open" >"$FAKE_LOG.panes-open.tmp" 2>/dev/null || true
  mv "$FAKE_LOG.panes-open.tmp" "$FAKE_LOG.panes-open"
  echo "/tmp/fake-codex-tmux 4 $1 ${2:-}" >>"$FAKE_LOG.panes-open"
}
cx_retire() { # cx_retire <name> [env...]: a fresh daemon count, nothing killed or closed yet
  local n=$1
  shift
  rm -f "$FAKE_LOG.inactive" "$FAKE_LOG.inbound" "$FAKE_LOG.became-active"
  : >"$FAKE_LOG.killed"
  : >"$FAKE_LOG.closed"
  run env "$@" "$codexdir/retire.sh" "$n"
}
rho_worker cx-tab
jq -c --arg id "$cx_thread" '. + {provider: "codex", launcher: "tmux", id: $id, tab: "@21", pane: "%21", socket: "/tmp/fake-codex-tmux", server: "4", label: "cx-tab"}' \
  "$CLAUDE_CONFIG_DIR/anderton/workers/cx-tab.json" >"$work/cx.tmp"
mv "$work/cx.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/cx-tab.json"
echo "/tmp/fake-codex-tmux 4 @21 cx-tab" >>"$FAKE_LOG.windows-open"
tmux_pane %21 "019a0000-9999-7222-8333-44445..."
cx_retire cx-tab
check "retire.sh leaves open a Codex pane now showing another conversation" \
  eval '[ "$status" -eq 1 ] && contains "does not show thread $cx_thread" && [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-cx-tab" ]'
tmux_pane %21 ""
cx_retire cx-tab
check "or one Codex has left, whose title it cleared" eval '[ "$status" -eq 1 ] && contains "does not show thread" && [ ! -s "$FAKE_LOG.killed" ]'
tmux_pane %21 "${cx_title}x"
cx_retire cx-tab
check "or one titled with a longer id that merely starts the same" eval '[ "$status" -eq 1 ] && contains "does not show thread" && [ ! -s "$FAKE_LOG.killed" ]'
tmux_pane %21 "$cx_title"
cx_retire cx-tab FAKE_LAST_RESULT="RESULT: PR ready
Open:
- the login page is slow"
check "a Codex worker whose last RESULT: leaves an item open is held, naming it" \
  eval '[ "$status" -eq 4 ] && contains "  - the login page is slow" && [ ! -s "$FAKE_LOG.killed" ]'
cx_retire cx-tab FAKE_LAST_RESULT_EXIT=1
check "and so is one whose last RESULT: cannot be read" eval '[ "$status" -eq 4 ] && contains "could not be read" && [ ! -s "$FAKE_LOG.killed" ]'
for entrypoint in worker.sh codex-workers.sh; do
  (cd "$rho" && env CLAUDE_PID="$p_rl" CLAUDE_CODE_SESSION_ID=rl-1 FAKE_DIRECTION_EXIT=4 "$codexdir/$entrypoint" \
    message cx-tab '--literal direction') >"$work/direction.out" 2>&1 && status=0 || status=$?
  check "$entrypoint preserves directions starting with dashes and propagates exit 4" \
    eval '[ "$status" -eq 4 ] && grep -qx -- "--literal direction" "$FAKE_LOG.direction"'
  rm -f "$FAKE_LOG.direction"
done
out=$(cd "$rho" && env CLAUDE_PID="$p_rl" CLAUDE_CODE_SESSION_ID=rl-1 "$codexdir/worker.sh" status cx-tab) &&
  status=0 || status=$?
check "worker status reconciles under the worker lock and releases it on exit" \
  eval '[ "$status" -eq 0 ] && [ "$out" = '"'"'{"type":"idle"}'"'"' ] &&
        [ ! -d "$CLAUDE_CONFIG_DIR/anderton/workers/cx-tab.json.lock" ]'
cx_lock="$CLAUDE_CONFIG_DIR/anderton/workers/cx-tab.json.lock"
mkdir "$cx_lock"
echo "$p_dead" >"$cx_lock/pid"
cx_retire cx-tab
check "a lock whose process was killed outright is refused by name, with the way out" \
  eval '[ "$status" -eq 1 ] && contains "$cx_lock was left by process $p_dead, which is gone. Remove it and rerun." && [ -d "$cx_lock" ]'
echo "$$ 1" >"$cx_lock/pid"
cx_retire cx-tab
check "and so is one whose process id another process has taken since" eval '[ "$status" -eq 1 ] && contains "left by process $$, which is gone"'
echo $$ >"$cx_lock/pid"
cx_retire cx-tab
check "but not a running process whose start was not recorded" eval '[ "$status" -eq 1 ] && contains "may still hold $cx_lock (process $$)" && ! contains "is gone"'
spawn; p_holder=$pid
echo "$p_holder" >"$cx_lock/pid"
mkdir -p "$work/blind-ps"
printf '#!/bin/sh\ncase "$*" in *"-p %s"*) exit 1 ;; esac\nexec /bin/ps "$@"\n' "$p_holder" >"$work/blind-ps/ps"
chmod +x "$work/blind-ps/ps"
cx_retire cx-tab PATH="$work/blind-ps:$PATH"
check "nor one ps fails to show" eval '[ "$status" -eq 1 ] && contains "may still hold $cx_lock (process $p_holder)" && ! contains "is gone"'
echo "$$ $(proc_start $$)" >"$cx_lock/pid"
cx_retire cx-tab
check "and one a running process holds names that process" eval '[ "$status" -eq 1 ] && contains "(process $$). Rerun once it ends."'
rm -r "$cx_lock"
cx_retire cx-tab FAKE_INACTIVE_PASSES=0
check "retire.sh keeps a Codex worker while a direction is still pending" \
  eval '[ "$status" -eq 1 ] && contains "undelivered direction" && [ ! -s "$FAKE_LOG.killed" ] &&
        [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/cx-tab.json" ] && [ -d "$work/wt-cx-tab" ]'
cx_retire cx-tab FAKE_INACTIVE_PASSES=1
check "or one whose thread starts a turn while retire.sh checks it" eval '[ "$status" -eq 1 ] && contains "became active" && [ ! -s "$FAKE_LOG.killed" ]'
cx_retire cx-tab FAKE_RETITLE_AT=2
check "or one switched to another conversation during that last daemon call" \
  eval '[ "$status" -eq 1 ] && contains "changed while retiring" && [ ! -s "$FAKE_LOG.killed" ]'
# Its pane closed and its thread opened by hand on another account's home: the recorded daemon says notLoaded.
cx_elsewhere=$(cd "$(mktemp -d /tmp/anderton-cx.XXXXXX)" && pwd -P)
printf '#!/usr/bin/env bash\n[ "$1" = --locate-thread ] && [ "$2" = %s ] && { echo %s; exit 0; }\nexit 7\n' "$cx_thread" "$cx_elsewhere" >"$work/locate-accounts"
chmod +x "$work/locate-accounts"
awk '$3 != "%21"' "$FAKE_LOG.panes-open" >"$FAKE_LOG.panes-open.tmp"
mv "$FAKE_LOG.panes-open.tmp" "$FAKE_LOG.panes-open"
cx_retire cx-tab ANDERTON_CODEX_ACCOUNTS="$work/locate-accounts"
check "or one whose thread a daemon on another account's home has open after its pane closed" \
  eval '[ "$status" -eq 1 ] && contains "is open on $cx_elsewhere" && [ -d "$work/wt-cx-tab" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/cx-tab.json" ]'
rm -rf "$cx_elsewhere"
tmux_pane %21 "$cx_title"
awk '$3 != "@21"' "$FAKE_LOG.windows-open" >"$FAKE_LOG.windows-open.tmp"
mv "$FAKE_LOG.windows-open.tmp" "$FAKE_LOG.windows-open"
tmux_pane %21 "019a0000-9999-7222-8333-44445..."
cx_retire cx-tab
check "or one moved out of its window, which is gone, while it runs another conversation" \
  eval '[ "$status" -eq 1 ] && contains "does not show thread" && [ -d "$work/wt-cx-tab" ]'
echo "/tmp/fake-codex-tmux 4 @21 cx-tab" >>"$FAKE_LOG.windows-open"
tmux_pane %21 "[ ! ] Action Required | $cx_title"
tmux_pane %22 ""
cx_retire cx-tab FAKE_INBOUND='{"messages":[{"at":"2026-11-18T11:06:40.250Z","from":"the user","line":"Also add the retry check."}]}'
check "retire.sh holds a Codex worker whose thread has a turn typed in its pane since its last report, closing nothing" \
  eval '[ "$status" -eq 4 ] && contains "2026-11-18T11:06:40.250Z  the user: Also add the retry check." &&
        [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-cx-tab" ]'
cx_retire cx-tab FAKE_INBOUND_FROM=2 FAKE_INBOUND='{"messages":[{"at":"2026-11-18T11:06:40.250Z","from":"the user","line":"Also add the retry check."}]}'
check "or one typed while retire.sh works: its conversation is read again just before the pane closes" \
  eval '[ "$status" -eq 4 ] && [ "$(cat "$FAKE_LOG.inbound")" -eq 2 ] && [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-cx-tab" ]'
cx_retire cx-tab FAKE_ACTIVE_AFTER_SCAN=1
check "or one whose thread starts a turn after that read: the thread is checked for activity after it, before the close" \
  eval '[ "$status" -eq 1 ] && contains "became active while retiring" && [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-cx-tab" ]'
cx_retire cx-tab FAKE_TURN_AFTER_SCAN=1
check "or one whose thread was sent a turn after that read that has failed since: its message is unread" \
  eval '[ "$status" -eq 1 ] && contains "became active while retiring" && [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-cx-tab" ]'
cx_retire cx-tab FAKE_TURN_UNREAD=1
check "or one whose latest turn cannot be read, since one may have come" \
  eval '[ "$status" -eq 1 ] && [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-cx-tab" ]'
# The home its record names, which the account helper also finds its thread open on.
cx_home=$(cd "$(mktemp -d /tmp/anderton-cxhome.XXXXXX)" && pwd -P)
printf '#!/usr/bin/env bash\n[ "$1" = --locate-thread ] && [ "$2" = %s ] && { echo %s; exit 0; }\nexit 7\n' "$cx_thread" "$cx_home" >"$work/locate-same"
chmod +x "$work/locate-same"
jq -c --arg home "$cx_home" '.codexHome = $home' "$CLAUDE_CONFIG_DIR/anderton/workers/cx-tab.json" >"$work/cx.tmp"
mv "$work/cx.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/cx-tab.json"
cx_retire cx-tab ANDERTON_CODEX_ACCOUNTS="$work/locate-same"
check "and closes the pane still showing its thread, as Codex titles it, cut to 29 characters" \
  eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-cx-tab" ]'
check "a clean retirement whose thread is open on the home its record names leaves nothing behind" \
  eval '[ "$status" -eq 0 ] && contains "Retired '"'"'cx-tab'"'"'." && [ -z "$(ls "$CLAUDE_CONFIG_DIR/anderton/workers" | grep "^cx-tab\.")" ] && [ -d "$cx_home" ]'
rm -rf "$cx_home"
check "that pane only, by its id: a pane split beside it, though untitled, stays open" \
  eval '[ "$(cat "$FAKE_LOG.killed")" = "/tmp/fake-codex-tmux pane %21" ] && grep -q " %22" "$FAKE_LOG.panes-open"'
check "owned though the lister was still writing after its record" eval '! contains "does not own"'
rho_worker cx-old
jq -c --arg id "$cx_thread" '. + {provider: "codex", launcher: "tmux", id: $id, tab: "@23", socket: "/tmp/fake-codex-tmux", server: "4", label: "cx-old"}' \
  "$CLAUDE_CONFIG_DIR/anderton/workers/cx-old.json" >"$work/cx.tmp"
mv "$work/cx.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/cx-old.json"
echo "/tmp/fake-codex-tmux 4 @23 cx-old" >>"$FAKE_LOG.windows-open"
cp "$codexdir/waiting.sh" "$work/waiting.keep"
printf '#!/usr/bin/env bash\necho "%s"\n' "$CLAUDE_CONFIG_DIR/anderton/workers/cx-old.json" >"$codexdir/waiting.sh"
cx_retire cx-old
check "a Codex worker recorded without its pane keeps its window until the user closes it" \
  eval '[ "$status" -eq 1 ] && contains "recorded without its pane" && [ ! -s "$FAKE_LOG.killed" ]'
awk '$3 == "@23" { $4 = "renamed-by-user" } { print }' "$FAKE_LOG.windows-open" >"$FAKE_LOG.windows-open.tmp"
mv "$FAKE_LOG.windows-open.tmp" "$FAKE_LOG.windows-open"
cx_retire cx-old
check "or renames it, which no longer marks it the worker's" \
  eval '[ "$status" -eq 1 ] && contains "recorded without its pane" && contains "unrelated tab" && ! contains "worktree remove" && [ ! -s "$FAKE_LOG.killed" ] && [ -d "$work/wt-cx-old" ]'
awk '$3 != "@23"' "$FAKE_LOG.windows-open" >"$FAKE_LOG.windows-open.tmp"
mv "$FAKE_LOG.windows-open.tmp" "$FAKE_LOG.windows-open"
cx_retire cx-old
check "and is retired once that window is gone" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-cx-old" ] && ! contains "last turn"'
rho_worker cx-failed
jq -c --arg id "$cx_thread" '. + {provider: "codex", launcher: "tmux", id: $id, tab: "@24", socket: "/tmp/fake-codex-tmux", server: "4", label: "cx-failed"}' \
  "$CLAUDE_CONFIG_DIR/anderton/workers/cx-failed.json" >"$work/cx.tmp"
mv "$work/cx.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/cx-failed.json"
printf '#!/usr/bin/env bash\necho "%s"\n' "$CLAUDE_CONFIG_DIR/anderton/workers/cx-failed.json" >"$codexdir/waiting.sh"
cx_retire cx-failed FAKE_LAST_TURN=failed
check "one whose last turn failed is retired too, saying that it failed" \
  eval '[ "$status" -eq 0 ] && contains "The last turn of '"'"'cx-failed'"'"' failed" && [ ! -e "$work/wt-cx-failed" ]'
cp "$work/waiting.keep" "$codexdir/waiting.sh"
rho_worker cx-herdr
jq -c --arg id "$cx_thread" --arg sock "$work/herdr.sock" \
  '. + {provider: "codex", launcher: "herdr", id: $id, tab: "w9:t40", pane: "w9:p40", socket: $sock, label: "cx-herdr"}' \
  "$CLAUDE_CONFIG_DIR/anderton/workers/cx-herdr.json" >"$work/cx.tmp"
mv "$work/cx.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/cx-herdr.json"
echo "$work/herdr.sock w9:t40 cx-herdr" >>"$FAKE_LOG.tabs-open"
echo "$work/herdr.sock w9:p40 019a0000-9999-7222-8333-44445..." >"$FAKE_LOG.herdr-panes"
cx_retire cx-herdr
check "in herdr too, a Codex pane showing another conversation stays open" \
  eval '[ "$status" -eq 1 ] && contains "does not show thread" && [ ! -s "$FAKE_LOG.closed" ]'
echo "$work/herdr.sock w9:p40 $cx_title" >"$FAKE_LOG.herdr-panes"
cx_retire cx-herdr
check "and one showing its thread is closed, that pane only" \
  eval '[ "$status" -eq 0 ] && [ "$(cat "$FAKE_LOG.closed")" = "pane w9:p40" ] && [ ! -e "$work/wt-cx-herdr" ]'

# spawn.sh starts a Codex worker with the title retire.sh reads; without it no Codex tab could be closed.
cxs="$work/codex-spawn"
# A Unix socket path is capped near 104 bytes, which macOS's TMPDIR can exceed.
cxhome=$(mktemp -d /tmp/anderton-cx.XXXXXX)
mkdir -p "$cxs" "$cxhome/app-server-control"
cp "$scripts/spawn.sh" "$scripts/session-lib.sh" "$cxs/"
cat >"$cxs/codex-worker.py" <<FAKE
#!/usr/bin/env bash
echo "\$*" >>"$FAKE_LOG.codex-worker"
case " \$* " in *" --token "*) echo "$cx_thread" ;; esac
FAKE
printf '#!/usr/bin/env bash\n' >"$work/bin/codex"
chmod +x "$cxs/codex-worker.py" "$work/bin/codex"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$cxhome/app-server-control/app-server-control.sock"
cx_spawn() {
  rm -f "$FAKE_LOG.window" "$FAKE_LOG.codex-worker"
  set +e
  out=$(cd "$rho" && printf 'Task.\n' | env CLAUDE_CODE_SESSION_ID=rl-1 CLAUDE_PID="$p_rl" CODEX_HOME="$cxhome" TMUX=/tmp/fake-tmux,1,0 \
    FAKE_TMUX_WINDOW=@41 "$cxs/spawn.sh" --model default --effort low "$@" 2>&1)
  status=$?
  set -e
}
before=$(date +%s)
cx_spawn --provider codex cx-titled
check "spawn.sh starts a Codex worker in tmux" [ "$status" -eq 0 ]
check "titling its tab with the thread id" grep -qxF 'tui.terminal_title=["thread-id"]' "$FAKE_LOG.window"
check "with a status line that leaves out the plan's usage" [ "$(grep -B1 -xF 'tui.status_line=["model-with-reasoning","current-dir","context-used"]' "$FAKE_LOG.window" | head -n 1)" = -c ]
check "at the effort it was given" grep -qxF 'model_reasoning_effort="low"' "$FAKE_LOG.window"
check "on the model its Codex configuration names, passing no -m for default" eval '! grep -qx -- -m "$FAKE_LOG.window" &&
  [ "$(jq -r '"'"'"\(.model) \(.effort)"'"'"' "$CLAUDE_CONFIG_DIR/anderton/workers/cx-titled.json")" = "default low" ]'
check "omitting --speed leaves the Codex launch tier at the account default" no_match '^service_tier=' "$FAKE_LOG.window"
check "and records the thread it registered" [ "$(jq -r .id "$CLAUDE_CONFIG_DIR/anderton/workers/cx-titled.json" 2>/dev/null)" = "$cx_thread" ]
# Listing a worktree's threads by cwd scans the daemon's whole history when there are none, as in a new worktree.
check "finding it among threads created since its launch, with no lookup by worktree first" eval \
  '[ "$(wc -l <"$FAKE_LOG.codex-worker")" -eq 1 ] && grep -q -- " --since [0-9][0-9]* --token " "$FAKE_LOG.codex-worker"'
check "and keeping that launch time for a later registration" \
  [ "$(jq -r --argjson before "$before" '.codexLaunchedAt >= $before' "$CLAUDE_CONFIG_DIR/anderton/workers/cx-titled.json")" = true ]
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/cx-titled.json"
[ ! -d "$work/wt-cx-titled" ] || git -C "$rho" worktree remove --force "$work/wt-cx-titled"

for speed in standard fast ultrafast; do
  worker_name="cx-$speed"
  cx_spawn --provider codex --speed "$speed" "$worker_name"
  check "spawn.sh accepts --speed $speed for a Codex worker" [ "$status" -eq 0 ]
  if [ "$speed" = standard ]; then
    check "--speed standard leaves the Codex launch tier at the account default" no_match '^service_tier=' "$FAKE_LOG.window"
  else
    check "--speed $speed passes the matching -c service_tier override" \
      awk -v tier="service_tier=\"$speed\"" '
        $0 == tier && previous == "-c" { found = 1 }
        { previous = $0 }
        END { exit !found }
      ' "$FAKE_LOG.window"
  fi
  rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/$worker_name.json"
  [ ! -d "$work/wt-$worker_name" ] || git -C "$rho" worktree remove --force "$work/wt-$worker_name"
done
for provider in claude agy; do
  cx_spawn --provider "$provider" --speed standard "speed-$provider"
  check "spawn.sh refuses --speed for $provider before allocating a worker" eval \
    '[ "$status" -eq 2 ] && contains "Only Codex workers support --speed" && [ ! -e "$FAKE_LOG.window" ] &&
     [ ! -e "$work/wt-speed-$provider" ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/workers/speed-$provider.json" ]'
done
cx_spawn --provider codex --speed turbo cx-invalid
check "spawn.sh refuses an unknown Codex speed" eval \
  '[ "$status" -eq 2 ] && contains "standard|fast|ultrafast" && [ ! -e "$FAKE_LOG.window" ]'
cx_spawn --provider codex --model codex-fixture-model cx-model
check "with no models.json, a Codex model other than default is refused" eval \
  '[ "$status" -eq 2 ] && contains "not on the allowlist for codex workers (default)" && [ ! -e "$FAKE_LOG.window" ]'
printf '{"codex": ["default", "codex-fixture-model"]}' > "$CLAUDE_CONFIG_DIR/anderton/models.json"
cx_spawn --provider codex --model codex-fixture-model cx-model
check "and one models.json lists starts on it, as -m" eval '[ "$status" -eq 0 ] && [ "$(grep -A1 -x -- -m "$FAKE_LOG.window" | tail -n 1)" = codex-fixture-model ]'
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/cx-model.json" "$CLAUDE_CONFIG_DIR/anderton/models.json"
[ ! -d "$work/wt-cx-model" ] || git -C "$rho" worktree remove --force "$work/wt-cx-model"

# With a Codex account helper, a new worker starts on the home it names. Homes are compared as spawn.sh resolves them
# (macOS's /tmp is a link).
cxhome=$(cd "$cxhome" && pwd -P)
cxnext=$(cd "$(mktemp -d /tmp/anderton-cx.XXXXXX)" && pwd -P)
mkdir -p "$cxnext/app-server-control"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$cxnext/app-server-control/app-server-control.sock"
cat >"$work/accounts" <<'FAKE'
#!/usr/bin/env bash
if [ "$1" = --locate-thread ]; then
  echo "$*" >>"$FAKE_LOG.locate"
  [ -n "${FAKE_ACCOUNTS_LOCATE:-}" ] || exit 4
  echo "$FAKE_ACCOUNTS_LOCATE"
  exit 0
fi
echo "$CODEX_HOME $*" >>"$FAKE_LOG.accounts"
[ "$1" != --start-home ] || pwd -P >"$FAKE_LOG.start-dir"
case $1 in
  --is-limited) exit "${FAKE_ACCOUNTS_LIMITED:-0}" ;;
  --start-home) echo "${FAKE_ACCOUNTS_START:-$FAKE_ACCOUNTS_HOME}"; exit 0 ;;
esac
if [ -n "${FAKE_ACCOUNTS_REFUSE:-}" ]; then echo "accounts: no account other than $CODEX_HOME is confirmed to dispatch every hook" >&2; exit 3; fi
echo "$FAKE_ACCOUNTS_HOME"
FAKE
chmod +x "$work/accounts"
rm -f "$FAKE_LOG.window" "$FAKE_LOG.accounts"
set +e
out=$(cd "$rho" && printf 'Task.\n' | env CLAUDE_CODE_SESSION_ID=rl-1 CLAUDE_PID="$p_rl" CODEX_HOME="$cxhome" TMUX=/tmp/fake-tmux,1,0 \
  FAKE_TMUX_WINDOW=@42 ANDERTON_CODEX_ACCOUNTS="$work/accounts" FAKE_ACCOUNTS_HOME="$cxnext" \
  "$cxs/spawn.sh" --provider codex --model default --effort low cx-moved 2>&1)
status=$?
set -e
check "spawn.sh starts a Codex worker on the home the account helper names, asked from the worker's worktree" eval \
  '[ "$status" -eq 0 ] && [ "$(cat "$FAKE_LOG.accounts")" = "$cxhome --start-home --same-store --" ] &&
   [ "$(cat "$FAKE_LOG.start-dir")" = "$work/wt-cx-moved" ] &&
   [ "$(jq -r .codexHome "$CLAUDE_CONFIG_DIR/anderton/workers/cx-moved.json")" = "$cxnext" ] &&
   grep -qxF "unix://$cxnext/app-server-control/app-server-control.sock" "$FAKE_LOG.window"'
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/cx-moved.json"
for answer in "exit 2" "exit 0"; do
  printf '#!/bin/sh\n%s\n' "$answer" >"$work/old-accounts"
  chmod +x "$work/old-accounts"
  out=$(env ANDERTON_CODEX_ACCOUNTS="$work/old-accounts" bash -c '. "$1/session-lib.sh" && codex_start_home "$2"' _ "$scripts" "$cxhome" 2>"$work/accounts-warning")
  check "an account helper that names no home ($answer) leaves the session on its own, with a warning that names it" \
    eval '[ "$out" = "$cxhome" ] && grep -qF "Warning: the Codex account helper $work/old-accounts named no home" "$work/accounts-warning"'
done
[ ! -d "$work/wt-cx-moved" ] || git -C "$rho" worktree remove --force "$work/wt-cx-moved"

# A relative helper path names the helper beside the caller, never one in the worker's new worktree.
mkdir -p "$rho/tools"
cp "$work/accounts" "$rho/tools/accounts"
rel_accounts=tools/accounts
rm -f "$FAKE_LOG.accounts" "$FAKE_LOG.start-dir"
set +e
out=$(cd "$rho" && printf 'Task.\n' | env CLAUDE_CODE_SESSION_ID=rl-1 CLAUDE_PID="$p_rl" CODEX_HOME="$cxhome" TMUX=/tmp/fake-tmux,1,0 \
  FAKE_TMUX_WINDOW=@43 ANDERTON_CODEX_ACCOUNTS="$rel_accounts" FAKE_ACCOUNTS_HOME="$cxnext" \
  "$cxs/spawn.sh" --provider codex --model default --effort low cx-relative 2>&1)
status=$?
set -e
check "spawn.sh reaches a relative account helper path from the caller's directory, asking it from the worktree" eval \
  '[ "$status" -eq 0 ] && [ "$(cat "$FAKE_LOG.start-dir")" = "$work/wt-cx-relative" ] &&
   [ "$(jq -r .codexHome "$CLAUDE_CONFIG_DIR/anderton/workers/cx-relative.json")" = "$cxnext" ]'
rm -rf "$CLAUDE_CONFIG_DIR/anderton/workers/cx-relative.json" "$rho/tools"
[ ! -d "$work/wt-cx-relative" ] || git -C "$rho" worktree remove --force "$work/wt-cx-relative"

# A worker whose daemon does not start, in a worktree a checkout hook left a file in, keeps its worktree and a record
# retire.sh can find, though it never launched.
printf '#!/usr/bin/env bash\nexit 1\n' >"$work/bin/codex"
mkdir -p "$work/checkout-hooks"
printf '#!/usr/bin/env bash\ntouch left-by-hook\n' >"$work/checkout-hooks/post-checkout"
chmod +x "$work/checkout-hooks/post-checkout"
git -C "$rho" config core.hooksPath "$work/checkout-hooks"
cxnodaemon=$(cd "$(mktemp -d /tmp/anderton-cx.XXXXXX)" && pwd -P)
set +e
out=$(cd "$rho" && printf 'Task.\n' | env CLAUDE_CODE_SESSION_ID=rl-1 CLAUDE_PID="$p_rl" CODEX_HOME="$cxhome" TMUX=/tmp/fake-tmux,1,0 \
  FAKE_TMUX_WINDOW=@44 ANDERTON_CODEX_ACCOUNTS="$work/accounts" FAKE_ACCOUNTS_HOME="$cxnodaemon" \
  "$cxs/spawn.sh" --provider codex --model default --effort low cx-nodaemon 2>&1)
status=$?
set -e
git -C "$rho" config --unset core.hooksPath
check "spawn.sh keeps the worktree and records it when the worker's daemon does not start before launch" eval \
  '[ "$status" -eq 1 ] && contains "Could not start the Codex daemon of $cxnodaemon" && [ -f "$work/wt-cx-nodaemon/left-by-hook" ] &&
   [ "$(jq -r ".dir + \" \" + (.codexLaunchedAt | tostring)" "$CLAUDE_CONFIG_DIR/anderton/workers/cx-nodaemon.json")" = "$work/wt-cx-nodaemon null" ]'
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/cx-nodaemon.json" "$work/bin/codex"
rm -rf "$cxnodaemon"
[ ! -d "$work/wt-cx-nodaemon" ] || git -C "$rho" worktree remove --force "$work/wt-cx-nodaemon"

# A Codex worker whose latest turn failed at its account's usage limit moves to the account the helper names, across
# sweeps so no sweep waits: the first stops its pane's client, a later one waits until the old daemon has let go of the
# thread, resumes it on the new home (both homes read one conversation store), reopens the pane there and tells the
# worker to continue. The daemon's answers are faked.
fodir="$work/codex-failover"
mkdir -p "$fodir"
cp "$scripts/codex-workers.sh" "$scripts/session-lib.sh" "$fodir/"
cat >"$fodir/waiting.sh" <<FAKE
#!/usr/bin/env bash
for f in "$CLAUDE_CONFIG_DIR/anderton/workers/cx-fail.json" "$CLAUDE_CONFIG_DIR/anderton/workers/cx-fail2.json"; do
  [ ! -f "\$f" ] || echo "\$f"
done
FAKE
cat >"$fodir/codex-worker.py" <<'FAKE'
#!/usr/bin/env bash
case $1 in
  sweep)
    shift
    for record; do
      echo "$(jq -r .name "$record") turn failed at the usage limit."
      printf '%s\t%s\n' "$record" "${FAKE_SWEPT_THREAD:-$(jq -r .id "$record")}" >>"$ANDERTON_CODEX_LIMITED"
    done ;;
  limited)
    [ -d "$2.lock" ] || exit 1
    jq -e '.codexFailover | . == null or .moved != true and .resumed != true' "$2" >/dev/null || exit 3
    echo limited >>"$FAKE_LOG.order"
    printf 'turn-9\nYou%sve hit your usage limit. Try again at 9:00 PM.\n' "'" ;;
  unloaded) echo unloaded >>"$FAKE_LOG.order"; [ -z "${FAKE_STILL_LOADED:-}" ] ;;
  resume-on) echo resume-on >>"$FAKE_LOG.order"; echo "$2 $3" >>"$FAKE_LOG.move" ;;
  still-limited) [ -z "${FAKE_STILL_EXIT:-}" ] || exit "$FAKE_STILL_EXIT"; [ -z "${FAKE_MOVED_ON:-}" ] || exit 3 ;;
  message) [ -z "${FAKE_MESSAGE_FAIL:-}" ] || exit "$FAKE_MESSAGE_FAIL"; printf '%s\n' "$4" >>"$FAKE_LOG.direction" ;;
esac
FAKE
chmod +x "$fodir/waiting.sh" "$fodir/codex-worker.py"
cx_setup() { # cx_setup [name] [codexFailover json]: worker <name> (default cx-fail), recorded on $cxhome in pane %31
  local name=${1:-cx-fail}
  rm -f "$FAKE_LOG.accounts" "$FAKE_LOG.locate" "$FAKE_LOG.move" "$FAKE_LOG.respawn" "$FAKE_LOG.respawns" "$FAKE_LOG.direction" "$FAKE_LOG.order"
  rho_worker "$name"
  jq -c --arg id "$cx_thread" --arg home "$cxhome" --arg name "$name" --argjson prior "${2:-null}" '. + {provider: "codex", launcher: "tmux",
    id: $id, tab: "@31", pane: "%31", socket: "/tmp/fake-codex-tmux", server: "4", label: $name, codexHome: $home}
    + if $prior == null then {} else {codexFailover: $prior} end' \
    "$CLAUDE_CONFIG_DIR/anderton/workers/$name.json" >"$work/cx.tmp"
  mv "$work/cx.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/$name.json"
  tmux_pane %31 "$cx_title"
}
cx_sweep() { # cx_sweep [env...]: one sweep; sets $out and $status
  set +e
  out=$(cd "$rho" && env CLAUDE_PID="$p_rl" CLAUDE_CODE_SESSION_ID=rl-1 ANDERTON_CODEX_ACCOUNTS="$work/accounts" \
    FAKE_ACCOUNTS_HOME="$cxnext" "$@" "$fodir/codex-workers.sh" sweep 2>&1)
  status=$?
  set -e
}
cx_record() { jq -r "$1" "$CLAUDE_CONFIG_DIR/anderton/workers/${2:-cx-fail}.json"; }
cx_teardown() {
  local name
  for name in cx-fail cx-fail2; do
    [ -f "$CLAUDE_CONFIG_DIR/anderton/workers/$name.json" ] || continue
    rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/$name.json"
    git -C "$rho" worktree remove --force "$work/wt-$name"
  done
}
cx_setup
cx_sweep
check "the first sweep only stops the pane's client of a worker at its usage limit, and records that it did" eval \
  '[ "$status" -eq 0 ] && [ "$(tr "\n" " " <"$FAKE_LOG.order")" = "limited respawn " ] && [ ! -e "$FAKE_LOG.accounts" ] &&
   [ "$(cx_record ".codexFailover | \"\\(.stage) \\(.paneStopped)\"")" = "stopped true" ] && ! contains "continues"'
: >"$FAKE_LOG.order"
cx_sweep
check "a later sweep moves it to the account the helper names" eval \
  '[ "$status" -eq 0 ] && [ "$(cx_record .codexHome)" = "$cxnext" ] && [ "$(grep -c . "$FAKE_LOG.respawns")" -eq 1 ] && [ ! -e "$FAKE_LOG.direction" ]'
cx_sweep
check "and the next one continues it there" eval '[ "$status" -eq 0 ] && contains "continues on $cxnext. Its pane shows it there."'
check "the helper marking the account it ran on, with the limit message, and naming the next" \
  [ "$(cat "$FAKE_LOG.accounts")" = "$cxhome --move-thread $cx_thread --message You've hit your usage limit. Try again at 9:00 PM." ]
check "once the old daemon had let go of it, then resumed on the new home, before its pane reopened" \
  [ "$(tr '\n' ' ' <"$FAKE_LOG.order")" = "limited unloaded resume-on respawn " ]
check "its pane reopened at that thread on the new home's daemon, titled with it for retire.sh, still without the plan's usage" \
  [ "$(tr '\n' ' ' <"$FAKE_LOG.respawn")" = "respawn-pane -k -t %31 -e CODEX_HOME=$cxnext codex resume $cx_thread --remote unix://$cxnext/app-server-control/app-server-control.sock -c tui.terminal_title=[\"thread-id\"] -c tui.status_line=[\"model-with-reasoning\",\"current-dir\",\"context-used\"] " ]
check "and told to continue without repeating completed work" grep -q "Check the current state before repeating" "$FAKE_LOG.direction"
check "and the move recorded against the limited turn, with no step left owed" \
  [ "$(cx_record '.codexFailover | "\(.turn) \(.moved) \(.marked) \(.reopen) \(.continue)"')" = "turn-9 true true false false" ]
: >"$FAKE_LOG.order"
rm -f "$FAKE_LOG.respawn" "$FAKE_LOG.direction"
cx_sweep
check "and a later sweep neither moves it again nor repeats a step" eval \
  '[ ! -s "$FAKE_LOG.order" ] && [ ! -e "$FAKE_LOG.respawn" ] && [ ! -e "$FAKE_LOG.direction" ] && [ "$(cx_record .codexHome)" = "$cxnext" ]'
cx_teardown

# A sweep that stopped after recording the move owes the steps that did not run.
cx_owed() { # cx_owed <reopen> <continue>: cx-fail moved to $cxnext, owing those steps
  cx_setup cx-fail "{\"turn\": \"turn-9\", \"at\": 0, \"moved\": true, \"marked\": true, \"paneStopped\": true, \"reopen\": $1, \"continue\": $2}"
  jq --arg home "$cxnext" --arg from "$cxhome" '.codexHome = $home | .codexFailover.from = $from' \
    "$CLAUDE_CONFIG_DIR/anderton/workers/cx-fail.json" >"$work/cx.tmp"
  mv "$work/cx.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/cx-fail.json"
}
cx_owed true true
cx_sweep
check "an owed reopen runs on the new home, and the owed direction to continue is sent" eval \
  '[ ! -e "$FAKE_LOG.move" ] && grep -q -- "-e CODEX_HOME=$cxnext codex resume $cx_thread" "$FAKE_LOG.respawns" &&
   contains "continues on $cxnext" && grep -q "Check the current state before repeating" "$FAKE_LOG.direction" &&
   [ "$(cx_record ".codexFailover | \"\\(.reopen) \\(.continue)\"")" = "false false" ]'
cx_teardown

# Run by a watch's probe, the closing notice stays owed until the watch has told it: a busy pane hears it on a later sweep.
cx_owed false true
rm -rf "$work/cx-state" "$work/cx-stage"
mkdir -p "$work/cx-state" "$work/cx-stage"
cx_sweep "ANDERTON_PROBE_STATE=$work/cx-state" "ANDERTON_PROBE_STAGE=$work/cx-stage"
check "a watch's sweep continues the worker and stages its notice" eval 'contains "continues on $cxnext" &&
  grep -q "Check the current state before repeating" "$FAKE_LOG.direction"'
rm -f "$work/cx-stage/"* "$FAKE_LOG.direction"
cx_sweep "ANDERTON_PROBE_STATE=$work/cx-state" "ANDERTON_PROBE_STAGE=$work/cx-stage"
check "when the pane was busy, the next sweep tells it again, without repeating the step" eval 'contains "continues on $cxnext" &&
  [ ! -e "$FAKE_LOG.direction" ]'
mv "$work/cx-stage/"* "$work/cx-state/"
cx_sweep "ANDERTON_PROBE_STATE=$work/cx-state" "ANDERTON_PROBE_STAGE=$work/cx-stage"
check "and once the watch has told it, nothing more is owed" eval '! contains "continues on" && [ "$(cx_record .codexFailover.notice)" = null ]'
cx_teardown

cx_owed false true
cx_sweep FAKE_MESSAGE_FAIL=1
check "a direction to continue that did not confirm is not sent again: the watch says to check first" eval \
  'contains "unconfirmed: check its status before resending" && [ "$(cx_record .codexFailover.continue)" = false ]'
cx_sweep
check "and no later sweep sends it" eval '[ ! -e "$FAKE_LOG.direction" ] && ! contains "continue"'
cx_teardown

cx_owed false true
cx_sweep FAKE_MOVED_ON=1
check "no direction to continue goes to a conversation that has moved on past its limited turn" eval \
  '[ ! -e "$FAKE_LOG.direction" ] && contains "has moved on since, so no direction to continue was sent"'
cx_teardown

cx_owed false true
cx_sweep FAKE_STILL_EXIT=1
check "a daemon that does not answer whether the conversation moved on keeps the direction to continue owed" eval \
  '[ ! -e "$FAKE_LOG.direction" ] && contains "whose daemon did not answer" && [ "$(cx_record .codexFailover.continue)" = true ]'
cx_sweep
check "and the next sweep sends it" eval 'grep -q "Check the current state before repeating" "$FAKE_LOG.direction" && [ "$(cx_record .codexFailover.continue)" = false ]'
cx_teardown

# While its pane shows the placeholder, a direction would start a turn on the old account.
cx_setup cx-fail '{"turn": "turn-9", "at": 0, "moved": false, "marked": true, "stage": "stopped", "paneStopped": true}'
set +e
out=$(cd "$rho" && env CLAUDE_PID="$p_rl" CLAUDE_CODE_SESSION_ID=rl-1 "$fodir/codex-workers.sh" message cx-fail "keep going" 2>&1)
status=$?
set -e
check "a worker moving to another account refuses a direction until the move ends" eval \
  '[ "$status" -eq 1 ] && contains "is moving to another Codex account" && [ ! -e "$FAKE_LOG.direction" ]'
cx_teardown

cx_owed true false
tmux_pane %31 "019a0000-9999-7222-8333-44445..."
cx_sweep
check "an owed reopen leaves a pane that now shows something else, and says how to open the thread" eval \
  '[ ! -e "$FAKE_LOG.respawn" ] && contains "now shows something else, so it was left alone" && [ "$(cx_record .codexFailover.reopen)" = false ] &&
   ! contains "continues"'
cx_teardown

# A sweep cut short after the new home's daemon took the thread: the next one records the move instead of making it again.
cx_setup cx-fail "{\"turn\": \"turn-9\", \"at\": 0, \"moved\": false, \"marked\": true, \"stage\": \"stopped\", \"paneStopped\": true, \"stoppedAt\": $(date +%s)}"
cx_sweep FAKE_ACCOUNTS_LOCATE="$cxnext"
check "a thread already open on another home's daemon is recorded there, with no second move" eval \
  '[ "$(cx_record .codexHome)" = "$cxnext" ] && [ ! -e "$FAKE_LOG.move" ] && ! grep -q -- --move-thread "$FAKE_LOG.accounts" 2>/dev/null &&
   [ "$(cx_record ".codexFailover | \"\\(.moved) \\(.reopen) \\(.continue)\"")" = "true true true" ]'
cx_teardown

prior='{"turn": "turn-9", "at": 0, "moved": false, "marked": true}'
cx_setup cx-fail "$prior"
cx_sweep FAKE_ACCOUNTS_START="$cxhome"
check "a retry while its home is still limited and the helper names no other leaves the pane alone and wakes no one" eval \
  '[ "$status" -eq 0 ] && [ ! -e "$FAKE_LOG.respawn" ] && [ ! -e "$FAKE_LOG.move" ] && ! contains "stays" && ! contains "continues" &&
   [ "$(tr "\n" " " <"$FAKE_LOG.accounts")" = "$cxhome --is-limited $cxhome --start-home " ]'
cx_sweep
cx_sweep
cx_sweep
check "and moves once the helper names another home again" eval '[ -s "$FAKE_LOG.move" ] && contains "continues on $cxnext"'
cx_teardown

cx_setup cx-fail "$prior"
cx_sweep FAKE_ACCOUNTS_LIMITED=1
check "a stranded worker whose own home's limit has reset continues there, without a move" eval \
  '[ ! -e "$FAKE_LOG.move" ] && [ ! -e "$FAKE_LOG.respawn" ] && contains "continues on $cxhome, whose usage limit has reset" &&
   grep -q "Check the current state before repeating" "$FAKE_LOG.direction" && [ "$(cx_record .codexFailover.resumed)" = true ]'
cx_teardown

cx_setup
cx_sweep
cx_sweep FAKE_STILL_LOADED=1
check "while the old daemon still holds the thread a sweep waits, quietly" eval \
  '[ ! -e "$FAKE_LOG.move" ] && [ "$(cx_record .codexFailover.stage)" = stopped ] && ! contains "stays"'
jq '.codexFailover.stoppedAt -= 200' "$CLAUDE_CONFIG_DIR/anderton/workers/cx-fail.json" >"$work/cx.tmp"
mv "$work/cx.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/cx-fail.json"
cx_sweep FAKE_STILL_LOADED=1
check "and one still held minutes later has another client: not moved, its pane reopened where it was" eval \
  '[ ! -e "$FAKE_LOG.move" ] && [ ! -e "$FAKE_LOG.accounts" ] && contains "another Codex client still has thread $cx_thread open" &&
   grep -q -- "-e CODEX_HOME=$cxhome codex resume $cx_thread" "$FAKE_LOG.respawns"'
cx_teardown

cx_setup
cx_sweep FAKE_SWEPT_THREAD=019a0000-0000-7000-8000-000000000000
check "a record whose thread changed since the sweep read it is not touched" eval \
  '[ ! -e "$FAKE_LOG.respawn" ] && [ ! -e "$FAKE_LOG.accounts" ] && [ "$(cx_record .codexFailover)" = null ]'
cx_teardown

cx_setup
tmux_pane %31 "019a0000-9999-7222-8333-44445..."
cx_sweep
cx_sweep
cx_sweep
check "a moved worker whose pane shows another conversation keeps that pane, and says how to open it" eval \
  '[ ! -e "$FAKE_LOG.respawn" ] && [ -s "$FAKE_LOG.move" ] && contains "Its pane did not show thread $cx_thread" &&
   contains "Open the thread with: CODEX_HOME=$cxnext codex resume $cx_thread"'
cx_teardown

cx_setup
cx_sweep
cx_sweep FAKE_ACCOUNTS_REFUSE=1
check "a worker no account may take stays where it is, its pane reopened on the old home, and the watch says why" eval \
  '[ ! -e "$FAKE_LOG.move" ] && grep -q -- "-e CODEX_HOME=$cxhome codex resume $cx_thread" "$FAKE_LOG.respawns" && [ ! -e "$FAKE_LOG.direction" ] &&
   contains "stays at the usage limit of $cxhome: accounts: no account other than $cxhome is confirmed to dispatch every hook"'
cx_teardown

cx_setup
cx_sweep ANDERTON_CODEX_ACCOUNTS="$work/missing-helper"
check "and so does one with no account helper installed" eval '[ ! -e "$FAKE_LOG.respawn" ] && contains "no Codex account helper is installed"'
cx_teardown

# A move whose new home's daemon does not start leaves the worker on its old home, with nothing to undo.
cxdown=$(cd "$(mktemp -d /tmp/anderton-cx.XXXXXX)" && pwd -P)
# A codex whose daemon never starts, so no real daemon is started for the test's home.
printf '#!/usr/bin/env bash\nexit 1\n' >"$work/bin/codex"
chmod +x "$work/bin/codex"
cx_setup
cx_sweep
cx_sweep FAKE_ACCOUNTS_HOME="$cxdown"
check "a move whose new home's daemon does not start keeps the worker on its old home, its pane back there" eval \
  '[ "$(cx_record .codexHome)" = "$cxhome" ] && [ ! -e "$FAKE_LOG.move" ] && [ "$(grep -c . "$FAKE_LOG.accounts")" -eq 1 ] &&
   grep -q -- "-e CODEX_HOME=$cxhome codex resume $cx_thread" "$FAKE_LOG.respawns" && contains "stays on $cxhome: $cxdown did not take its thread. Its Codex daemon did not start."'
cx_teardown
rm -rf "$cxdown" "$work/bin/codex"

cx_setup
cx_setup cx-fail2
cx_sweep
check "with two workers at their limit, one sweep takes a step for one of them only" eval \
  '[ "$(cx_record .codexFailover.stage)" = stopped ] && [ "$(cx_record .codexFailover cx-fail2)" = null ]'
cx_teardown
rm -rf "$cxhome" "$cxnext"

# tmux reads an argument ending in ";" as the end of its command, and expands formats in the start directory.
printf '{"claude": ["opus;"]}' > "$CLAUDE_CONFIG_DIR/anderton/models.json"
mkdir -p "$work/hash#{session_name}"
rm -f "$FAKE_LOG.windows-open"
run env TMUX=/tmp/fake-tmux,1,0 FAKE_TMUX_LIVE=1 FAKE_TMUX_WINDOW=@31 ANDERTON_WORKTREES="$work/hash#{session_name}" \
  "$scripts/spawn.sh" --effort low --model 'opus;' semi-worker <<'BRIEF'
Task.
BRIEF
check "spawn.sh starts a tmux worker whose arguments hold tmux syntax" [ "$status" -eq 0 ]
check "escaping a trailing semicolon" [ "$(grep -A1 -x -- --model "$FAKE_LOG.window" | tail -n 1)" = 'opus\;' ]
check "and the format character in its start directory" [ "$(grep -A1 -x -- -c "$FAKE_LOG.window" | tail -n 1)" = "$work/hash##{session_name}/wt-semi-worker" ]
check "while the worktree is made at the literal path" [ -d "$work/hash#{session_name}/wt-semi-worker" ]
run env FAKE_TMUX_KILL_ENDS=1 "$scripts/retire.sh" semi-worker
check "which retire.sh retires" [ "$status" -eq 0 ]
rm -f "$CLAUDE_CONFIG_DIR/anderton/models.json"

# agy workers start only in herdr, from the agy on PATH, and only while agy-hooks.sh check passes. Status, screen,
# directions and retirement go through the worker's herdr pane, while herdr shows agy there in its worktree.
agyhome="$work/agyhome"
mkdir -p "$agyhome/.gemini/config" "$agyhome/.gemini/antigravity-cli" "$work/agybin" "$work/agyguard/plugins/workflow-agents/hooks"
: > "$agyhome/.gemini/config/.migrated"
printf '{}' > "$agyhome/.gemini/hooks.json"
printf '{}' > "$agyhome/.gemini/antigravity-cli/hooks.json"
printf '{"plugins":{"example-plugin":{"enabled":false}},"exampleSetting":1}' > "$agyhome/.gemini/config/config.json"
# Without config.json agy enables no plugins, as with a config.json that saves only settings; an unreadable one counts.
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
plugins_state() { (HOME="$work/cfghome" && . "$scripts/session-lib.sh" && agy_config_state "$work/cfghome" | grep -F config/config.json); }
mkdir -p "$work/cfghome/.gemini/config"
no_config=$(plugins_state)
printf '{"exampleSetting":1}' > "$work/cfghome/.gemini/config/config.json"
check "a config.json that saves only settings is the same plugin state as none" [ "$(plugins_state)" = "$no_config" ]
printf '{"plugins":' > "$work/cfghome/.gemini/config/config.json"
check "and one that is not JSON is not" [ "$(plugins_state)" != "$no_config" ]
printf '#!/bin/sh\nexit 0\n' > "$work/agyguard/plugins/workflow-agents/hooks/agy-guard.sh"
printf 'export const WATCHDOG_SECONDS = 3630;\n' > "$work/agyguard/plugins/workflow-agents/hooks/agy-supervisor.ts"
# herdr runs agy by name, and agy-guard.sh runs bun: both only need to be on PATH here.
printf '#!/bin/sh\nexit 0\n' > "$work/agybin/agy"
cp "$work/agybin/agy" "$work/agybin/bun"
chmod +x "$work/agybin/agy" "$work/agybin/bun"
HOME="$agyhome" "$scripts/agy-hooks.sh" register --guard "$work/agyguard" >/dev/null
# agy's own saved settings, which an agy worker's session keeps.
printf '{"exampleSetting":true,"trustedWorkspaces":["%s"]}' "$agyhome" > "$agyhome/.gemini/antigravity-cli/settings.json"
# What agy shows once it is ready for a prompt.
cat > "$work/agy-ready-screen" <<'SCREEN'
      Antigravity CLI 1.0.0-example
     Gemini Example (Low)
> Auto mode: edits & safe commands auto-approved
? for shortcuts              auto · Gemini Example · low
SCREEN
agy_env=("${herdr_env[@]}" "HOME=$agyhome" "PATH=$work/agybin:$PATH" FAKE_HERDR_TAB=w9:t40 ANDERTON_AGY_READY_WAIT=6
  "FAKE_SCREEN=$work/agy-ready-screen")
(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/claim.sh" --project tabs >/dev/null)
hc_spawn hc-caller
jq -c '.spawnerSession = "gone-session"' "$CLAUDE_CONFIG_DIR/anderton/workers/hc-caller.json" >"$work/hc-caller.tmp"
mv "$work/hc-caller.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/hc-caller.json"
hc_report
hc_add '{"type":"user","isMeta":true,"origin":{"kind":"peer","from":"uds:/run/user/1000/cc-socks/'"$p_lead"'.sock","verifiedPeerPid":"'"$p_lead"'","name":"lead-session","body":"Take the logout fix too."},"message":{"role":"user","content":"Another Claude session sent a message:"}}'
hc_retire hc-caller
check "the session calling retire.sh is not taken for the worker's Anderton: only the record's session is" \
  eval '[ "$status" -eq 4 ] && contains "lead-session: Take the logout fix too."'
hc_retire hc-caller --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

hc_spawn hc-agy
jq -c '. + {provider: "agy"}' "$CLAUDE_CONFIG_DIR/anderton/workers/hc-agy.json" >"$work/hc-agy.tmp"
mv "$work/hc-agy.tmp" "$CLAUDE_CONFIG_DIR/anderton/workers/hc-agy.json"
hc_retire hc-agy
check "an agy worker, whose conversation nothing here reads, is held until a review is given" \
  eval '[ "$status" -eq 4 ] && contains "agy keeps no transcript" && contains "retire.sh hc-agy --reviewed-through" && [ -d "$work/wt-hc-agy" ]'
out=$(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/waiting.sh" --blocked)
check "and the Anderton holding the claim it reports to sees the hold in its watch" \
  contains "=== hc-agy (retire held: agy keeps no transcript these scripts read, so nothing shows what it was told since its last report. Read it, then retire.sh hc-agy --reviewed-through <the current time>)"
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/hc-agy.json" "$CLAUDE_CONFIG_DIR/anderton/workers/hc-agy.held"
git -C "$alpha" worktree remove --force "$work/wt-hc-agy"
# The agy ids below are on the allowlist only because this file names them; Claude and Codex keep the built-in lists.
printf '{"agy": ["default", "gemini-example", "gemini-example-unknown"]}' > "$CLAUDE_CONFIG_DIR/anderton/models.json"
agy_spawn() { # agy_spawn <env...> -- <spawn args...>: as the lead session, with a one-line brief
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  run env "${envs[@]}" "$scripts/spawn.sh" "$@" <<'BRIEF'
Tidy the example module.
BRIEF
}
agy_refused() { # agy_refused <description> <status> <text>
  check "$1" eval "[ \"\$status\" -eq $2 ] && contains \"$3\" && [ ! -e \"$work/wt-agy-refused\" ] &&
    [ ! -e \"$CLAUDE_CONFIG_DIR/anderton/workers/agy-refused.json\" ]"
}
agy_agent() { # agy_agent <agent> [status] [cwd] [file suffix] [session] [seq]: what herdr's agent get shows in pane w9:p5,
  # <seq> numbering its last ended turn and last status change
  jq -nc --arg kind "$1" --arg status "${2:-idle}" --arg cwd "${3:-$work/wt-agy-worker}" --arg session "${5:-agy-session-1}" --arg seq "${6:-}" \
    '{result: {agent: ({agent: $kind, agent_status: $status, pane_id: "w9:p5", cwd: $cwd, name: "agy-worker",
    agent_session: (if $session == "" then null else {agent: $kind, kind: "id", value: $session} end)}
    + if $seq == "" then {} else {completion_seq: ($seq | tonumber), state_change_seq: ($seq | tonumber)} end)}}' |
    sed "s|^|$work/herdr.sock |" > "$FAKE_LOG.agent-get.w9:p5${4:-}"
}
agy_pane() { echo "$work/herdr.sock w9:p5 agy" >> "$FAKE_LOG.herdr-panes"; }
agy_retire() { run env HOME="$agyhome" "$scripts/retire.sh" "$1" --reviewed-through "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; }
agy_record="$CLAUDE_CONFIG_DIR/anderton/workers/agy-worker.json"

agy_spawn "${tmux_env[@]}" "HOME=$agyhome" "PATH=$work/agybin:$PATH" -- --provider agy --model default --effort high agy-refused
agy_refused "an agy worker outside herdr is refused" 2 "only inside herdr"
# This machine's own agy, if it has one, is left off PATH too.
no_agy_path=""
while IFS= read -r entry; do
  [ -n "$entry" ] && [ ! -x "$entry/agy" ] && no_agy_path="$no_agy_path${no_agy_path:+:}$entry"
done <<EOF
$(printf '%s\n' "$PATH" | tr ':' '\n')
EOF
agy_spawn "${herdr_env[@]}" "HOME=$agyhome" "PATH=$no_agy_path" -- --provider agy --model default --effort high agy-refused
agy_refused "an agy worker is refused when no agy is on PATH" 1 "needs the agy CLI on PATH"
chmod u+w "$agyhome/.gemini/config/hooks.json"
agy_spawn "${agy_env[@]}" -- --provider agy --model gemini-unlisted --effort high agy-refused
agy_refused "an agy model off the allowlist is refused before agy is checked or started" 2 "is not on the allowlist for agy workers (default, gemini-example, gemini-example-unknown)"
agy_spawn "${agy_env[@]}" -- --provider agy --model default --effort high agy-refused
agy_refused "an agy worker is refused while its guard registration is writable" 1 "agy would run unguarded"
HOME="$agyhome" "$scripts/agy-hooks.sh" register --guard "$work/agyguard" >/dev/null
mkdir -p "$alpha/.agent"
jq -nc '{"agent-anderton-agy-guard": {enabled: false}}' > "$alpha/.agent/hooks.json"
git -C "$alpha" add .agent/hooks.json
git -C "$alpha" -c user.name=t -c user.email=t@example.invalid commit -q -m "example workspace hooks"
agy_spawn "${agy_env[@]}" -- --provider agy --model default --effort high --base HEAD agy-refused
agy_refused "an agy worker is refused in a worktree whose workspace hooks would switch the guard off" 1 "could override"
git -C "$alpha" rm -q -r .agent
git -C "$alpha" -c user.name=t -c user.email=t@example.invalid commit -q -m "drop example workspace hooks"

# agy opens on its terms screen after an update, and herdr still reports it ready: the brief must not go into it.
cat > "$work/agy-terms-screen" <<'SCREEN'
Terms of Service & Data Use

  > [x] Yes, I agree to help improve Antigravity CLI by allowing
      Google to collect and use my Interactions data,
    [Previous]      [Done]
SCREEN
rm -f "$FAKE_LOG.prompt"
: > "$FAKE_LOG.closed"
# agy draws it a moment after herdr reports it ready.
rm -f "$work/agy-terms-late"
(sleep 1 && cp "$work/agy-terms-screen" "$work/agy-terms-late") &
agy_spawn "${agy_env[@]}" "FAKE_SCREEN=$work/agy-terms-late" -- --provider agy --model default --effort high --base HEAD agy-refused
wait "$!" 2>/dev/null || true
agy_refused "an agy worker whose agy waits at its terms screen is refused, its tab closed" 1 \
  "agy is waiting for its terms screen: run agy once yourself and complete it"
check "with no brief typed into the screen" eval '[ ! -e "$FAKE_LOG.prompt" ] && grep -qx w9:t40 "$FAKE_LOG.closed"'
# A model agy does not know: it runs another one, and says so only on its screen.
cat "$work/agy-ready-screen" > "$work/agy-unknown-model-screen"
cat >> "$work/agy-unknown-model-screen" <<'SCREEN'
⚠ Warning
  ⎿  model gemini-example-unknown is not recognized as
     a known model or custom model in settings. Using
     "Gemini Example (High)" instead.
SCREEN
rm -f "$FAKE_LOG.prompt"
: > "$FAKE_LOG.closed"
# It draws the warning a moment after its prompt.
cp "$work/agy-ready-screen" "$work/agy-unknown-model-late"
(sleep 0.5 && cp "$work/agy-unknown-model-screen" "$work/agy-unknown-model-late") &
agy_spawn "${agy_env[@]}" "FAKE_SCREEN=$work/agy-unknown-model-late" -- --provider agy --effort high --model gemini-example-unknown --base HEAD agy-refused
wait "$!" 2>/dev/null || true
agy_refused "an agy worker whose model agy does not know is refused" 1 "agy does not know the model gemini-example-unknown"
check "with no brief sent to the other model" eval '[ ! -e "$FAKE_LOG.prompt" ] && grep -qx w9:t40 "$FAKE_LOG.closed"'
# Nor into any other screen: without its prompt, agy gets no brief once the wait is over.
printf 'Something agy has not shown before\n  > Continue\n' > "$work/agy-other-screen"
: > "$FAKE_LOG.closed"
agy_spawn "${agy_env[@]}" "FAKE_SCREEN=$work/agy-other-screen" -- --provider agy --model default --effort high --base HEAD agy-refused
agy_refused "an agy worker whose agy never shows its prompt is refused when the wait ends" 1 "agy did not show its prompt"
check "with no brief typed into that screen either" eval '[ ! -e "$FAKE_LOG.prompt" ] && grep -qx w9:t40 "$FAKE_LOG.closed"'

rm -f "$FAKE_LOG.prompt" "$FAKE_LOG.agent-get.w9:p5"
agy_agent agy
# agy shows its prompt a moment after herdr reports it ready.
rm -f "$work/agy-ready-late"
(sleep 1 && cp "$work/agy-ready-screen" "$work/agy-ready-late") &
agy_spawn "${agy_env[@]}" "FAKE_SCREEN=$work/agy-ready-late" -- --provider agy --effort xhigh --model gemini-example --base HEAD agy-worker
wait "$!" 2>/dev/null || true
check "spawn.sh starts an agy worker in herdr, its brief sent once agy shows its prompt" eval '[ "$status" -eq 0 ] && [ -e "$FAKE_LOG.prompt" ]'
check "running herdr's agy kind, the agy on PATH, in that tab's pane without prompts, with the model, which names its effort, with agy's saved settings plus that worktree's trust" \
  [ "$(tr '\n' ' ' < "$FAKE_LOG.start")" = "agent start agy-worker --kind agy --pane w9:p5 --timeout 120000 -- --dangerously-skip-permissions --model gemini-example --settings {\"exampleSetting\":true,\"trustedWorkspaces\":[\"$agyhome\",\"$work/wt-agy-worker\"]} " ]
check "given the brief, with milestones in its replies" eval 'grep -qF "Tidy the example module." "$FAKE_LOG.prompt" &&
  grep -qF "Put each milestone in your final reply" "$FAKE_LOG.prompt"'
check "recording it as an agy worker in that pane, bound to the session herdr reports" \
  [ "$(jq -r '"\(.provider) \(.pane) \(.agyInstance)"' "$agy_record")" = "agy w9:p5 agy-session-1" ]
check "with its model, and no effort, since the id names the one agy runs" [ "$(jq -c '[.model, .effort]' "$agy_record")" = '["gemini-example",null]' ]
check "which the start message says" contains "on model gemini-example with the effort its id names"
out=$(cd "$alpha" && env CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/waiting.sh" --workers)
check "and waiting.sh --workers says the id names it" contains "$agy_record	agy, model gemini-example, effort named by the model id"
check "with what agy loads hooks from, as it started" grep -qF "$work/wt-agy-worker/.agent/hooks.json	absent" "${agy_record%.json}.agy-config"
# The same worker as a Codex record, so the sweep's own selection is what keeps the agy one out.
jq -c '.name = "cx-control" | .provider = "codex"' "$agy_record" > "$CLAUDE_CONFIG_DIR/anderton/workers/cx-control.json"
run "$scripts/waiting.sh" --codex-workers
check "the Codex worker sweep reads its own workers but not the agy worker" eval '[ "$status" -eq 0 ] &&
  contains "cx-control.json" && ! contains "agy-worker"'
rm "$CLAUDE_CONFIG_DIR/anderton/workers/cx-control.json"

agy_pane
run env HOME="$agyhome" "$scripts/worker.sh" status agy-worker
check "worker.sh status reads the agy worker's pane" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -r "[.worker, .status] | join(\" \")" <<<"$out")" = "running idle" ]'
echo "RESULT: example finished" > "$work/agy-screen"
run env HOME="$agyhome" FAKE_SCREEN="$work/agy-screen" "$scripts/worker.sh" output agy-worker
check "worker.sh output reads its screen, labelled as one" eval '[ "$status" -eq 0 ] && contains "Screen read of herdr pane w9:p5" &&
  contains "RESULT: example finished"'
rm -f "$FAKE_LOG.prompt" "$FAKE_LOG.prompt-target"
run env HOME="$agyhome" "$scripts/worker.sh" message agy-worker "Rebase on main."
check "worker.sh message prompts its pane" eval '[ "$status" -eq 0 ] && [ "$(cat "$FAKE_LOG.prompt-target")" = w9:p5 ] &&
  [ "$(cat "$FAKE_LOG.prompt")" = "Rebase on main." ]'
rm -f "$FAKE_LOG.prompt"
agy_agent claude
run env HOME="$agyhome" "$scripts/worker.sh" message agy-worker "Rebase on main."
check "worker.sh message sends nothing while the pane shows another agent" eval '[ "$status" -eq 1 ] && [ ! -e "$FAKE_LOG.prompt" ]'
agy_agent agy idle "$work/wt-agy-worker" "" agy-session-2
run env HOME="$agyhome" "$scripts/worker.sh" message agy-worker "Rebase on main."
check "nor while it shows another agy session" eval '[ "$status" -eq 1 ] && [ ! -e "$FAKE_LOG.prompt" ]'

# Its agy session running on with its worktree removed is the worker; anything else has left, and status says how.
agy_left() { run env HOME="$agyhome" "$scripts/worker.sh" status agy-worker; jq -r '[.worker, .left // "-"] | join(" ")' <<<"$out"; }
agy_agent agy idle "$work/wt-agy-worker (deleted)"
check "a worker whose worktree was removed under it still runs" [ "$(agy_left)" = "running -" ]
rm -f "$FAKE_LOG.prompt"
run env HOME="$agyhome" "$scripts/worker.sh" message agy-worker "Push the branch."
check "and takes directions" eval '[ "$status" -eq 0 ] && [ "$(cat "$FAKE_LOG.prompt")" = "Push the branch." ]'
agy_agent agy idle "$work/elsewhere-dir"
check "its session in another directory moved" [ "$(agy_left)" = "elsewhere moved" ]
agy_agent agy idle "" "" agy-session-2
check "another session in its pane replaced it" [ "$(agy_left)" = "elsewhere replaced" ]
rm -f "$FAKE_LOG.agent-get.w9:p5"
check "and an open pane with no agy means it exited" [ "$(agy_left)" = "elsewhere exited" ]

# A session herdr shows only later is bound once, and only for the process spawn.sh launched.
cp "$agy_record" "$work/agy-record.kept"
echo $$ > "$FAKE_LOG.agy-pid"
jq -c --argjson pid $$ --arg start "$(proc_start $$)" \
  'del(.agyInstance) + {agyLaunchPid: $pid, agyLaunchStart: $start, startedAt: (now - 3600 | todate)}' "$work/agy-record.kept" > "$agy_record"
mkdir -p "$work/agy-state"
agy_sweep() { # agy_sweep [env...]: the lead's sweep, as its watch runs it
  rm -rf "$work/agy-stage"
  mkdir "$work/agy-stage"
  run env HOME="$agyhome" FAKE_SCREEN=/dev/null ANDERTON_PROBE_STATE="$work/agy-state" ANDERTON_PROBE_STAGE="$work/agy-stage" "$@" "$scripts/worker.sh" sweep
}
agy_heard() { agy_sweep "$@"; cp "$work/agy-stage/"* "$work/agy-state/" 2>/dev/null || true; } # and delivered
agy_told() { [ "$(printf '%s\n' "$out" | grep "^agy worker")" = "${1:-}" ]; } # agy_told [line]: all it told of agy workers
agy_turn="agy worker agy-worker ended a turn; read it with worker.sh output agy-worker."
agy_agent agy working "" "" agy-session-9
echo "$p_lead" > "$FAKE_LOG.agy-pid"
agy_heard
check "a session of a process spawn.sh did not launch is not bound" [ "$(jq -r '.agyInstance // "-"' "$agy_record")" = - ]
check "nor is its pane the worker's" [ "$(agy_left)" = "elsewhere replaced" ]
echo $$ > "$FAKE_LOG.agy-pid"
agy_agent agy working
agy_heard
check "the launched process's session is, the first time it is seen" [ "$(jq -r '.agyInstance // "-"' "$agy_record")" = agy-session-1 ]
agy_agent agy working "" "" agy-session-2
check "and a different one after that is refused" [ "$(agy_left)" = "elsewhere replaced" ]

# The sweep tells each turn the worker ends once, as a pointer. The turns here are in the conversation agy logs.
agy_log="$agyhome/.gemini/antigravity-cli/brain/agy-session-1/.system_generated/logs/transcript_full.jsonl"
mkdir -p "$(dirname "$agy_log")"
agy_said() { # agy_said <step> <text> [more of the entry]
  local more=${3:-}
  [ -n "$more" ] || more='{}'
  jq -nc --argjson n "$1" --arg t "$2" '{step_index: $n, type: "PLANNER_RESPONSE", status: "DONE", created_at: "2026-01-01T00:00:00Z", content: $t} + '"$more" >> "$agy_log"
}
agy_said 1 "RESULT: not yet" '{tool_calls: [{name: "run_command"}]}'
agy_agent agy working
agy_heard
check "a working agy worker wakes no one" agy_told
agy_said 2 "RESULT: example PR opened"
agy_agent agy idle "" "" "" 11
agy_sweep
check "one that finished wakes its Anderton, with a pointer and none of what it said" agy_told "$agy_turn"
agy_heard
check "again if that could not be delivered" agy_told "$agy_turn"
agy_agent agy "done" "" "" "" 11
agy_heard
check "but once it has been, not twice, whatever herdr says of it" agy_told
agy_said 3 "QUESTION: which branch?"
agy_agent agy idle "" "" "" 12
agy_heard
check "a turn the watch never saw it working on wakes it once" agy_told "$agy_turn"
agy_heard
check "and no more" agy_told
agy_agent agy working "" "" "" 13
agy_heard
agy_agent agy idle "$work/wt-agy-worker (deleted)" "" "" 14
agy_heard ANDERTON_AGY_IDLE_WAIT=0
check "a turn that stopped with no final message is not told at first" agy_told
agy_heard ANDERTON_AGY_IDLE_WAIT=0
check "but is once it has stayed idle, its worktree removed or not" agy_told "$agy_turn"
agy_heard ANDERTON_AGY_IDLE_WAIT=0
check "once" agy_told
jq -nc '{step_index: 4, type: "GENERIC", status: "RUNNING", created_at: (now | todate), content: "Tool is running as a background task with task id: agy-session-1/task-4\nlog"}' >> "$agy_log"
agy_said 5 "Waiting for the example suite." '{created_at: (now | todate)}'
agy_agent agy "done" "" "" "" 15
agy_heard
check "one done while its own background task runs wakes no one" agy_told
jq -nc '{step_index: 6, type: "SYSTEM_MESSAGE", status: "DONE", created_at: (now | todate), content: "content=Task id \"agy-session-1/task-4\" finished with result:"}' >> "$agy_log"
agy_said 7 "RESULT: example suite green" '{created_at: (now | todate)}'
agy_heard
check "then once, when the task and the turn after it are finished" agy_told "$agy_turn"
agy_heard
check "and no more than once" agy_told
jq -nc '{step_index: 8, type: "GENERIC", status: "RUNNING", created_at: "2026-01-01T00:00:00Z", content: "Tool is running as a background task with task id: agy-session-1/task-8"}' >> "$agy_log"
agy_said 9 "RESULT: example server left running"
agy_heard
check "a task still running half an hour on holds nothing back" agy_told "$agy_turn"
mv "$agy_log" "$agy_log.kept"
agy_agent agy working "" "" "" 16
agy_heard
agy_agent agy idle "" "" "" 17
agy_heard
agy_heard
check "with no log to read, one idle for under two minutes wakes no one" agy_told
agy_agent agy working "" "" "" 18
agy_heard
check "nor does it once working again" agy_told
agy_agent agy idle "" "" "" 19
agy_heard
agy_heard ANDERTON_AGY_IDLE_WAIT=0
check "one idle past two minutes does" agy_told "$agy_turn"
agy_heard ANDERTON_AGY_IDLE_WAIT=0
agy_heard ANDERTON_AGY_IDLE_WAIT=0
check "once" agy_told
mv "$agy_log.kept" "$agy_log"
agy_heard
check "and not again once the log is back" agy_told
rm -f "$FAKE_LOG.agent-get.w9:p5"
agy_heard
check "a worker that exited is told at once" agy_told \
  "agy worker agy-worker exited: herdr pane w9:p5 is open, with no agy running in it. Read the last it said with worker.sh output agy-worker."
agy_heard
check "and once" agy_told
awk '$2 != "w9:p5"' "$FAKE_LOG.herdr-panes" > "$FAKE_LOG.herdr-panes.tmp" && mv "$FAKE_LOG.herdr-panes.tmp" "$FAKE_LOG.herdr-panes"
agy_heard
check "its pane closing later included" agy_told
agy_pane
run env HOME="$agyhome" "$scripts/worker.sh" output agy-worker
check "and worker.sh output reads its last message from agy's log" eval '[ "$status" -eq 0 ] && contains "RESULT: example server left running"'

# Each time it blocks on a person is a header of its own, which the watch tells once.
agy_header() { (cd "$alpha" && env HOME="$agyhome" CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/waiting.sh" --blocked) | grep "^=== agy-worker (agy, blocked"; }
agy_agent agy blocked "" "" "" 31
first=$(agy_header)
check "a worker waiting on a person points at worker.sh output" eval 'out=$first; contains "read it with worker.sh output agy-worker"'
check "a block that stands is the same header" [ "$(agy_header)" = "$first" ]
agy_agent agy blocked "" "" "" 33
check "and a later one another" [ "$(agy_header)" != "$first" ]
agy_heard
check "which the sweep leaves to it" agy_told

# A Claude Anderton whose only workers are agy's hears it through its own watch.
agy_agent agy
mkdir "$work/other-workers"
for r in "$CLAUDE_CONFIG_DIR"/anderton/workers/*.json; do [ "$r" = "$agy_record" ] || mv "$r" "$work/other-workers/"; done
set +e
out=$(cd "$alpha" && watch_in lead-1 "$alpha" | env HOME="$agyhome" ANDERTON_WATCH_TICK=1 ANDERTON_WATCH_RENEW=30 CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/watch.sh" 2>&1)
status=$?
set -e
check "the lead's watch wakes it with an agy worker's turn" eval '[ "$status" -eq 2 ] && agy_told "$agy_turn"'
for r in "$work/other-workers"/*.json; do [ ! -e "$r" ] || mv "$r" "$CLAUDE_CONFIG_DIR/anderton/workers/"; done
rm -f "$FAKE_LOG.agy-pid"
mv "$work/agy-record.kept" "$agy_record"

# What agy loads hooks from changes under a running worker: the lead's watch hears of it once, whatever it was.
agy_agent agy
agy_blocked() { out=$(cd "$alpha" && env HOME="$agyhome" CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/waiting.sh" --blocked); }
agy_blocked
check "an agy worker whose hook configuration is as it started is not listed" eval '! contains "=== agy-worker"'
chmod u+w "$agyhome/.gemini/config/hooks.json"
cp "$agyhome/.gemini/config/hooks.json" "$work/agy-hooks.saved"
printf '{}' > "$agyhome/.gemini/config/hooks.json"
agy_blocked
check "a changed global hooks.json is one header, naming the file" eval '
  [ "$(printf "%s\n" "$out" | grep -c "^=== agy-worker (agy hook or agent configuration changed")" -eq 1 ] &&
  contains "$agyhome/.gemini/config/hooks.json"'
first=$out
agy_blocked
check "the same header on the next pass, so the watch tells it once" [ "$(printf '%s\n' "$out" | grep "^=== agy-worker")" = "$(printf '%s\n' "$first" | grep "^=== agy-worker")" ]
cp "$work/agy-hooks.saved" "$agyhome/.gemini/config/hooks.json"
chmod 0444 "$agyhome/.gemini/config/hooks.json"
mkdir -p "$work/wt-agy-worker/_agent"
printf '{}' > "$work/wt-agy-worker/_agent/hooks.json"
agy_blocked
check "a hooks.json created in a workspace root of the worktree is one header, naming it" eval '
  [ "$(printf "%s\n" "$out" | grep -c "^=== agy-worker (agy hook or agent configuration changed")" -eq 1 ] &&
  contains "$work/wt-agy-worker/_agent/hooks.json"'
set +e
out=$(cd "$alpha" && watch_in lead-1 "$alpha" | env HOME="$agyhome" CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/watch.sh" 2>&1)
status=$?
set -e
check "the lead's watch wakes it with that header" eval '[ "$status" -eq 2 ] && contains "=== agy-worker (agy hook or agent configuration changed"'
(cd "$alpha" && watch_in lead-1 "$alpha" | env HOME="$agyhome" CLAUDE_PID="$p_lead" CLAUDE_CODE_SESSION_ID=lead-1 "$scripts/watch.sh" > "$work/agy-watch.out" 2>&1) &
agy_watch=$!
sleepers="$sleepers $agy_watch"
sleep 1
check "and its next watch does not tell it again" eval 'kill -0 "$agy_watch" 2>/dev/null && ! grep -qF "=== agy-worker" "$work/agy-watch.out"'
kill "$agy_watch" 2>/dev/null || true
wait "$agy_watch" 2>/dev/null || true
rm -rf "$work/wt-agy-worker/_agent"
printf '{"plugins":{"example-plugin":{"enabled":false}},"exampleSetting":2}' > "$agyhome/.gemini/config/config.json"
agy_blocked
check "agy settings saved beside its plugin enablement are not a change" eval '! contains "=== agy-worker"'
printf '{"plugins":{"example-plugin":{"enabled":true}},"exampleSetting":2}' > "$agyhome/.gemini/config/config.json"
agy_blocked
check "a plugin enabled in config.json is one header, naming the file" eval '
  [ "$(printf "%s\n" "$out" | grep -c "^=== agy-worker (agy hook or agent configuration changed")" -eq 1 ] &&
  contains "$agyhome/.gemini/config/config.json"'
printf '{"plugins":{"example-plugin":{"enabled":false}},"exampleSetting":1}' > "$agyhome/.gemini/config/config.json"

agy_agent agy working
agy_retire agy-worker
check "retire.sh keeps an agy worker herdr reports working" eval '[ "$status" -eq 1 ] && contains "not idle" && [ -d "$work/wt-agy-worker" ]'
agy_agent claude idle "$work/wt-agy-worker"
agy_retire agy-worker
check "and one whose pane shows something else, closing nothing" eval '[ "$status" -eq 1 ] && contains "does not show it as recorded" &&
  ! grep -qx "pane w9:p5" "$FAKE_LOG.closed" && [ -d "$work/wt-agy-worker" ]'
agy_agent agy
echo work > "$work/wt-agy-worker/example.txt"
agy_retire agy-worker
check "retire.sh closes an idle agy worker's pane, keeping a worktree with uncommitted work" eval '[ "$status" -eq 3 ] &&
  grep -qx "pane w9:p5" "$FAKE_LOG.closed" && contains "uncommitted changes" && [ -d "$work/wt-agy-worker" ]'
rm "$work/wt-agy-worker/example.txt"
agy_retire agy-worker
check "and retires it once that work is gone, with its record and what it saw agy load" eval '[ "$status" -eq 0 ] &&
  [ ! -e "$work/wt-agy-worker" ] && [ ! -e "$agy_record" ] && [ ! -e "${agy_record%.json}.agy-config" ]'

# A worker started in one of agy's own modes runs that mode instead, and prompts in its pane, which waiting.sh lists.
agy_agent agy blocked
agy_spawn "${agy_env[@]}" -- --provider agy --model default --effort high --mode plan --base HEAD agy-worker
check "spawn.sh passes --mode to agy instead of skipping its prompts" eval '[ "$status" -eq 0 ] &&
  [ "$(tr "\n" " " < "$FAKE_LOG.start")" = "agent start agy-worker --kind agy --pane w9:p5 --timeout 120000 -- --mode plan --effort high --settings {\"exampleSetting\":true,\"trustedWorkspaces\":[\"$agyhome\",\"$work/wt-agy-worker\"]} " ]'
agy_pane
agy_blocked
check "waiting.sh lists an agy worker herdr shows blocked" contains "=== agy-worker (agy, blocked on a person in herdr pane w9:p5"
rm -f "$FAKE_LOG.agent-get.w9:p5"
awk '$2 != "w9:p5"' "$FAKE_LOG.herdr-panes" > "$FAKE_LOG.herdr-panes.tmp" && mv "$FAKE_LOG.herdr-panes.tmp" "$FAKE_LOG.herdr-panes"
run env HOME="$agyhome" "$scripts/retire.sh" agy-worker
check "retire.sh holds an agy worker given no review, since nothing reads what it was told" \
  eval '[ "$status" -eq 4 ] && contains "agy keeps no transcript" && [ -d "$work/wt-agy-worker" ]'
agy_retire agy-worker
check "and retires one whose pane is gone once reviewed" eval '[ "$status" -eq 0 ] && [ ! -e "$work/wt-agy-worker" ] && [ ! -e "$agy_record" ]'

# A session keeps the versioned plugin folder it started with, so after an update its scripts hand over to the installed one.
cache="$CLAUDE_CONFIG_DIR/plugins/cache/example-market/agent-anderton"
for version in 1a 2b 3c; do
  mkdir -p "$cache/$version/skills/anderton/scripts"
  cp "$scripts"/*.sh "$scripts"/*.py "$cache/$version/skills/anderton/scripts/"
done
for script in owner.sh report-gate.sh; do
  printf '#!/usr/bin/env bash\nprintf "<%%s>" installed "$@" "$(cat)"\n' > "$cache/2b/skills/anderton/scripts/$script"
done
installed() { # installed <version>...: what Claude Code records as installed, beside another plugin
  printf '%s\n' "$work/elsewhere/other/9z" "${@/#/$cache/}" |
    jq -Rn '{version: 2, plugins: {"agent-anderton@example-market": [inputs | {scope: "user", installPath: .}]}}' \
      > "$CLAUDE_CONFIG_DIR/plugins/installed_plugins.json"
}
from_1a() { out=$(printf 'input' | "$cache/1a/skills/anderton/scripts/$1" "${@:2}" 2>&1) || true; }
installed 2b
from_1a owner.sh --root "/example dir" key
check "a script of an earlier version runs as the installed one, with its arguments and input" [ "$out" = "<installed><--root></example dir><key><input>" ]
from_1a report-gate.sh
check "but not a hook that has read its input by then" [ -z "$out" ]
installed 1a
from_1a owner.sh -h
check "a script of the installed version runs itself" contains "usage: owner.sh"
installed 2b 3c
from_1a owner.sh -h
check "and so does an earlier one while two other versions are installed" contains "usage: owner.sh"
installed 4d
from_1a owner.sh -h
check "or the installed one is not there" contains "usage: owner.sh"
installed 2b 4d
from_1a owner.sh -h
check "or one of two is not there" contains "usage: owner.sh"
installed 2b 4d/
from_1a owner.sh -h
check "also when its registered path ends in a slash" contains "usage: owner.sh"
mv "$cache/2b/skills/anderton/scripts/session-lib.sh" "$cache/2b/session-lib.sh"
installed 2b
from_1a owner.sh -h
check "or the installed one is incomplete" contains "usage: owner.sh"
mkdir "$cache/2b/skills/anderton/scripts/session-lib.sh"
from_1a owner.sh -h
check "or has a folder where a file belongs" contains "usage: owner.sh"
installed
out=$(bash -xc '. "$1"' "$cache/1a/skills/anderton/scripts/owner.sh" "$cache/1a/skills/anderton/scripts/session-lib.sh" 2>&1)
check "and looks at no path outside the cache when none is installed" eval '! contains " /skills/anderton/scripts"'

[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "all checks passed"
