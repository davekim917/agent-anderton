#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # check runs eval strings later, and test vars are read inside eval
# Cross-runtime PreToolUse command-guard, check-claim.sh, and codex-hooks.sh against throwaway homes.
# Runs under macOS's bash 3.2 as well as Linux: bash test/command-guard.test.sh
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd -P)"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-cmd-guard.XXXXXX")
work=$(cd "$work" && pwd -P)
bg_pids=""
cleanup() {
  local p
  for p in $bg_pids; do kill "$p" 2>/dev/null || true; done
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

export HOME="$work/home"
export CLAUDE_CONFIG_DIR="$work/claude"
export CODEX_HOME="$work/codex"
export ANDERTON_HANDOFF_DIR="$work/handoff"
export ANDERTON_CODEX_ACCOUNTS="$work/no-codex-accounts"
export FAKE="$work/fake"
mkdir -p "$HOME/.gemini/config" "$HOME/.gemini/antigravity-cli/presence" \
  "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/anderton" \
  "$CODEX_HOME" "$work/bin" "$FAKE" "$work/plainbin"
export PATH="$work/bin:$PATH"

# Fake claude, tmux, bun, and gh so nothing ever reaches host state or network.
printf '#!/bin/sh\ncase $1 in agents) echo "[]" ;; *) exit 2 ;; esac\n' > "$work/bin/claude"
printf '#!/bin/sh\nexit 1\n' > "$work/bin/tmux"
printf '#!/bin/sh\nexit 0\n' > "$work/bin/bun"
cat > "$work/bin/gh" <<'FAKEGH'
#!/usr/bin/env bash
if [ -f "$FAKE/gh-log-enabled" ]; then
  printf '%s\n' "$*" >> "$FAKE/gh-calls"
fi
if [ "${1:-}" = "repo" ] && [ "${2:-}" = "view" ] && [ -n "${3:-}" ]; then
  slug=$3
  if [ -f "$FAKE/gh-parents" ]; then
    while IFS=' ' read -r k v; do
      if [ "$k" = "$slug" ]; then
        if [ "$v" = "__FAIL__" ]; then
          exit 1
        fi
        printf '%s\n' "$v"
        exit 0
      fi
    done < "$FAKE/gh-parents"
  fi
  printf '\n'
  exit 0
fi
exit 1
FAKEGH
chmod +x "$work/bin/claude" "$work/bin/tmux" "$work/bin/bun" "$work/bin/gh"

# Fake herdr for agy process and pane verification (including resumed agy sessions).
cat > "$work/bin/herdr" <<'FAKEHERDR'
#!/usr/bin/env bash
case "$1 $2" in
  "agent get") cat "$FAKE/agent-get.$3" 2>/dev/null || { echo '{"error":{"code":"agent_not_found"}}' >&2; exit 1; } ;;
  "pane get")
    grep -qx "$3" "$FAKE/panes" 2>/dev/null || { echo '{"error":{"code":"pane_not_found"}}' >&2; exit 1; }
    printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "$3"
    ;;
  "pane process-info")
    pid=$(cat "$FAKE/pid.$4" 2>/dev/null) || { echo '{"error":{"code":"pane_not_found"}}' >&2; exit 1; }
    printf '{"result":{"process_info":{"foreground_process_group_id":%s,"foreground_processes":[{"name":"agy","pid":%s}]}}}\n' "$pid" "$pid"
    ;;
  *) exit 1 ;;
esac
FAKEHERDR
chmod +x "$work/bin/herdr"
: > "$FAKE/panes"

failures=0
check() { # check <description> <command...>
  local what=$1
  shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what"; failures=$((failures + 1)); fi
}
contains() {
  grep -qF -- "$1" <<EOF
$2
EOF
}

spawn_sleeper() {
  sleep 3600 >/dev/null 2>&1 &
  pid=$!
  bg_pids="$bg_pids $pid"
}
write_claude_session() { # write_claude_session <pid> <sid> <cwd> <name>
  local pstart
  pstart=$(bash -c '. "$1/session-lib.sh"; proc_start "$2"' _ "$scripts" "$1")
  jq -nc --argjson pid "$1" --argjson started "$(date +%s)000" --arg sid "$2" \
    --arg cwd "$3" --arg name "$4" --arg ps "$pstart" \
    '{pid: $pid, startedAt: $started, procStart: $ps, sessionId: $sid, cwd: $cwd, name: $name, kind: "interactive"}' \
    > "$CLAUDE_CONFIG_DIR/sessions/$1.json"
}

# Stand-in agy process (a copy of bash named agy) so agy_session_env walks up to comm=="agy".
cp "$(command -v bash)" "$work/plainbin/agy"
start_agy() { # start_agy <cwd> [conversation_id] -> sets agy_pid and agy_jobs
  local dir=$1 conv=${2:-}
  agy_jobs=$(mktemp -d "$work/agy-jobs.XXXXXX")
  mkfifo "$agy_jobs/fifo"
  (
    cd "$dir"
    exec "$work/plainbin/agy" -c 'if [ -n "$2" ]; then exec 7> "$HOME/.gemini/antigravity-cli/presence/$2.lock"; fi
      while read -r job < "$1/fifo"; do
        bash "$job" > "$job.out" 2> "$job.err" < "$job.in"; echo $? > "$job.st"; mv "$job.st" "$job.status"
      done' agy "$agy_jobs" "$conv"
  ) >/dev/null 2>&1 &
  agy_pid=$!
  bg_pids="$bg_pids $agy_pid"
  # Wait briefly until the subshell has exec'd into agy (comm == agy).
  local i
  for i in $(seq 1 40); do
    case $(ps -o comm= -p "$agy_pid" 2>/dev/null) in *agy*) break ;; esac
    sleep 0.05
  done
}
run_in_agy() { # run_in_agy <jobs> <stdin_text> <env_pairs...> -- <cmd...> -> sets out, err, status
  local jobs=$1 stdin_text=$2 job
  shift 2
  job=$(mktemp "$jobs/job.XXXXXX")
  {
    printf 'exec env'
    while [ "$1" != -- ]; do printf ' %q' "$1"; shift; done
    shift
    printf ' %q' "$@"
    printf '\n'
  } > "$job"
  printf '%s' "$stdin_text" > "$job.in"
  echo "$job" > "$jobs/fifo"
  while [ ! -e "$job.status" ]; do sleep 0.05; done
  out=$(cat "$job.out")
  err=$(cat "$job.err")
  status=$(cat "$job.status")
}
set_herdr_agy() { # set_herdr_agy <pane> <cwd> <pid> [conv]
  echo "$3" > "$FAKE/pid.$1"
  jq -nc --arg pane "$1" --arg cwd "$2" --arg conv "${4:-conv-$1}" \
    '{result: {agent: {agent: "agy", agent_status: "idle", pane_id: $pane, cwd: $cwd, agent_session: {value: $conv}}}}' \
    > "$FAKE/agent-get.$1"
  grep -qx "$1" "$FAKE/panes" || echo "$1" >> "$FAKE/panes"
}

# Create a primary git repo, a linked worktree, a separate unguarded git repo, and an unrelated directory.
repo="$work/acme-app"
other_repo="$work/other-app"
mkdir -p "$repo/scripts" "$other_repo" "$work/unrelated"
git init -q "$repo"
git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m "seed"
printf '#!/bin/sh\necho deployed\n' > "$repo/scripts/deploy.sh"
printf '#!/bin/sh\necho merged\n' > "$repo/scripts/my-tool.sh"
chmod +x "$repo/scripts/deploy.sh" "$repo/scripts/my-tool.sh"
git -C "$repo" add scripts/deploy.sh scripts/my-tool.sh
git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q -m "add scripts"
wt="$work/wt-feature"
git -C "$repo" worktree add -q -b feat/test "$wt"
git init -q "$other_repo"
git -C "$other_repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m "seed"

# Helper to compute claim file path matching session-lib.sh's holder_path.
claim_file_for() { # claim_file_for <root> [scope]
  local key=$1
  if [ -n "${2:-}" ]; then key=$(printf '%s\nscope=%s' "$1" "$2"); fi
  printf '%s/anderton/%s.json\n' "$CLAUDE_CONFIG_DIR" "$(printf '%s' "$key" | git hash-object --stdin)"
}

guards_file="$CLAUDE_CONFIG_DIR/anderton/guards.json"

run_guard() { # run_guard <runtime> <payload_json> [env VAR=val ...] -> sets out, err, status
  local rt=$1 payload=$2
  shift 2
  local o e
  o=$(mktemp "$work/out.XXXXXX")
  e=$(mktemp "$work/err.XXXXXX")
  set +e
  printf '%s' "$payload" | env "$@" "$scripts/command-guard.sh" --runtime "$rt" >"$o" 2>"$e"
  status=$?
  set -e
  out=$(cat "$o")
  err=$(cat "$e")
  rm -f "$o" "$e"
}

claude_payload() { # claude_payload <cmd> <cwd> [sid]
  jq -nc --arg cmd "$1" --arg cwd "$2" --arg sid "${3:-}" \
    '{hook_event_name: "PreToolUse", tool_name: "Bash", cwd: $cwd, tool_input: {command: $cmd}}
     + (if $sid != "" then {session_id: $sid} else {} end)'
}
codex_payload() { # codex_payload <cmd> <cwd> [sid] [tool_name]
  jq -nc --arg cmd "$1" --arg cwd "$2" --arg sid "${3:-}" --arg tn "${4:-exec_command}" \
    '{hook_event_name: "PreToolUse", tool_name: $tn, cwd: $cwd, tool_input: {cmd: $cmd}}
     + (if $sid != "" then {session_id: $sid} else {} end)'
}
agy_payload() { # agy_payload <cmd> <cwd> [conv]
  jq -nc --arg cmd "$1" --arg cwd "$2" --arg conv "${3:-}" \
    '{hookEventName: "PreToolUse", cwd: $cwd, toolCall: {name: "run_command", args: {CommandLine: $cmd}}}
     + (if $conv != "" then {conversationId: $conv} else {} end)'
}

# ====================================================================================================
# 1. Missing guards.json -> clean no-op across all 3 runtimes
# ====================================================================================================
rm -f "$guards_file"
run_guard claude "$(claude_payload "./scripts/deploy.sh" "$repo")"
check "missing guards.json: claude exits 0 with empty stdout and stderr" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'
run_guard codex "$(codex_payload "./scripts/deploy.sh" "$repo")"
check "missing guards.json: codex exits 0 with {}" eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ] && [ -z "$err" ]'
run_guard agy "$(agy_payload "./scripts/deploy.sh" "$repo")"
check "missing guards.json: agy exits 0 with {}" eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ] && [ -z "$err" ]'

# ====================================================================================================
# 2. Malformed JSON and invalid schema -> fail closed across all 3 runtimes naming config path
# ====================================================================================================
printf '{not valid json' > "$guards_file"
run_guard claude "$(claude_payload "ls" "$repo")"
check "malformed guards.json: claude denies (exit 2) naming guards.json" \
  eval '[ "$status" -eq 2 ] && [ -z "$out" ] && contains "$guards_file" "$err"'
run_guard codex "$(codex_payload "ls" "$repo")"
check "malformed guards.json: codex denies (exit 0 JSON) naming guards.json" \
  eval '[ "$status" -eq 0 ] && [ -z "$err" ] && [ "$(printf "%s" "$out" | jq -r ".hookSpecificOutput.permissionDecision")" = "deny" ] && contains "$guards_file" "$(printf "%s" "$out" | jq -r ".hookSpecificOutput.permissionDecisionReason")"'
run_guard agy "$(agy_payload "ls" "$repo")"
check "malformed guards.json: agy denies (exit 0 JSON) naming guards.json" \
  eval '[ "$status" -eq 0 ] && [ -z "$err" ] && [ "$(printf "%s" "$out" | jq -r ".decision")" = "deny" ] && contains "$guards_file" "$(printf "%s" "$out" | jq -r ".reason")"'

# Non-shell tool calls pass through untouched even when guards.json is malformed.
run_guard codex '{"hook_event_name":"PreToolUse","tool_name":"read_file","cwd":"/tmp","tool_input":{"path":"/tmp/a"}}'
check "malformed guards.json: codex non-shell tool passes through with {}" eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ]'
run_guard agy '{"hookEventName":"PreToolUse","cwd":"/tmp","toolCall":{"name":"read_file","args":{"Path":"/tmp/a"}}}'
check "malformed guards.json: agy non-shell tool passes through with {}" eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ]'

# Invalid schema variants (bad scope, empty commands, unknown key, broken symlink).
jq -nc --arg r "$repo" '{repos: {($r): {rules: [{name: "deploy", scope: "global", commands: ["scripts/deploy.sh"]}]}}}' > "$guards_file"
run_guard claude "$(claude_payload "ls" "$repo")"
check "invalid scope in guards.json fails closed" eval '[ "$status" -eq 2 ] && contains "invalid scope" "$err"'

jq -nc --arg r "$repo" '{repos: {($r): {rules: [{name: "deploy", commands: []}]}}}' > "$guards_file"
run_guard codex "$(codex_payload "ls" "$repo")"
check "empty commands list in guards.json fails closed" \
  eval '[ "$status" -eq 0 ] && [ "$(printf "%s" "$out" | jq -r ".hookSpecificOutput.permissionDecision")" = "deny" ]'

jq -nc --arg r "$repo" '{repos: {($r): {rulez: []}}}' > "$guards_file"
run_guard agy "$(agy_payload "ls" "$repo")"
check "unknown repo key in guards.json fails closed" \
  eval '[ "$status" -eq 0 ] && [ "$(printf "%s" "$out" | jq -r ".decision")" = "deny" ]'

rm -f "$guards_file"
ln -s "$work/does-not-exist.json" "$guards_file"
run_guard claude "$(claude_payload "ls" "$repo")"
check "dangling symlink guards.json fails closed" eval '[ "$status" -eq 2 ] && contains "$guards_file" "$err"'
rm -f "$guards_file"

# ====================================================================================================
# 3. Write valid guards.json with repository-scoped and any-scoped rules + remotes
# ====================================================================================================
jq -nc --arg r "$repo" '{
  repos: {
    ($r): {
      remotes: ["acme/app"],
      rules: [
        {name: "deploy", scope: "repository", commands: ["scripts/deploy.sh"]},
        {name: "merge", scope: "repository", commands: ["gh pr merge", "my-tool.sh merge", "git push"]},
        {name: "release-prep", scope: "any", commands: ["release-prep.sh cut"]}
      ]
    }
  }
}' > "$guards_file"

# Create Claude repository Anderton, project Anderton, and unclaimed/worker sessions.
spawn_sleeper; p_repo=$pid; write_claude_session "$p_repo" "claude-repo-1" "$repo" "repo-lead"
spawn_sleeper; p_proj=$pid; write_claude_session "$p_proj" "claude-proj-1" "$repo" "proj-lead"
spawn_sleeper; p_worker=$pid; write_claude_session "$p_worker" "claude-worker-1" "$wt" "worker-1"

(cd "$repo" && env CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1" "$scripts/claim.sh" >/dev/null)
(cd "$repo" && env CLAUDE_PID="$p_proj" CLAUDE_CODE_SESSION_ID="claude-proj-1" "$scripts/claim.sh" --project billing >/dev/null)

# --- check-claim.sh direct checks (Claude) ---
set +e
out=$(env CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1" "$scripts/check-claim.sh" --scope repository --root "$repo" 2>&1); status=$?
set -e
check "check-claim.sh: repository Anderton matches --scope repository" [ "$status" -eq 0 ]

set +e
out=$(env CLAUDE_PID="$p_proj" CLAUDE_CODE_SESSION_ID="claude-proj-1" "$scripts/check-claim.sh" --scope repository --root "$repo" 2>&1); status=$?
set -e
check "check-claim.sh: project Anderton fails --scope repository, naming repo holder" \
  eval '[ "$status" -eq 1 ] && contains "repo-lead" "$out"'

set +e
out=$(env CLAUDE_PID="$p_proj" CLAUDE_CODE_SESSION_ID="claude-proj-1" "$scripts/check-claim.sh" --scope any --root "$repo" 2>&1); status=$?
set -e
check "check-claim.sh: project Anderton matches --scope any" [ "$status" -eq 0 ]

set +e
out=$(env CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1" "$scripts/check-claim.sh" --scope any --root "$repo" 2>&1); status=$?
set -e
check "check-claim.sh: repository Anderton matches --scope any" [ "$status" -eq 0 ]

set +e
out=$(env CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1" "$scripts/check-claim.sh" --scope any --root "$repo" 2>&1); status=$?
set -e
check "check-claim.sh: worker fails --scope any, naming holders" \
  eval '[ "$status" -eq 1 ] && contains "repo-lead" "$out" && contains "billing" "$out"'

# --- Anti-spoofing hint checks ---
set +e
out=$(env CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1" \
  "$scripts/check-claim.sh" --scope repository --root "$repo" --claude-session "claude-repo-1" 2>&1); status=$?
set -e
check "anti-spoof: Claude worker cannot spoof repo Anderton via --claude-session" [ "$status" -eq 1 ]

set +e
out=$("$scripts/check-claim.sh" --scope repository --root "$repo" --claude-session "claude-repo-1" 2>&1); status=$?
set -e
check "anti-spoof: plain shell without Claude env or ancestor cannot spoof via --claude-session" [ "$status" -eq 1 ]

# --- Runtime protocol & scope enforcement (Claude) ---
run_guard claude "$(claude_payload "./scripts/deploy.sh" "$repo" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "claude repo Anderton allowed on repository-scoped deploy" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

run_guard claude "$(claude_payload "./scripts/deploy.sh" "$repo" "claude-proj-1")" \
  CLAUDE_PID="$p_proj" CLAUDE_CODE_SESSION_ID="claude-proj-1"
check "claude project Anderton denied on repository-scoped deploy (exit 2)" \
  eval '[ "$status" -eq 2 ] && [ -z "$out" ] && contains "deploy" "$err" && contains "repo-lead" "$err"'

run_guard claude "$(claude_payload "release-prep.sh cut" "$repo" "claude-proj-1")" \
  CLAUDE_PID="$p_proj" CLAUDE_CODE_SESSION_ID="claude-proj-1"
check "claude project Anderton allowed on any-scoped rule" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

run_guard claude "$(claude_payload "release-prep.sh cut" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "claude worker denied on any-scoped rule" eval '[ "$status" -eq 2 ] && contains "release-prep" "$err"'

run_guard claude "$(claude_payload "./scripts/deploy.sh" "$repo")"
check "unclaimed claude session denied on repository-scoped deploy" eval '[ "$status" -eq 2 ] && contains "repo-lead" "$err"'

# ====================================================================================================
# 4. Linked git worktree resolution & remotes slug matching & shell wrappers & quoted no-false-positives
# ====================================================================================================
run_guard claude "$(claude_payload "./scripts/deploy.sh" "$wt" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "linked worktree: worker denied on ./scripts/deploy.sh" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "./scripts/deploy.sh" "$wt" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "linked worktree: repo Anderton allowed on ./scripts/deploy.sh" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "$wt/scripts/deploy.sh" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "linked worktree: absolute worktree script path from unrelated cwd denied for worker" [ "$status" -eq 2 ]

# Remotes slug matching from unrelated cwd.
for cmd in \
  "gh pr merge 42 --repo acme/app" \
  "gh pr merge 42 --repo ACME/APP" \
  "gh -R acme/app pr merge 42" \
  "REPO=acme/app my-tool.sh merge --head abc" \
  "export REPO=acme/app && my-tool.sh merge" \
  "GH_REPO=acme/app gh pr merge 42"
do
  run_guard claude "$(claude_payload "$cmd" "$work/unrelated" "claude-worker-1")" \
    CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
  check "remotes match from unrelated cwd denies worker: $cmd" [ "$status" -eq 2 ]
done

run_guard claude "$(claude_payload "gh pr merge 42 --repo acme/app" "$work/unrelated" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "remotes match from unrelated cwd allows repo Anderton" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "gh pr merge 42 --repo acme/other-repo" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "explicit unguarded --repo from inside guarded repo is not falsely blocked" [ "$status" -eq 0 ]

# Remote precedence (-R/--repo overrides GH_REPO/REPO) and unset GH_REPO/REPO tracking.
run_guard claude "$(claude_payload "GH_REPO=acme/app gh pr merge 42 -R acme/other-repo" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "explicit -R overrides GH_REPO to unguarded repo and passes" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "GH_REPO=acme/other-repo gh pr merge 42 -R acme/app" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "explicit -R overrides GH_REPO to guarded repo and blocks worker" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "export GH_REPO=acme/app && unset GH_REPO && gh pr merge 42" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "unset GH_REPO clears earlier export and passes in unrelated cwd" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "unset REPO && my-tool.sh merge" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1" REPO="acme/app"
check "unset REPO clears inherited env REPO and passes in unrelated cwd" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "env -u GH_REPO gh pr merge 42" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1" GH_REPO="acme/app"
check "env -u GH_REPO clears inherited env GH_REPO and passes in unrelated cwd" [ "$status" -eq 0 ]

# env -i / env -u only affect their own command, never subsequent commands in the shell.
run_guard claude "$(claude_payload "env -i echo hi; gh pr merge 42" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1" GH_REPO="acme/app"
check "env -i echo hi does not clear GH_REPO for subsequent gh pr merge" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "export GH_REPO=acme/app; env -i; gh pr merge 42" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "standalone env -i does not clear exported GH_REPO for subsequent gh pr merge" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "export GH_REPO=acme/app; env -u GH_REPO; gh pr merge 42" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "standalone env -u GH_REPO does not clear exported GH_REPO for subsequent gh pr merge" [ "$status" -eq 2 ]

# git -C targets only the final resolved directory (not intermediate -C paths or original cwd).
# git --work-tree does NOT change repository identity.
run_guard claude "$(claude_payload "git --work-tree=/tmp push origin main" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "git --work-tree=/tmp inside guarded repo still matches guarded repo and blocks worker" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "git --work-tree /tmp push origin main" "$repo" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "git --work-tree /tmp inside guarded repo allows repo Anderton" [ "$status" -eq 0 ]
run_guard claude "$(claude_payload "git -C '$other_repo' push origin main" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "git -C to unguarded repo from guarded repo passes" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "git -C '$repo' -C '$other_repo' push origin main" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "chained git -C ending in unguarded repo ignores intermediate guarded -C and passes" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "git -C '$repo' push origin main" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "git -C to guarded repo from unrelated cwd blocks worker" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "git -C '$repo' push origin main" "$work/unrelated" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "git -C to guarded repo from unrelated cwd allows repo Anderton" [ "$status" -eq 0 ]

# Pipeline isolation: cd/export inside a pipeline subshell must not leak to subsequent commands.
run_guard claude "$(claude_payload "cd '$other_repo' | cat; ./scripts/deploy.sh" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "pipeline cd to other dir does not hide subsequent guarded deploy in guarded cwd" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "cd '$repo' | cat; ./scripts/deploy.sh" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "pipeline cd to guarded repo does not leak to subsequent command in unrelated cwd" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "export REPO=acme/app | cat; my-tool.sh merge" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "pipeline export REPO does not leak to subsequent command in unrelated cwd" [ "$status" -eq 0 ]

IFS= read -r -d '' pipe_newline_cmd <<PNEW || true
echo hi |
cd '$other_repo'; ./scripts/deploy.sh
PNEW
run_guard claude "$(claude_payload "$pipe_newline_cmd" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "cd after pipe+newline does not hide subsequent guarded deploy in guarded cwd" [ "$status" -eq 2 ]

IFS= read -r -d '' pipe_newline_first <<PNEW2 || true
cd '$other_repo' |
cat; ./scripts/deploy.sh
PNEW2
run_guard claude "$(claude_payload "$pipe_newline_first" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "cd before pipe+newline does not hide subsequent guarded deploy in guarded cwd" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "{ cd '$other_repo'; } | cat; ./scripts/deploy.sh" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "brace-grouped pipeline cd does not hide subsequent guarded deploy in guarded cwd" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "{ cd '$repo'; } | cat; ./scripts/deploy.sh" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "brace-grouped pipeline cd to guarded repo does not leak to subsequent command in unrelated cwd" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "echo hi | { cd '$repo'; ./scripts/deploy.sh; }" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "right-hand brace-grouped pipeline stage applies cd to inner guarded deploy and blocks worker" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "echo hi | { cd '$repo'; echo ok; }; ./scripts/deploy.sh" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "right-hand brace-grouped pipeline cd does not leak past closing brace" [ "$status" -eq 0 ]

# Shell wrappers & cd tracking caught.
for cmd in \
  "bash scripts/deploy.sh" \
  "sh -e scripts/deploy.sh" \
  ". scripts/deploy.sh" \
  "source scripts/deploy.sh" \
  "$repo/scripts/deploy.sh" \
  "bash -c './scripts/deploy.sh'" \
  "bash -c \"bash -c './scripts/deploy.sh'\"" \
  "sudo ./scripts/deploy.sh" \
  "env FOO=1 ./scripts/deploy.sh" \
  "command ./scripts/deploy.sh" \
  "scripts/my-tool.sh merge --head abc" \
  "gh pr merge --squash"
do
  run_guard claude "$(claude_payload "$cmd" "$repo" "claude-worker-1")" \
    CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
  check "wrapper/pattern caught: $cmd" [ "$status" -eq 2 ]
done

for cmd in \
  "cd '$repo' && ./scripts/deploy.sh" \
  "(cd '$repo' && bash scripts/deploy.sh)" \
  "env -C '$repo' ./scripts/deploy.sh"
do
  run_guard claude "$(claude_payload "$cmd" "$work/unrelated" "claude-worker-1")" \
    CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
  check "cd/chdir tracking from unrelated cwd caught: $cmd" [ "$status" -eq 2 ]
done

# Harmless quoted text, quoted/escaped punctuation, and non-matching subcommands pass untouched.
for cmd in \
  'echo "scripts/deploy.sh"' \
  'git commit -m "fix gh pr merge"' \
  'rg "scripts/deploy.sh" README.md' \
  'gh pr comment 123 --body merge' \
  'gh pr view 123' \
  'gh issue create --title pr --body merge' \
  'command -v scripts/deploy.sh' \
  'printf "%s" ";" gh pr merge' \
  'echo \; ./scripts/deploy.sh' \
  'echo "a | ./scripts/deploy.sh"'
do
  run_guard claude "$(claude_payload "$cmd" "$repo" "claude-worker-1")" \
    CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
  check "harmless command passes untouched: $(printf '%s' "$cmd" | head -n 1)" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'
done

# Actual multiline heredocs: mentions inside heredoc pass, command after apostrophe heredoc is caught.
IFS= read -r -d '' heredoc_harmless <<'HDOC' || true
cat <<'EOF'
scripts/deploy.sh
gh pr merge
EOF
HDOC
run_guard claude "$(claude_payload "$heredoc_harmless" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "multiline heredoc mentioning deploy/merge passes untouched" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

IFS= read -r -d '' heredoc_followed_by_deploy <<'HDOC' || true
cat <<'EOF'
don't break parsing
EOF
./scripts/deploy.sh
HDOC
run_guard claude "$(claude_payload "$heredoc_followed_by_deploy" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "deploy after multiline heredoc with apostrophe is caught" [ "$status" -eq 2 ]

IFS= read -r -d '' heredoc_numeric_delim <<'HDOC' || true
cat <<123
./scripts/deploy.sh
gh pr merge 42
123
HDOC
run_guard claude "$(claude_payload "$heredoc_numeric_delim" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "multiline heredoc with unquoted numeric delimiter <<123 passes untouched" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

IFS= read -r -d '' heredoc_after_comment_apostrophe <<'CDOC' || true
# Don't execute this example
cat <<EOF
./scripts/deploy.sh
EOF
CDOC
run_guard claude "$(claude_payload "$heredoc_after_comment_apostrophe" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "apostrophe in shell comment before heredoc does not trigger false denial" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

run_guard claude "$(claude_payload "echo foo#bar 'hi' && ./scripts/deploy.sh" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "mid-word # in foo#bar is not treated as a comment and subsequent deploy is caught" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload 'echo ${#var} && ./scripts/deploy.sh' "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "mid-word # in \${#var} is not treated as a comment and subsequent deploy is caught" [ "$status" -eq 2 ]

# Escaped-newline word continuity before # and <<EOF, and continued pipeline line before heredoc body.
IFS= read -r -d '' heredoc_escaped_nl_hash <<'ENDOC' || true
printf '%s' foo\
#bar <<EOF
./scripts/deploy.sh
EOF
ENDOC
run_guard claude "$(claude_payload "$heredoc_escaped_nl_hash" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "escaped-newline word continuity foo\\<nl>#bar <<EOF keeps heredoc intact and passes" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

IFS= read -r -d '' heredoc_continued_line <<'CLDOC' || true
cat <<EOF \
 | grep foo
./scripts/deploy.sh
EOF
CLDOC
run_guard claude "$(claude_payload "$heredoc_continued_line" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "heredoc body starting after continued line (cat <<EOF \\<nl> | grep foo) passes untouched" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

# Arithmetic closing parens followed by #tag and ANSI-C $'...' stays one word then decodes $'...'.
arith_ansi_tokens=$(python3 -B -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("command_guard", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
inv = mod.collect_invocations("echo $((1))#tag $\x27hello\x27", "/tmp")
assert inv and inv[0][0] == ["echo", "$((1))#tag", "hello"], f"unexpected tokens: {inv!r}"
print("ok")
' "$scripts/command_guard.py" 2>&1)
check "echo \$((1))#tag \$'hello' keeps #tag in word and decodes ANSI-C token to hello" [ "$arith_ansi_tokens" = "ok" ]

run_guard claude "$(claude_payload "echo \$((1))#tag \$'it\\'s' && ./scripts/deploy.sh" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "guarded deploy following echo \$((1))#tag \$'it\\'s' is caught" [ "$status" -eq 2 ]

# Unclosed-quote recovery must keep already-consumed and subsequent heredocs intact.
IFS= read -r -d '' heredoc_then_nested_quote <<'UQ1' || true
cat <<EOF
./scripts/deploy.sh
EOF
echo "$(echo "it's")"
UQ1
run_guard claude "$(claude_payload "$heredoc_then_nested_quote" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "unclosed quote after heredoc does not re-expose heredoc body" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

IFS= read -r -d '' heredoc_nested_quote_then_deploy <<'UQ2' || true
cat <<EOF
./scripts/deploy.sh
EOF
echo "$(echo "it's")"
./scripts/deploy.sh
UQ2
run_guard claude "$(claude_payload "$heredoc_nested_quote_then_deploy" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "guarded deploy after heredoc + unclosed-quote line is still caught" [ "$status" -eq 2 ]

IFS= read -r -d '' nested_quote_then_heredoc <<'UQ3' || true
echo "$(echo "it's")"
cat <<EOF
./scripts/deploy.sh
EOF
UQ3
run_guard claude "$(claude_payload "$nested_quote_then_heredoc" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "heredoc after unclosed-quote line is still stripped and passes" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

IFS= read -r -d '' same_line_heredoc_and_nested_quote <<'UQ4' || true
cat <<EOF && echo "$(echo "it's")"
./scripts/deploy.sh
EOF
UQ4
run_guard claude "$(claude_payload "$same_line_heredoc_and_nested_quote" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "heredoc opened on same line as unclosed-quote recovery is still stripped" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

# Here-string (<<<) operand is stdin data, not a command argument.
run_guard claude "$(claude_payload "my-tool.sh <<<'merge' status" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "here-string operand without space (my-tool.sh <<<'merge' status) passes" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

run_guard claude "$(claude_payload "my-tool.sh <<< 'merge' status" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "here-string operand with space (my-tool.sh <<< 'merge' status) passes" eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

run_guard claude "$(claude_payload "my-tool.sh <<<'hello' merge" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "guarded subcommand after here-string (my-tool.sh <<<'hello' merge) is caught" [ "$status" -eq 2 ]

IFS= read -r -d '' arith_shift_then_deploy <<'ADOC' || true
echo $((1 << 2))
./scripts/deploy.sh
ADOC
run_guard claude "$(claude_payload "$arith_shift_then_deploy" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "arithmetic expansion \$((1 << 2)) does not swallow subsequent guarded deploy" [ "$status" -eq 2 ]

IFS= read -r -d '' multiline_arith_shift_then_deploy <<'MADOC' || true
echo $((
  1 << 2
))
./scripts/deploy.sh
MADOC
run_guard claude "$(claude_payload "$multiline_arith_shift_then_deploy" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "multiline arithmetic expansion with << on line 2 does not swallow subsequent guarded deploy" [ "$status" -eq 2 ]

# ====================================================================================================
# 4b. Optional claimRoot per repo entry (companion repo governed by another repo's Anderton claim)
# ====================================================================================================
plugins_repo="$work/acme-plugins"
mkdir -p "$plugins_repo"
git init -q "$plugins_repo"
git -C "$plugins_repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m "seed"
plugins_link="$work/acme-plugins-link"
ln -s "$plugins_repo" "$plugins_link"

jq -nc --arg r "$repo" --arg pr "$plugins_repo" '{
  repos: {
    ($pr): {
      claimRoot: $r,
      remotes: ["acme/plugins"],
      rules: [
        {name: "plugins-merge", scope: "repository", commands: ["gh pr merge"]},
        {name: "plugins-prep", scope: "any", commands: ["release-prep.sh cut"]}
      ]
    }
  }
}' > "$guards_file"

# Repository Anderton of $repo is ALLOWED inside $plugins_repo and via --repo acme/plugins from $work/unrelated.
run_guard claude "$(claude_payload "gh pr merge 1" "$plugins_repo" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "claimRoot: repo Anderton of \$repo allowed on gh pr merge inside \$plugins_repo" \
  eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

run_guard claude "$(claude_payload "gh pr merge 1 --repo acme/plugins" "$work/unrelated" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "claimRoot: repo Anderton of \$repo allowed via --repo acme/plugins from unrelated cwd" \
  eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

# Project Anderton of $repo is DENIED on repository-scoped rule (naming both $plugins_repo and $repo) and ALLOWED on any-scoped rule.
run_guard claude "$(claude_payload "gh pr merge 1" "$plugins_repo" "claude-proj-1")" \
  CLAUDE_PID="$p_proj" CLAUDE_CODE_SESSION_ID="claude-proj-1"
check "claimRoot: project Anderton of \$repo denied on repository-scoped rule, naming both \$plugins_repo and \$repo" \
  eval '[ "$status" -eq 2 ] && [ -z "$out" ] && contains "$plugins_repo" "$err" && contains "claim root '\''$repo'\''" "$err" && contains "repo-lead" "$err"'

run_guard claude "$(claude_payload "release-prep.sh cut" "$plugins_repo" "claude-proj-1")" \
  CLAUDE_PID="$p_proj" CLAUDE_CODE_SESSION_ID="claude-proj-1"
check "claimRoot: project Anderton of \$repo allowed on any-scoped rule in \$plugins_repo" \
  eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

# Worker is DENIED on both repository-scoped and any-scoped rules (and via --repo from unrelated cwd).
run_guard claude "$(claude_payload "gh pr merge 1" "$plugins_repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "claimRoot: worker denied on repository-scoped rule in \$plugins_repo" \
  eval '[ "$status" -eq 2 ] && contains "$plugins_repo" "$err" && contains "$repo" "$err"'

run_guard claude "$(claude_payload "gh pr merge 1 --repo acme/plugins" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "claimRoot: worker denied via --repo acme/plugins from unrelated cwd" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "release-prep.sh cut" "$plugins_repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "claimRoot: worker denied on any-scoped rule in \$plugins_repo" [ "$status" -eq 2 ]

# Invalid claimRoot values all fail closed naming guards.json and the specific claimRoot error.
jq -nc --arg pr "$plugins_repo" '{repos: {($pr): {claimRoot: "relative/path", rules: [{name: "m", commands: ["gh pr merge"]}]}}}' > "$guards_file"
run_guard claude "$(claude_payload "ls" "$plugins_repo")"
check "claimRoot: relative path fails closed naming guards.json" \
  eval '[ "$status" -eq 2 ] && contains "$guards_file" "$err" && contains "'\''claimRoot'\'' for" "$err"'

jq -nc --arg pr "$plugins_repo" '{repos: {($pr): {claimRoot: "", rules: [{name: "m", commands: ["gh pr merge"]}]}}}' > "$guards_file"
run_guard claude "$(claude_payload "ls" "$plugins_repo")"
check "claimRoot: empty string fails closed naming guards.json" \
  eval '[ "$status" -eq 2 ] && contains "$guards_file" "$err" && contains "'\''claimRoot'\'' for" "$err"'

jq -nc --arg pr "$plugins_repo" '{repos: {($pr): {claimRoot: 123, rules: [{name: "m", commands: ["gh pr merge"]}]}}}' > "$guards_file"
run_guard claude "$(claude_payload "ls" "$plugins_repo")"
check "claimRoot: non-string fails closed naming guards.json" \
  eval '[ "$status" -eq 2 ] && contains "$guards_file" "$err" && contains "'\''claimRoot'\'' for" "$err"'

jq -nc --arg pr "$plugins_repo" '{repos: {($pr): {claimRoot: "/tmp/foo\nbar", rules: [{name: "m", commands: ["gh pr merge"]}]}}}' > "$guards_file"
run_guard claude "$(claude_payload "ls" "$plugins_repo")"
check "claimRoot: absolute path with newline fails closed naming guards.json" \
  eval '[ "$status" -eq 2 ] && contains "$guards_file" "$err" && contains "'\''claimRoot'\'' for" "$err"'

jq -nc --arg pr "$plugins_repo" '{repos: {($pr): {claimRoot: "foo\nbar", rules: [{name: "m", commands: ["gh pr merge"]}]}}}' > "$guards_file"
run_guard claude "$(claude_payload "ls" "$plugins_repo")"
check "claimRoot: non-absolute path with newline fails closed naming guards.json" \
  eval '[ "$status" -eq 2 ] && contains "$guards_file" "$err" && contains "'\''claimRoot'\'' for" "$err"'

jq -nc --arg pr "$plugins_repo" '{repos: {($pr): {claimRoot: "/tmp/foo\u0000bar", rules: [{name: "m", commands: ["gh pr merge"]}]}}}' > "$guards_file"
run_guard claude "$(claude_payload "ls" "$plugins_repo")"
check "claimRoot: path with NUL byte fails closed naming guards.json" \
  eval '[ "$status" -eq 2 ] && contains "$guards_file" "$err" && contains "'\''claimRoot'\'' for" "$err"'

jq -nc --arg pr "$plugins_repo" --arg pl "$plugins_link" --arg r "$repo" --arg o "$other_repo" '{
  repos: {
    ($pr): {claimRoot: $r, rules: [{name: "m1", commands: ["gh pr merge"]}]},
    ($pl): {claimRoot: $o, rules: [{name: "m2", commands: ["git push"]}]}
  }
}' > "$guards_file"
run_guard claude "$(claude_payload "ls" "$plugins_repo")"
check "claimRoot: conflicting claimRoot across symlinked keys fails closed naming guards.json" \
  eval '[ "$status" -eq 2 ] && contains "$guards_file" "$err" && contains "conflicting '\''claimRoot'\''" "$err"'

# ====================================================================================================
# 4c. Independent clone remote discovery, hardened normalize_slug, and lazy fork-parent discovery
# ====================================================================================================
jq -nc --arg r "$repo" --arg pr "$plugins_repo" '{
  repos: {
    ($r): {
      remotes: ["example-org/example-repo"],
      rules: [
        {name: "deploy", scope: "repository", commands: ["scripts/deploy.sh"]},
        {name: "merge", scope: "repository", commands: ["gh pr merge", "my-tool.sh merge", "git push"]}
      ]
    },
    ($pr): {
      claimRoot: $r,
      remotes: ["example-org/example-plugins"],
      rules: [
        {name: "plugins-merge", scope: "repository", commands: ["gh pr merge"]}
      ]
    }
  }
}' > "$guards_file"

make_clone() { # make_clone <dir> <origin_url> [extra_remote_name] [extra_remote_url]
  local dir=$1 url=$2
  mkdir -p "$dir/scripts"
  git init -q "$dir"
  git -C "$dir" remote add origin "$url"
  if [ -n "${3:-}" ] && [ -n "${4:-}" ]; then
    git -C "$dir" remote add "$3" "$4"
  fi
  printf '#!/bin/sh\necho deployed\n' > "$dir/scripts/deploy.sh"
  printf '#!/bin/sh\necho merged\n' > "$dir/scripts/my-tool.sh"
  chmod +x "$dir/scripts/deploy.sh" "$dir/scripts/my-tool.sh"
}

clone_origin="$work/clone-origin"
clone_plugins="$work/clone-plugins"
clone_upstream="$work/clone-upstream"
clone_gh_resolved="$work/clone-gh-resolved"
clone_gh_resolved_host="$work/clone-gh-resolved-host"
clone_gh_resolved_base="$work/clone-gh-resolved-base"
clone_https_cred="$work/clone-https-cred"
clone_ssh_port="$work/clone-ssh-port"
clone_fork="$work/clone-fork"
clone_nonfork="$work/clone-nonfork"
clone_gh_err="$work/clone-gh-err"

make_clone "$clone_origin" "https://github.com/example-org/example-repo.git"
make_clone "$clone_plugins" "git@github.com:example-org/example-plugins.git"
make_clone "$clone_upstream" "https://github.com/alice/unrelated-app.git" "upstream" "git@github.com:example-org/example-repo.git"
make_clone "$clone_gh_resolved" "https://github.com/alice/renamed-app.git"
git -C "$clone_gh_resolved" config remote.origin.gh-resolved "example-org/example-repo"
make_clone "$clone_gh_resolved_host" "https://github.com/alice/renamed-app2.git"
git -C "$clone_gh_resolved_host" config remote.origin.gh-resolved "github.com/example-org/example-repo"
make_clone "$clone_gh_resolved_base" "https://github.com/alice/standalone-app.git"
git -C "$clone_gh_resolved_base" config remote.origin.gh-resolved "base"
make_clone "$clone_https_cred" "https://user:secret-tok@example.com/Example-Org/Example-Repo.git"
make_clone "$clone_ssh_port" "ssh://git@github.com:22/example-org/example-repo.git"
make_clone "$clone_fork" "https://github.com/forkuser/example-repo.git"
make_clone "$clone_nonfork" "https://github.com/alice/standalone-repo.git"
make_clone "$clone_gh_err" "https://github.com/alice/offline-repo.git"

# Also place a deploy script in $other_repo for negative-control testing.
mkdir -p "$other_repo/scripts"
printf '#!/bin/sh\necho other-deploy\n' > "$other_repo/scripts/deploy.sh"
chmod +x "$other_repo/scripts/deploy.sh"

# Unit checks for hardened normalize_slug (valid remote URLs and rejected invalid slugs).
norm_slug_ok=$(python3 -B -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("command_guard", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
valid = [
    ("example-org/example-repo", "example-org/example-repo"),
    ("Example-Org/Example-Repo.git", "example-org/example-repo"),
    ("https://github.com/example-org/example-repo", "example-org/example-repo"),
    ("https://github.com/example-org/example-repo.git", "example-org/example-repo"),
    ("https://github.com/example-org/example-repo/", "example-org/example-repo"),
    ("https://user:tok@example.com/Example-Org/Example-Repo.git", "example-org/example-repo"),
    ("http://user@example.com:8080/example-org/example-repo.git", "example-org/example-repo"),
    ("ssh://git@github.com:22/example-org/example-repo.git", "example-org/example-repo"),
    ("ssh://git@ssh.github.com:443/example-org/example-repo.git", "example-org/example-repo"),
    ("git@github.com:example-org/example-repo.git", "example-org/example-repo"),
    ("git@github.com:/example-org/example-repo.git", "example-org/example-repo"),
    ("github.com/example-org/example-repo", "example-org/example-repo"),
]
for raw, expected in valid:
    got = mod.normalize_slug(raw)
    assert got == expected, f"normalize_slug({raw!r}) = {got!r}, expected {expected!r}"
invalid = [
    "", "   ", "base", "other", "owner", "/tmp/repo", "./repo", "../repo",
    "owner/.", "owner/..", "owner/.git", "a/b/c", "file:///owner/repo",
    "ftp://example.com/owner/repo", "https:owner/repo",
    "https://github.com/owner/repo/extra", "https://github.com/owner/repo?x=1",
    "ssh://git@github.com:notaport/owner/repo.git",
]
for raw in invalid:
    got = mod.normalize_slug(raw)
    assert got is None, f"normalize_slug({raw!r}) = {got!r}, expected None"
for raw in (
    "cache.dir/example-org/example-repo.git",
    "example-org/example-repo",
    "example-org/example-repo.git",
    "/tmp/example-org/example-repo.git",
    "file:///example-org/example-repo.git",
):
    got = mod.normalize_remote_url(raw)
    assert got is None, f"normalize_remote_url({raw!r}) = {got!r}, expected None"
print("ok")
' "$scripts/command_guard.py" 2>&1 || true)
check "normalize_slug handles HTTPS/HTTP/SSH/SCP URLs with userinfo/port and rejects invalid slugs" [ "$norm_slug_ok" = "ok" ]

# 4c.1 Independent clone via remote.origin.url (direct repo_root + claimRoot).
run_guard claude "$(claude_payload "gh pr merge 12" "$clone_origin" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (origin): worker denied on gh pr merge without --repo" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "my-tool.sh merge --head abc" "$clone_origin" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (origin): worker denied on my-tool.sh merge without REPO=" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "BRANCH=feature my-tool.sh merge" "$clone_origin" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (origin): worker denied on BRANCH=feature my-tool.sh merge" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "BRANCH=feature my-tool.sh merge" "$clone_origin" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "independent clone (origin): repo Anderton allowed on BRANCH=feature my-tool.sh merge" \
  eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_origin" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "independent clone (origin): repo Anderton allowed on gh pr merge" \
  eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_plugins" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (claimRoot): worker denied on gh pr merge" \
  eval '[ "$status" -eq 2 ] && contains "$plugins_repo" "$err" && contains "$repo" "$err"'

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_plugins" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "independent clone (claimRoot): repo Anderton allowed on gh pr merge" \
  eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

# 4c.2 Independent clone with remote.upstream.url while origin points elsewhere.
run_guard claude "$(claude_payload "gh pr merge 12" "$clone_upstream" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (upstream remote): worker denied on gh pr merge" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_upstream" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "independent clone (upstream remote): repo Anderton allowed on gh pr merge" [ "$status" -eq 0 ]

# 4c.3 Independent clone with remote.origin.gh-resolved set to guarded slug (and base/other ignored).
run_guard claude "$(claude_payload "gh pr merge 12" "$clone_gh_resolved" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (gh-resolved slug): worker denied on gh pr merge" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_gh_resolved_host" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (gh-resolved host/owner/repo): worker denied on gh pr merge" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_gh_resolved_base" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (gh-resolved=base on unguarded repo): passes untouched" [ "$status" -eq 0 ]

# 4c.4 Credentialed HTTPS URL and custom-port SSH URL in remote.origin.url.
run_guard claude "$(claude_payload "gh pr merge 12" "$clone_https_cred" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (credentialed HTTPS URL): worker denied on gh pr merge" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_ssh_port" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (custom-port ssh:// URL): worker denied on gh pr merge" [ "$status" -eq 2 ]

# 4c.5 Independent clone reached via cd, git -C, and git --git-dir from unrelated cwd.
run_guard claude "$(claude_payload "cd '$clone_origin' && gh pr merge 12" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone via cd: worker denied on gh pr merge" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "git -C '$clone_origin' push origin main" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone via git -C: worker denied on git push" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "git --git-dir='$clone_origin/.git' push origin main" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone via git --git-dir: worker denied on git push" [ "$status" -eq 2 ]

# 4c.6 Repo-relative script pattern inside an independent clone (and negative control for unrelated script).
run_guard claude "$(claude_payload "./scripts/deploy.sh" "$clone_origin" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (repo-relative script ./scripts/deploy.sh): worker denied" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "$clone_origin/scripts/deploy.sh" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone (absolute script path from unrelated cwd): worker denied" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "./scripts/deploy.sh" "$clone_origin" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "independent clone (repo-relative script ./scripts/deploy.sh): repo Anderton allowed" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "$other_repo/scripts/deploy.sh" "$clone_origin" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone: unrelated repo script path invoked from clone cwd is not falsely denied" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "REPO=example-org/example-repo $other_repo/scripts/deploy.sh" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "unrelated repo script path with guarded REPO= is not falsely denied" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "REPO=other/unrelated ./scripts/deploy.sh" "$clone_origin" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone: REPO=other/unrelated ./scripts/deploy.sh still enforces clone deploy script" [ "$status" -eq 2 ]

# Symlinked parent traversal (./link/../scripts/deploy.sh) resolves symlink before collapsing ..
mkdir -p "$repo/sub" "$clone_origin/sub"
ln -s "$repo/sub" "$work/unrelated/repo-sub-link"
ln -s "$clone_origin/sub" "$work/unrelated/clone-sub-link"

run_guard claude "$(claude_payload "./repo-sub-link/../scripts/deploy.sh" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "symlinked parent traversal to canonical repo script (./repo-sub-link/../scripts/deploy.sh): worker denied" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "./repo-sub-link/../scripts/deploy.sh" "$work/unrelated" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "symlinked parent traversal to canonical repo script: repo Anderton allowed" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "./clone-sub-link/../scripts/deploy.sh" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "symlinked parent traversal to independent clone script (./clone-sub-link/../scripts/deploy.sh): worker denied" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "./clone-sub-link/../scripts/deploy.sh" "$work/unrelated" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "symlinked parent traversal to independent clone script: repo Anderton allowed" [ "$status" -eq 0 ]

# Symlinked deploy script (scripts/deploy.sh -> scripts/run.sh) in both a linked worktree and an independent clone.
wt_sym="$work/wt-symlink-script"
git -C "$repo" worktree add -q -b feat/symlink-script "$wt_sym"
printf '#!/bin/sh\necho real-run\n' > "$wt_sym/scripts/run.sh"
chmod +x "$wt_sym/scripts/run.sh"
rm -f "$wt_sym/scripts/deploy.sh"
ln -s run.sh "$wt_sym/scripts/deploy.sh"

run_guard claude "$(claude_payload "./scripts/deploy.sh" "$wt_sym" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "symlinked deploy script (scripts/deploy.sh -> run.sh) in linked worktree: worker denied" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "./scripts/deploy.sh" "$wt_sym" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "symlinked deploy script (scripts/deploy.sh -> run.sh) in linked worktree: repo Anderton allowed" [ "$status" -eq 0 ]

clone_sym="$work/clone-symlink-script"
make_clone "$clone_sym" "https://github.com/example-org/example-repo.git"
printf '#!/bin/sh\necho real-run\n' > "$clone_sym/scripts/run.sh"
chmod +x "$clone_sym/scripts/run.sh"
rm -f "$clone_sym/scripts/deploy.sh"
ln -s run.sh "$clone_sym/scripts/deploy.sh"

run_guard claude "$(claude_payload "./scripts/deploy.sh" "$clone_sym" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "symlinked deploy script (scripts/deploy.sh -> run.sh) in independent clone: worker denied" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "./scripts/deploy.sh" "$clone_sym" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "symlinked deploy script (scripts/deploy.sh -> run.sh) in independent clone: repo Anderton allowed" [ "$status" -eq 0 ]

# Local relative remote URL with dotted directory (cache.dir/org/app.git) must not match org/app.
clone_local_dotted="$work/clone-local-dotted"
make_clone "$clone_local_dotted" "cache.dir/example-org/example-repo.git"
run_guard claude "$(claude_payload "gh pr merge 12" "$clone_local_dotted" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "local dotted relative remote URL (cache.dir/example-org/example-repo.git) does not falsely match example-org/example-repo" [ "$status" -eq 0 ]

# 4c.7 Explicit --repo other/unrelated overrides independent clone cwd remotes.
run_guard claude "$(claude_payload "gh pr merge 12 --repo other/unrelated" "$clone_origin" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "independent clone: explicit --repo other/unrelated overrides clone cwd remotes and passes" [ "$status" -eq 0 ]

# 4c.8 Fork clone (lazy fork-parent discovery via gh) and zero hot-path gh calls on non-matching commands.
printf 'forkuser/example-repo example-org/example-repo\nalice/offline-repo __FAIL__\n' > "$FAKE/gh-parents"

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_fork" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "fork clone: worker denied on gh pr merge via fork parent" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "my-tool.sh merge --head abc" "$clone_fork" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "fork clone: worker denied on my-tool.sh merge via fork parent" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "BRANCH=feature my-tool.sh merge" "$clone_fork" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "fork clone: worker denied on BRANCH=feature my-tool.sh merge via fork parent" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "BRANCH=feature my-tool.sh merge" "$clone_fork" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "fork clone: repo Anderton allowed on BRANCH=feature my-tool.sh merge" \
  eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'

run_guard claude "$(claude_payload "./scripts/deploy.sh" "$clone_fork" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "fork clone: worker denied on repo-relative ./scripts/deploy.sh via fork parent" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "REPO=forkuser/example-repo ./scripts/deploy.sh" "$clone_fork" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "fork clone: worker denied on REPO=forkuser/example-repo ./scripts/deploy.sh" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "REPO=forkuser/example-repo ./scripts/deploy.sh" "$clone_fork" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "fork clone: repo Anderton allowed on REPO=forkuser/example-repo ./scripts/deploy.sh" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "REPO=example-org/example-repo ./scripts/deploy.sh" "$clone_fork" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "fork clone: worker denied on REPO=example-org/example-repo ./scripts/deploy.sh" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "REPO=example-org/example-repo ./scripts/deploy.sh" "$clone_fork" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "fork clone: repo Anderton allowed on REPO=example-org/example-repo ./scripts/deploy.sh" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "REPO=other/unrelated ./scripts/deploy.sh" "$clone_fork" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "fork clone: worker denied on REPO=other/unrelated ./scripts/deploy.sh" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "$clone_fork/scripts/deploy.sh" "$repo" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "fork clone: worker denied when invoking fork script path from canonical repo cwd" [ "$status" -eq 2 ]

# Non-UTF-8 remote value in .git/config must not crash guard or hide valid remotes.
clone_nonutf8="$work/clone-nonutf8"
make_clone "$clone_nonutf8" "https://github.com/example-org/example-repo.git"
python3 -B -c '
import sys
cfg_path = sys.argv[1]
with open(cfg_path, "ab") as fh:
    fh.write(b"[remote \"localbad\"]\n\turl = /tmp/nonutf8-\xff-repo\n")
' "$clone_nonutf8/.git/config"
run_guard claude "$(claude_payload "ls" "$clone_nonutf8" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "non-UTF-8 remote value: harmless ls passes without crashing guard" \
  eval '[ "$status" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]'
run_guard claude "$(claude_payload "gh pr merge 12" "$clone_nonutf8" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "non-UTF-8 remote value: valid guarded remote in same config is still enforced" [ "$status" -eq 2 ]

# Non-UTF-8 remote name under LC_ALL=C must still honor its valid guarded URL.
clone_nonutf8_name="$work/clone-nonutf8-name"
mkdir -p "$clone_nonutf8_name"
git init -q "$clone_nonutf8_name"
python3 -B -c '
import sys
with open(sys.argv[1], "ab") as fh:
    fh.write(b"[remote \"caf\xe9\"]\n\turl = https://github.com/example-org/example-repo.git\n")
' "$clone_nonutf8_name/.git/config"
run_guard claude "$(claude_payload "gh pr merge 12" "$clone_nonutf8_name" "claude-worker-1")" \
  LC_ALL=C CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "non-UTF-8 remote name under LC_ALL=C: valid guarded URL is still enforced" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_fork" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "fork clone: repo Anderton allowed on gh pr merge" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_nonfork" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "non-fork clone (empty gh parent): passes untouched" [ "$status" -eq 0 ]

run_guard claude "$(claude_payload "gh pr merge 12" "$clone_gh_err" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "non-matching clone when gh exits non-zero: passes untouched" [ "$status" -eq 0 ]

: > "$FAKE/gh-log-enabled"
: > "$FAKE/gh-calls"
run_guard claude "$(claude_payload "git status" "$clone_fork" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "fork clone: non-matching command (git status) passes without invoking gh" \
  eval '[ "$status" -eq 0 ] && [ ! -s "$FAKE/gh-calls" ]'
rm -f "$FAKE/gh-log-enabled" "$FAKE/gh-calls"

# Lazy remote discovery: ordinary non-matching commands (ls, git status) in an independent clone
# must not spawn git config or git rev-parse --show-toplevel (only matching commands inspect remotes).
real_git=$(command -v git)
gitlogbin="$work/gitlogbin"
mkdir -p "$gitlogbin"
cat > "$gitlogbin/git" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$FAKE/git-calls"
exec "$real_git" "\$@"
EOF
chmod +x "$gitlogbin/git"

for benign_cmd in "ls" "git status"; do
  : > "$FAKE/git-calls"
  run_guard claude "$(claude_payload "$benign_cmd" "$clone_origin" "claude-worker-1")" \
    PATH="$gitlogbin:$PATH" CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
  check "lazy remote discovery: non-matching '$benign_cmd' in independent clone stays at 1 git call (no config or --show-toplevel)" \
    eval '[ "$status" -eq 0 ] && [ "$(grep -cF "$clone_origin" "$FAKE/git-calls")" -eq 1 ] && ! grep -qE "config|--show-toplevel" "$FAKE/git-calls"'
done

: > "$FAKE/git-calls"
run_guard claude "$(claude_payload "./scripts/other.sh" "$clone_origin" "claude-worker-1")" \
  PATH="$gitlogbin:$PATH" CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "lazy remote discovery: non-matching relative script './scripts/other.sh' in independent clone skips git config and --show-toplevel" \
  eval '[ "$status" -eq 0 ] && ! grep -qE "config|--show-toplevel" "$FAKE/git-calls"'

: > "$FAKE/git-calls"
run_guard claude "$(claude_payload "git push origin main" "$clone_origin" "claude-worker-1")" \
  PATH="$gitlogbin:$PATH" CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "lazy remote discovery: matching 'git push' in independent clone inspects git config and denies worker" \
  eval '[ "$status" -eq 2 ] && grep -q "config" "$FAKE/git-calls"'
rm -f "$FAKE/git-calls"

# 4c.9 Fork explicit slug from unrelated cwd.
run_guard claude "$(claude_payload "gh pr merge --repo forkuser/example-repo 12" "$work/unrelated" "claude-worker-1")" \
  CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "fork explicit --repo from unrelated cwd: worker denied via fork parent" [ "$status" -eq 2 ]

run_guard claude "$(claude_payload "gh pr merge --repo forkuser/example-repo 12" "$work/unrelated" "claude-repo-1")" \
  CLAUDE_PID="$p_repo" CLAUDE_CODE_SESSION_ID="claude-repo-1"
check "fork explicit --repo from unrelated cwd: repo Anderton allowed" [ "$status" -eq 0 ]

rm -f "$FAKE/gh-parents"

# ====================================================================================================
# 5. Codex runtime: claim matching, exact protocol, argv command list, anti-spoofing
# ====================================================================================================
codex_repo_tid="00000000-0000-7000-8000-000000000101"
codex_proj_tid="00000000-0000-7000-8000-000000000202"
codex_worker_tid="00000000-0000-7000-8000-000000000303"
real_codex_home=$(cd "$CODEX_HOME" && pwd -P)

# Replace repository claim with Codex repo Anderton and add a Codex project Anderton.
rm -f "$CLAUDE_CONFIG_DIR"/anderton/*.json
jq -nc --arg r "$repo" --arg sid "$codex_repo_tid" --arg ch "$real_codex_home" \
  '{provider: "codex", root: $r, scope: null, sessionId: $sid, codexHome: $ch, name: "codex-lead", claimId: "claim-c-repo"}' \
  > "$(claim_file_for "$repo")"
jq -nc --arg r "$repo" --arg sid "$codex_proj_tid" --arg ch "$real_codex_home" \
  '{provider: "codex", root: $r, scope: "payments", sessionId: $sid, codexHome: $ch, name: "codex-proj", claimId: "claim-c-proj"}' \
  > "$(claim_file_for "$repo" "payments")"

# Write valid guards.json again (was inside $CLAUDE_CONFIG_DIR/anderton).
jq -nc --arg r "$repo" '{
  repos: {
    ($r): {
      remotes: ["acme/app"],
      rules: [
        {name: "deploy", scope: "repository", commands: ["scripts/deploy.sh"]},
        {name: "merge", scope: "repository", commands: ["gh pr merge", "my-tool.sh merge", "git push"]},
        {name: "release-prep", scope: "any", commands: ["release-prep.sh cut"]}
      ]
    }
  }
}' > "$guards_file"

# Codex repo Anderton allowed via stdin session_id (even without CODEX_THREAD_ID exported).
run_guard codex "$(codex_payload "./scripts/deploy.sh" "$repo" "$codex_repo_tid")"
check "codex repo Anderton allowed via hook session_id" eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ] && [ -z "$err" ]'

# Codex repo Anderton with inherited Claude env metadata still matches (per session-lib.sh precedence).
set +e
out=$(env CODEX_THREAD_ID="$codex_repo_tid" CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1" \
  "$scripts/check-claim.sh" --scope repository --root "$repo" --codex-session "$codex_repo_tid" 2>&1); status=$?
set -e
check "codex repo Anderton with inherited Claude env passes check-claim.sh --codex-session" [ "$status" -eq 0 ]

run_guard codex "$(codex_payload "./scripts/deploy.sh" "$repo" "$codex_repo_tid")" \
  CODEX_THREAD_ID="$codex_repo_tid" CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1"
check "codex repo Anderton with inherited Claude env allowed by command-guard.sh" \
  eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ] && [ -z "$err" ]'

# Codex project Anderton denied on repository scope, allowed on any scope.
run_guard codex "$(codex_payload "./scripts/deploy.sh" "$repo" "$codex_proj_tid")"
check "codex project Anderton denied on repository scope with exact hookSpecificOutput JSON" \
  eval '[ "$status" -eq 0 ] && [ -z "$err" ] && [ "$(printf "%s" "$out" | jq -r ".hookSpecificOutput.hookEventName")" = "PreToolUse" ] && [ "$(printf "%s" "$out" | jq -r ".hookSpecificOutput.permissionDecision")" = "deny" ] && contains "codex-lead" "$(printf "%s" "$out" | jq -r ".hookSpecificOutput.permissionDecisionReason")"'

run_guard codex "$(codex_payload "release-prep.sh cut" "$repo" "$codex_proj_tid")"
check "codex project Anderton allowed on any scope" eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ]'

# Codex argv list in input.command and workdir override.
argv_payload=$(jq -nc --arg wd "$wt" --arg sid "$codex_worker_tid" \
  '{hook_event_name: "PreToolUse", tool_name: "local_shell_call", cwd: "/tmp", session_id: $sid, input: {command: ["gh", "pr", "merge", "99"], workdir: $wd}}')
run_guard codex "$argv_payload"
check "codex argv list + workdir in linked worktree denied for worker" \
  eval '[ "$status" -eq 0 ] && [ "$(printf "%s" "$out" | jq -r ".hookSpecificOutput.permissionDecision")" = "deny" ]'

# Codex anti-spoofing: worker with CODEX_THREAD_ID set cannot spoof via --codex-session, nor can Claude session.
run_guard codex "$(codex_payload "./scripts/deploy.sh" "$repo" "$codex_repo_tid")" \
  CODEX_THREAD_ID="$codex_worker_tid"
check "anti-spoof: codex worker env CODEX_THREAD_ID cannot be overridden by hook session_id" \
  eval '[ "$status" -eq 0 ] && [ "$(printf "%s" "$out" | jq -r ".hookSpecificOutput.permissionDecision")" = "deny" ]'

set +e
out=$(env CLAUDE_PID="$p_worker" CLAUDE_CODE_SESSION_ID="claude-worker-1" \
  "$scripts/check-claim.sh" --scope repository --root "$repo" --codex-session "$codex_repo_tid" 2>&1); status=$?
set -e
check "anti-spoof: Claude session cannot spoof Codex claim via --codex-session" [ "$status" -eq 1 ]

# ====================================================================================================
# 6. agy runtime: live claim, resumed claim (original sessionId + new agyPid/agyStart), un-rebound resume
# ====================================================================================================
rm -f "$(claim_file_for "$repo")" "$(claim_file_for "$repo" "payments")"
herdr_sock="$work/herdr.sock"
: > "$herdr_sock"

# Start original agy process holding presence lock conv-orig, write a claim, then kill and resume with new agy process.
start_agy "$repo" "conv-orig"
orig_pid=$agy_pid
orig_jobs=$agy_jobs
orig_start=$(bash -c '. "$1/session-lib.sh"; proc_start "$2"' _ "$scripts" "$orig_pid")
set_herdr_agy "w1:p1" "$repo" "$orig_pid" "conv-orig"

# Write repository agy claim with original sessionId, agyPid, agyStart, agyConversation.
orig_sid="agy-${orig_pid}-original1234"
jq -nc --arg r "$repo" --arg sid "$orig_sid" --arg sock "$herdr_sock" --arg pane "w1:p1" \
  --argjson pid "$orig_pid" --arg start "$orig_start" --arg home "$HOME" --arg conv "conv-orig" \
  '{provider: "agy", root: $r, scope: null, dir: $r, sessionId: $sid, name: "agy-lead",
    socket: $sock, pane: $pane, agyPid: $pid, agyStart: $start, agyHome: $home,
    agyConversation: $conv, agyWorkspaces: [$r], claimId: "claim-agy-repo"}' \
  > "$(claim_file_for "$repo")"

# Start another agy process in a different pane (worker/other session).
start_agy "$wt" "conv-other"
other_pid=$agy_pid
other_jobs=$agy_jobs
set_herdr_agy "w1:p2" "$wt" "$other_pid" "conv-other"

# Live agy repo Anderton allowed; other agy session denied with exact agy JSON protocol.
run_in_agy "$orig_jobs" "$(agy_payload "./scripts/deploy.sh" "$repo" "conv-orig")" \
  HERDR_SOCKET_PATH="$herdr_sock" HERDR_PANE_ID="w1:p1" -- \
  "$scripts/command-guard.sh" --runtime agy
check "agy repo Anderton allowed (even when ANTIGRAVITY_CONVERSATION_ID is only in hook payload)" \
  eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ] && [ -z "$err" ]'

run_in_agy "$other_jobs" "$(agy_payload "./scripts/deploy.sh" "$wt" "conv-other")" \
  ANTIGRAVITY_CONVERSATION_ID="conv-other" HERDR_SOCKET_PATH="$herdr_sock" HERDR_PANE_ID="w1:p2" -- \
  "$scripts/command-guard.sh" --runtime agy
check "agy other session in linked worktree denied with exact agy JSON" \
  eval '[ "$status" -eq 0 ] && [ -z "$err" ] && [ "$(printf "%s" "$out" | jq -r ".decision")" = "deny" ] && contains "agy-lead" "$(printf "%s" "$out" | jq -r ".reason")"'

# Anti-spoof: non-agy shell passing --agy-conversation is denied.
run_guard agy "$(agy_payload "./scripts/deploy.sh" "$repo" "conv-orig")" \
  HERDR_SOCKET_PATH="$herdr_sock" HERDR_PANE_ID="w1:p1"
check "anti-spoof: non-agy shell cannot pass agy claim via conversationId payload" \
  eval '[ "$status" -eq 0 ] && [ "$(printf "%s" "$out" | jq -r ".decision")" = "deny" ]'

# Kill original agy process and start a RESUMED agy process holding the same conv-orig lock in the same pane.
kill "$orig_pid" 2>/dev/null || true
wait "$orig_pid" 2>/dev/null || true

start_agy "$repo" "conv-orig"
resumed_pid=$agy_pid
resumed_jobs=$agy_jobs
resumed_start=$(bash -c '. "$1/session-lib.sh"; proc_start "$2"' _ "$scripts" "$resumed_pid")
set_herdr_agy "w1:p1" "$repo" "$resumed_pid" "conv-orig"

# Case 6a: Resumed agy BEFORE claim rebind (claim still has dead orig_pid, live resumed agy holds conv-orig lock).
run_in_agy "$resumed_jobs" "$(agy_payload "./scripts/deploy.sh" "$repo" "conv-orig")" \
  ANTIGRAVITY_CONVERSATION_ID="conv-orig" HERDR_SOCKET_PATH="$herdr_sock" HERDR_PANE_ID="w1:p1" -- \
  "$scripts/command-guard.sh" --runtime agy
check "resumed agy (pre-rebind via presence lock) allowed on guarded deploy" \
  eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ]'

# Case 6b: Resumed agy AFTER claim rebind (.agyPid + .agyStart updated to resumed process while .sessionId kept orig_sid).
jq --argjson pid "$resumed_pid" --arg start "$resumed_start" \
  '.agyPid = $pid | .agyStart = $start' "$(claim_file_for "$repo")" > "$work/rebound.json"
mv -f "$work/rebound.json" "$(claim_file_for "$repo")"

run_in_agy "$resumed_jobs" "$(agy_payload "./scripts/deploy.sh" "$repo" "conv-orig")" \
  ANTIGRAVITY_CONVERSATION_ID="conv-orig" HERDR_SOCKET_PATH="$herdr_sock" HERDR_PANE_ID="w1:p1" -- \
  "$scripts/command-guard.sh" --runtime agy
check "resumed agy (rebound .agyPid/.agyStart with original .sessionId) allowed on guarded deploy" \
  eval '[ "$status" -eq 0 ] && [ "$out" = "{}" ]'

# ====================================================================================================
# 7. codex-hooks.sh (register, check, remove)
# ====================================================================================================
codex_home_test="$work/codex-hooks-home"
mkdir -p "$codex_home_test"
printf '[features]\nhooks = true\n' > "$codex_home_test/config.toml"
# Seed unrelated hooks (including similarly named PreToolUse hooks) so register/remove must preserve them.
jq -nc '{
  description: "Existing hooks",
  hooks: {
    SessionStart: [{hooks: [{type: "command", command: "echo hi", timeout: 5}]}],
    PreToolUse: [
      {hooks: [{type: "command", command: "bash \u0027/tmp/custom-command-guard.sh\u0027 --runtime codex", timeout: 10}]},
      {hooks: [{type: "command", command: "bash \u0027/tmp/other/command-guard.sh\u0027 --runtime codex", timeout: 10}]}
    ]
  }
}' > "$codex_home_test/hooks.json"

set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" check 2>&1); status=$?
set -e
check "codex-hooks.sh check fails before registration (ignoring unrelated similarly named hooks)" [ "$status" -eq 1 ]

set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" register 2>&1); status=$?
set -e
check "codex-hooks.sh register succeeds and preserves SessionStart and unrelated similarly named PreToolUse hooks" \
  eval '[ "$status" -eq 0 ] && [ "$(jq -r ".hooks.SessionStart[0].hooks[0].command" "$codex_home_test/hooks.json")" = "echo hi" ] && [ "$(jq -r ".hooks.PreToolUse | length" "$codex_home_test/hooks.json")" = "3" ] && [ "$(jq -r ".hooks.PreToolUse[0].hooks[0].command" "$codex_home_test/hooks.json")" = "bash '\''/tmp/custom-command-guard.sh'\'' --runtime codex" ]'

before=$(cksum < "$codex_home_test/hooks.json")
set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" register 2>&1); status=$?
set -e
check "codex-hooks.sh register is idempotent" \
  eval '[ "$status" -eq 0 ] && contains "already registered" "$out" && [ "$(cksum < "$codex_home_test/hooks.json")" = "$before" ]'

set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" check --user-only 2>&1); status=$?
set -e
check "codex-hooks.sh check --user-only passes after register" eval '[ "$status" -eq 0 ] && contains "command-guard.sh" "$out" && contains "hook trust" "$out"'

printf '[features]\nhooks = false\n' > "$codex_home_test/config.toml"
set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" check 2>&1); status=$?
set -e
check "codex-hooks.sh check refuses when config.toml sets hooks = false" eval '[ "$status" -eq 1 ] && contains "hooks = false" "$out"'
printf '[features]\nhooks = true\n' > "$codex_home_test/config.toml"

set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" remove 2>&1); status=$?
set -e
check "codex-hooks.sh remove drops only Anderton command-guard and keeps SessionStart and unrelated PreToolUse hooks" \
  eval '[ "$status" -eq 0 ] && [ "$(jq -r ".hooks.SessionStart[0].hooks[0].command" "$codex_home_test/hooks.json")" = "echo hi" ] && [ "$(jq -r ".hooks.PreToolUse | length" "$codex_home_test/hooks.json")" = "2" ] && [ "$(jq -r ".hooks.PreToolUse[0].hooks[0].command" "$codex_home_test/hooks.json")" = "bash '\''/tmp/custom-command-guard.sh'\'' --runtime codex" ]'

# Incompatible matcher on PreToolUse group: check must reject, and register must repair while preserving unrelated handlers.
jq -nc --arg gcmd "bash '$scripts/command-guard.sh' --runtime codex" '{
  hooks: {
    PreToolUse: [
      {matcher: "Read", hooks: [
        {type: "command", command: "echo keep-read-hook", timeout: 5},
        {type: "command", command: $gcmd, timeout: 15}
      ]}
    ]
  }
}' > "$codex_home_test/hooks.json"

set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" check --user-only 2>&1); status=$?
set -e
check "codex-hooks.sh check rejects guard nested under incompatible matcher (Read)" \
  eval '[ "$status" -eq 1 ] && contains "does not cover shell tools" "$out"'

set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" register 2>&1); status=$?
set -e
check "codex-hooks.sh register repairs incompatible matcher while keeping unrelated Read handler" \
  eval '[ "$status" -eq 0 ] && [ "$(jq -r ".hooks.PreToolUse | length" "$codex_home_test/hooks.json")" = "2" ] && [ "$(jq -r ".hooks.PreToolUse[0].matcher" "$codex_home_test/hooks.json")" = "Read" ] && [ "$(jq -r ".hooks.PreToolUse[0].hooks | length" "$codex_home_test/hooks.json")" = "1" ] && [ "$(jq -r ".hooks.PreToolUse[0].hooks[0].command" "$codex_home_test/hooks.json")" = "echo keep-read-hook" ] && [ "$(jq -r ".hooks.PreToolUse[1] | has(\"matcher\")" "$codex_home_test/hooks.json")" = "false" ]'

set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" check --user-only 2>&1); status=$?
set -e
check "codex-hooks.sh check --user-only passes after repairing incompatible matcher" [ "$status" -eq 0 ]

set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" remove 2>&1); status=$?
set -e
check "codex-hooks.sh remove cleans repaired guard and keeps unrelated Read handler" \
  eval '[ "$status" -eq 0 ] && [ "$(jq -r ".hooks.PreToolUse | length" "$codex_home_test/hooks.json")" = "1" ] && [ "$(jq -r ".hooks.PreToolUse[0].hooks[0].command" "$codex_home_test/hooks.json")" = "echo keep-read-hook" ]'

# Valid shell matchers ("Bash" and "^Bash$") must pass codex-hooks.sh check.
for valid_matcher in "Bash" "^Bash\$"; do
  jq -nc --arg m "$valid_matcher" --arg gcmd "bash '$scripts/command-guard.sh' --runtime codex" '{
    hooks: {
      PreToolUse: [
        {matcher: $m, hooks: [{type: "command", command: $gcmd, timeout: 15}]}
      ]
    }
  }' > "$codex_home_test/hooks.json"
  set +e
  out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" check --user-only 2>&1); status=$?
  set -e
  check "codex-hooks.sh check accepts valid matcher $valid_matcher" [ "$status" -eq 0 ]
done
rm -f "$codex_home_test/hooks.json"

# Plugin cache detection in codex-hooks.sh check: requires explicit enabled = true in config.toml.
plugin_cache="$codex_home_test/plugins/cache/agent-anderton/agent-anderton/0.2.0"
mkdir -p "$plugin_cache/.codex-plugin" "$plugin_cache/skills/anderton"
cp "$scripts/../../../.codex-plugin/hooks.json" "$plugin_cache/.codex-plugin/hooks.json"
cp -R "$scripts" "$plugin_cache/skills/anderton/scripts"
set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" check 2>&1); status=$?
set -e
check "codex-hooks.sh check refuses cached plugin files when plugin is not enabled in config.toml" [ "$status" -eq 1 ]

printf '\n[plugins."agent-anderton@agent-anderton"]\nenabled = true\n' >> "$codex_home_test/config.toml"
set +e
out=$(env CODEX_HOME="$codex_home_test" "$scripts/codex-hooks.sh" check 2>&1); status=$?
set -e
check "codex-hooks.sh check accepts enabled Codex plugin registration and notes hook trust" \
  eval '[ "$status" -eq 0 ] && contains "enabled Codex plugin" "$out" && contains "hook trust" "$out"'

# ====================================================================================================
# 8. codex-hooks.sh setup, and the hint claim.sh prints when it is needed
# ====================================================================================================
setup_home="$work/codex-setup-home"
setup_config="$setup_home/config.toml"
setup_dir="$work/setup-handoff"
run_setup() { # run_setup [env pairs...]: sets out and status
  set +e
  out=$(env CODEX_HOME="$setup_home" ANDERTON_HANDOFF_DIR="$setup_dir" "$@" "$scripts/codex-hooks.sh" setup 2>&1); status=$?
  set -e
}
new_setup_home() { # new_setup_home: config.toml from stdin in an empty home
  rm -rf "$setup_home" "$setup_dir"
  mkdir -p "$setup_home"
  cat > "$setup_config"
}
edits_to() { # edits_to <description> <expected config.toml>: setup succeeds and leaves exactly that, twice over
  local before want=$2
  run_setup
  check "codex-hooks.sh setup $1" eval '[ "$status" -eq 0 ] && [ "$(cat "$setup_config")" = "$want" ]'
  before=$(cat "$setup_config" "$setup_home/hooks.json" | cksum)
  run_setup
  check "and running it again changes nothing ($1)" \
    eval '[ "$status" -eq 0 ] && contains "already enables hooks" "$out" && [ "$(cat "$setup_config" "$setup_home/hooks.json" | cksum)" = "$before" ]'
}
refuses() { # refuses <description> <text> [directory listed]: setup fails with that text and the lines to add, and changes nothing
  local before why=$2 lists=${3:-$setup_dir}
  before=$(cksum < "$setup_config")
  run_setup
  check "codex-hooks.sh setup refuses $1, changing nothing" \
    eval '[ "$status" -eq 1 ] && contains "$why" "$out" && contains "writable_roots = [\"$lists\"]" "$out" &&
      [ "$(cksum < "$setup_config")" = "$before" ] && [ ! -e "$setup_home/hooks.json" ] && [ ! -e "$setup_dir" ]'
}

new_setup_home <<'TOML'
# my settings
model = "example-model" # keep

[features]
hooks = false # off for now
other = true

[sandbox_workspace_write]
network_access = true
writable_roots = [
    # build cache
    "/example/cache", # shared
    '/example/out',
]

[tui]
theme = "dark"
TOML
chmod 0640 "$setup_config"
edits_to "enables hooks and adds the handoff directory, keeping comments, tables and existing roots" "# my settings
model = \"example-model\" # keep

[features]
hooks = true # off for now
other = true

[sandbox_workspace_write]
network_access = true
writable_roots = [
    \"$setup_dir\",
    # build cache
    \"/example/cache\", # shared
    '/example/out',
]

[tui]
theme = \"dark\""
# shellcheck disable=SC2012 # the mode string, which ls prints alike on both systems
check "it keeps the mode of config.toml, makes the handoff directory and registers the guard" \
  eval '[ "$(ls -l "$setup_config" | cut -c1-10)" = "-rw-r-----" ] && [ -d "$setup_dir" ] &&
    env CODEX_HOME="$setup_home" "$scripts/codex-hooks.sh" check --user-only >/dev/null 2>&1'

new_setup_home < /dev/null
rm -f "$setup_config"
edits_to "writes a config.toml where there is none" "[features]
hooks = true

[sandbox_workspace_write]
writable_roots = [\"$setup_dir\"]"

printf '[sandbox_workspace_write]\nwritable_roots = ["/example/cache"]\n[features] # flags' | new_setup_home
edits_to "adds to a one-line list and to a table that ends the file" "[sandbox_workspace_write]
writable_roots = [\"$setup_dir\", \"/example/cache\"]
[features] # flags
hooks = true"

printf '[features]\nhooks = true\n[sandbox_workspace_write]\nwritable_roots = []\n' | new_setup_home
edits_to "adds to an empty list" "[features]
hooks = true
[sandbox_workspace_write]
writable_roots = [\"$setup_dir\"]"

new_setup_home <<'TOML'
notes = """
[features]
hooks = false
writable_roots = []
"""
[features]
hooks = false
TOML
edits_to "leaves lookalike lines inside a string alone" "notes = \"\"\"
[features]
hooks = false
writable_roots = []
\"\"\"
[features]
hooks = true

[sandbox_workspace_write]
writable_roots = [\"$setup_dir\"]"

printf '[features]\nhooks = true\n[sandbox_workspace_write]\nwritable_roots = ["%s"]\n' "$work" | new_setup_home
run_setup
check "codex-hooks.sh setup adds nothing when a listed directory already holds the handoff directory" \
  eval '[ "$status" -eq 0 ] && contains "already enables hooks" "$out"'

printf 'default_permissions = "example"\n' | new_setup_home
run_setup
check "codex-hooks.sh setup says when a named permission profile makes Codex ignore writable_roots" \
  eval '[ "$status" -eq 0 ] && contains "sets default_permissions, and Codex ignores [sandbox_workspace_write]" "$out"'

printf 'sandbox_workspace_write = { writable_roots = ["/example/cache"] }\n[features]\nhooks = true\n' | new_setup_home
refuses "an inline table it cannot edit" "in a form this cannot edit"
printf '[features]\nhooks = true\n[sandbox_workspace_write]\nwritable_roots = [42]\n' | new_setup_home
refuses "a writable_roots that holds something other than paths" "is not a list of paths"
printf '[features\nhooks = true\n' | new_setup_home
refuses "a config.toml that is not valid TOML" "is not valid TOML"
printf '[features]\nhooks = false\n' | new_setup_home
mv "$setup_config" "$setup_home/real.toml"
ln -s real.toml "$setup_config"
refuses "a config.toml that is a symbolic link" "is a symbolic link"
check "and leaves the link in place" [ -L "$setup_config" ]
printf '[features]\nhooks = false\n' | new_setup_home
mkdir -p "$work/no-tomllib"
printf 'raise ImportError("no tomllib")\n' > "$work/no-tomllib/tomllib.py"
export PYTHONPATH="$work/no-tomllib"
refuses "to edit without tomllib" "Python 3.11 or later"
unset PYTHONPATH
before=$(cksum < "$setup_config")
for malformed in '{"hooks":[]}' '{"hooks":{"PreToolUse":["example"]}}' '{"hooks":{"PreToolUse":[{"hooks":["example"]}]}}' \
  '{"hooks":{"PreToolUse":[{"hooks":"invalid"}]}}' '{"hooks":{"PreToolUse":[{"matcher":"Bash"}]}}' '{} {}'; do
  printf '%s\n' "$malformed" > "$setup_home/hooks.json"
  run_setup
  check "codex-hooks.sh setup refuses hooks.json holding $malformed before it changes config.toml" \
    eval '[ "$status" -eq 1 ] && contains "not valid Codex hooks.json" "$out" && [ "$(cksum < "$setup_config")" = "$before" ]'
done
rm -rf "$setup_home/hooks.json" "$setup_dir"
: > "$setup_dir"
run_setup
check "codex-hooks.sh setup refuses a handoff directory that is a file before it changes config.toml" \
  eval '[ "$status" -eq 1 ] && contains "$setup_dir is not a directory" "$out" && [ "$(cksum < "$setup_config")" = "$before" ]'
rm -f "$setup_dir"
ln -s "$setup_home" "$work/linked-setup-home"
for ending in / // /. /.//; do
  run_setup CODEX_HOME="$work/linked-setup-home$ending"
  check "codex-hooks.sh setup refuses a Codex home that is a symbolic link, named with a trailing $ending" \
    eval '[ "$status" -eq 1 ] && contains "is a symbolic link" "$out" && [ "$(cksum < "$setup_config")" = "$before" ] && [ ! -e "$setup_home/hooks.json" ]'
done
plain_dir=$setup_dir
for managed in hooks.json config.toml hooks.json/handoff; do for through in "$setup_home" "$work/linked-setup-home"; do
  run_setup ANDERTON_HANDOFF_DIR="$through/$managed"
  check "codex-hooks.sh setup refuses the handoff directory ${through##*/}/$managed, changing nothing" \
    eval '[ "$status" -eq 1 ] && contains "a file setup manages" "$out" && [ "$(cksum < "$setup_config")" = "$before" ] && [ ! -e "$setup_home/hooks.json" ]'
done; done
run_setup CODEX_HOME="$work/no-codex-home" ANDERTON_HANDOFF_DIR="$work/no-codex-home/config.toml"
check "and makes no Codex home for one that would be config.toml" \
  eval '[ "$status" -eq 1 ] && contains "a file setup manages" "$out" && [ ! -e "$work/no-codex-home" ]'
# Paths the system refuses, which realpath alone would accept.
mkdir "$work/sealed" "$work/linked"
chmod 0600 "$work/sealed"
: > "$work/file"
ln -s "$work/linked" "$work/link-1"
for n in $(seq 2 41); do ln -s "$work/link-$((n - 1))" "$work/link-$n"; done
rm -f "$setup_home/hooks.json"
while IFS='|' read -r name reason leads; do
  setup_dir="$work/$name"
  refuses "$name" "since $setup_dir could not be created ($reason)" "$work/$leads"
done <<'EOF'
sealed/store|Permission denied|sealed/store
link-41|Too many levels of symbolic links|linked
link-41/store|Too many levels of symbolic links|linked/store
file/store|Not a directory|file/store
file/.|Not a directory|file
EOF
chmod 0700 "$work/sealed"
for mode in 0500 0600; do
  chmod "$mode" "$work/sealed"
  run_setup ANDERTON_HANDOFF_DIR="$work/sealed"
  check "codex-hooks.sh setup refuses an existing handoff directory of mode $mode, changing nothing" \
    eval '[ "$status" -eq 1 ] && contains "since $work/sealed is not writable" "$out" && [ "$(cksum < "$setup_config")" = "$before" ] && [ ! -e "$setup_home/hooks.json" ]'
done
chmod 0700 "$work/sealed"
check "and makes nothing where they lead" eval '[ -z "$(ls -A "$work/sealed")" ] && [ -z "$(ls -A "$work/linked")" ]'
setup_dir=$plain_dir

# claim.sh from a Codex thread, with codex-worker.py standing in for the Codex daemon.
hint_scripts="$work/hint/scripts"
hint_repo="$work/hint/repo"
mkdir -p "$work/hint" "$hint_repo"
cp -R "$scripts" "$hint_scripts"
cat > "$hint_scripts/codex-worker.py" <<'STUB'
#!/usr/bin/env bash
case $1 in
  identity) jq -cn --arg id "$3" --arg dir "$HINT_REPO" '{id: $id, dir: $dir, name: "example-codex"}' ;;
  claim-state) echo live ;;
  *) ;;
esac
STUB
git -C "$hint_repo" init -q
git -C "$hint_repo" -c user.name=Example -c user.email=example@example.invalid commit -q --allow-empty -m seed
hint_claim() { # hint_claim [claim.sh args...]: sets out and status
  set +e
  out=$(cd "$hint_repo" && env CODEX_THREAD_ID=00000000-0000-7000-8000-000000000909 HINT_REPO="$hint_repo" CODEX_HOME="$setup_home" \
    ANDERTON_HANDOFF_DIR="$setup_dir" "$hint_scripts/claim.sh" "$@" 2>&1); status=$?
  set -e
}
printf '[features]\nhooks = true\n\n[sandbox_workspace_write]\nwritable_roots = ["/example/cache"]\n' | new_setup_home
before=$(cksum < "$setup_config")
hint_claim
check "a Codex claim names the writable_roots entry and codex-hooks.sh setup when the handoff directory is not listed" \
  eval '[ "$status" -eq 0 ] && contains "claimed by Codex thread" "$out" && contains "$setup_dir is not in writable_roots in $setup_config" "$out" &&
    contains "[sandbox_workspace_write]" "$out" && contains "writable_roots = [\"$setup_dir\"]" "$out" && contains "CODEX_HOME=$setup_home ANDERTON_HANDOFF_DIR=$setup_dir $hint_scripts/codex-hooks.sh setup" "$out"'
check "and leaves config.toml alone" [ "$(cksum < "$setup_config")" = "$before" ]
hint_claim --rebind
check "a rebind does not repeat the hint" eval '[ "$status" -eq 0 ] && ! contains "writable_roots" "$out"'
run_setup
hint_claim
check "after codex-hooks.sh setup a Codex claim prints no hint" eval '[ "$status" -eq 0 ] && ! contains "writable_roots" "$out"'
chmod 0500 "$setup_dir"
hint_claim
check "a listed handoff directory that is not writable gets the hint too" \
  eval '[ "$status" -eq 0 ] && contains "but not writable here" "$out" && contains "writable_roots = [\"$setup_dir\"]" "$out" && contains "codex-hooks.sh setup" "$out"'
chmod 0700 "$setup_dir"

printf '[features]\nhooks = true\n[example]\nother = "%s"\n' "$setup_dir" | new_setup_home
mkdir -p "$setup_dir"
set +e
env PYTHONPATH="$work/no-tomllib" python3 -B "$scripts/codex_config.py" listed "$setup_config" "$setup_dir" >/dev/null 2>&1; status=$?
set -e
check "without tomllib, the handoff directory under another setting does not count as listed" [ "$status" -eq 2 ]
export PYTHONPATH="$work/no-tomllib"
hint_claim
unset PYTHONPATH
check "and a Codex claim says it could not look, with the entry to add" \
  eval '[ "$status" -eq 0 ] && contains "claimed by Codex thread" "$out" && contains "could not be looked up in writable_roots" "$out" && contains "writable_roots = [\"$setup_dir\"]" "$out"'

mkdir -p "$work/real/deep"
ln -s "$work/real/deep" "$work/alias"
setup_dir="$work/alias/store"
printf '[features]\nhooks = true\n' > "$setup_config"
run_setup
check "codex-hooks.sh setup lists the directory a symbolic link leads to, and makes it" \
  eval '[ "$status" -eq 0 ] && contains "writable_roots = [\"$work/real/deep/store\"]" "$(cat "$setup_config")" && [ -d "$work/real/deep/store" ]'
hint_claim
check "and a Codex claim that names it through the link prints no hint" \
  eval '[ "$status" -eq 0 ] && contains "Run handoff.sh show." "$out" && ! contains "writable_roots" "$out"'

# A listed path the system refuses gets the hint, though realpath finds a writable directory there.
setup_dir="$work/link-41"
printf '[features]\nhooks = true\n[sandbox_workspace_write]\nwritable_roots = ["%s"]\n' "$work/linked" > "$setup_config"
hint_claim
check "a listed handoff directory behind too many symbolic links gets the hint as not writable" \
  eval '[ "$status" -eq 0 ] && contains "but not writable here" "$out"'

# ".." is refused wherever it leads.
printf '[features]\nhooks = false\n[sandbox_workspace_write]\nwritable_roots = ["%s", "%s"]\n' "$work/real/store" "$work/store" > "$setup_config"
rm -f "$setup_home/hooks.json"
before=$(cksum < "$setup_config")
for dotted in alias/../store file/../store sealed/../store alias/../missing/../store store/..; do
  setup_dir="$work/$dotted"
  chmod 0600 "$work/sealed"
  run_setup
  chmod 0700 "$work/sealed"
  check "codex-hooks.sh setup refuses the handoff directory $dotted, changing nothing" \
    eval '[ "$status" -eq 1 ] && contains "$setup_dir holds \"..\"" "$out" && [ "$(cksum < "$setup_config")" = "$before" ] &&
      [ ! -e "$setup_home/hooks.json" ] && [ ! -e "$work/real/store" ] && [ ! -e "$work/real/missing" ] && [ ! -e "$work/store" ]'
  set +e
  out=$(python3 -B "$scripts/codex_config.py" listed "$setup_config" "$setup_dir" 2>/dev/null); status=$?
  set -e
  check "and its lookup answers that it cannot tell" eval '[ "$status" -eq 2 ] && [ -z "$out" ]'
done
run_setup CODEX_HOME="$work/alias/../codex" ANDERTON_HANDOFF_DIR="$plain_dir"
check "codex-hooks.sh setup refuses a Codex home that holds .., making none" \
  eval '[ "$status" -eq 1 ] && contains "holds \"..\"" "$out" && [ ! -e "$work/real/codex" ] && [ "$(cksum < "$setup_config")" = "$before" ]'
setup_dir="$work/alias/../store"
hint_claim
check "a Codex claim stands with a handoff directory that holds .., with the reason and no entry to add" \
  eval '[ "$status" -eq 0 ] && contains "claimed by Codex thread" "$out" && contains "$setup_dir holds \"..\"" "$out" &&
    contains "could not be looked up for Codex" "$out" && ! contains "writable_roots = " "$out"'

if [ "$failures" -gt 0 ]; then
  echo "$failures command-guard check(s) failed"
  exit 1
fi
echo "command-guard: ok"
