#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # check runs its eval strings later, so they must not expand here, and they read what is set for them
# Anderton roles with no live holder: where role-message.sh sends to them, and how waiting.sh says to retire them, with
# Claude sessions standing in for holders.
# Runs under macOS's bash 3.2 as well as Linux: bash test/roles.test.sh
set -euo pipefail
# A session and process group of its own, so every process this test starts is found at its end: by its process group,
# which a process left running when its parent ends keeps, or, for a watch, which starts a session of its own, by the
# test's folder in its command line.
if [ "$(python3 -c 'import os; print(os.getsid(0))')" != "$$" ] && [ -z "${ANDERTON_TEST_SETSID:-}" ]; then
  exec env ANDERTON_TEST_SETSID=1 python3 -c 'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "$BASH" "$0" "$@"
fi

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-roles.XXXXXX")
work=$(cd "$work" && pwd -P)
sleepers=""
# The processes this test started that still run: those in its process group, and those whose command line names its
# folder. The folder comes in through the environment, so the search does not find itself; what the search itself starts
# has ended by the time each is checked.
test_processes() {
  local found p me
  # The shell this runs in, a subshell when its output is captured; bash 3.2 has no BASHPID.
  me=$(exec sh -c 'echo $PPID')
  found=$(ps -eo pid=,pgid=,stat=,args= | T="$work/" S="$$" awk '$3 !~ /^Z/ && ($2 == ENVIRON["S"] || index($0, ENVIRON["T"])) { print $1 }')
  for p in $found; do
    if [ "$p" != "$$" ] && [ "$p" != "$me" ] && kill -0 "$p" 2>/dev/null; then printf '%s\n' "$p"; fi
  done
}
cleanup() {
  local status=$? left _
  for p in $sleepers; do
    kill "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  for _ in $(seq 1 50); do
    left=$(test_processes)
    [ -n "$left" ] || break
    sleep 0.1
  done
  if [ -n "$left" ]; then
    # shellcheck disable=SC2086 # one pid per word
    echo "FAIL processes this test started outlived it: $(ps -o pid=,ppid=,pgid=,stat=,args= -p "$(printf '%s,' $left | sed 's/,$//')" 2>/dev/null | cut -c1-160)"
    # shellcheck disable=SC2086 # one pid per word
    kill -KILL $left 2>/dev/null || true
    status=1
  fi
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT
export CLAUDE_CONFIG_DIR="$work/claude" ANDERTON_HANDOFF_DIR="$work/handoff" ANDERTON_CODEX_ACCOUNTS="$work/no-codex-accounts"
unset CLAUDE_PID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID HERDR_ENV HERDR_WORKSPACE_ID HERDR_PANE_ID HERDR_TAB_ID HERDR_SOCKET_PATH TMUX \
  ANTIGRAVITY_CONVERSATION_ID ANDERTON_AGY_SESSION ANDERTON_AGY_SANDBOXED ANDERTON_EVENT_COMMAND ANDERTON_LOST_GRACE
mkdir -p "$CLAUDE_CONFIG_DIR/sessions" "$work/bin" "$work/repo"
# A claude CLI that lists no sessions, so nothing here reaches this machine's own.
printf '#!/usr/bin/env bash\n[ "$1" != agents ] || echo "[]"\n' > "$work/bin/claude"
chmod +x "$work/bin/claude"
export PATH="$work/bin:$PATH"
repo="$work/repo"
git -C "$repo" init -q

failures=0
check() { # check <description> <command...>
  local what=$1
  shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what"; failures=$((failures + 1)); fi
}
contains() { grep -qF -- "$1" <<EOF
$out
EOF
}
now_ms=$(($(date +%s) * 1000))
spawn() { # spawn: sets $pid to a process that runs until it is ended or the test ends
  sleep 3600 >/dev/null 2>&1 &
  pid=$!
  sleepers="$sleepers $pid"
}
end() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }
session() { # session <pid> <session id> <name>: a live Claude Code session in the repository
  printf '{"pid":%s,"startedAt":%s,"sessionId":"%s","cwd":"%s","name":"%s","kind":"interactive"}\n' \
    "$1" "$now_ms" "$2" "$repo" "$3" > "$CLAUDE_CONFIG_DIR/sessions/$1.json"
}
claim() { # claim <pid> <session id> [claim.sh args...]: that session claims; sets $out and $status
  local p=$1 id=$2
  shift 2
  set +e
  out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID="$id" CLAUDE_PID="$p" "$scripts/claim.sh" "$@" 2>&1)
  status=$?
  set -e
}
lib() { bash -c '. "$1/session-lib.sh" && shift && "$@"' lib "$scripts" "$@"; }

# role-message.sh sends only to the mailbox of the role the claim is. A claim whose scope cannot be read is refused, never
# sent to the repository's mailbox.
spawn; sender=$pid; session "$sender" sender-1 sender
claim "$sender" sender-1 --project sender
spawn; addressee=$pid; session "$addressee" addressee-1 addressee
claim "$addressee" addressee-1 --project addressee
addressee_claim=$(lib holder_path "$repo" addressee)
jq 'del(.scope)' "$addressee_claim" > "$work/claim.tmp" && mv "$work/claim.tmp" "$addressee_claim"
set +e
out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/role-message.sh" --to addressee \
  'QUESTION: Example question for a project role.' 2>&1)
status=$?
set -e
repository_mailbox=$(lib mailbox_dir "$repo" "")
check "a message to a project role whose claim names no scope is refused, not put in the repository's mailbox" eval '
  [ "$status" -ne 0 ] && ! grep -qsF "Example question for a project role." "$repository_mailbox"/[0-9]*.json'

# Asking a script how to use it sends nothing: -h and --help print the usage, and a message that is only an option, or
# empty, is refused. A message that starts with a dash goes after --.
spawn; helpee=$pid; session "$helpee" helpee-1 helpee
claim "$helpee" helpee-1 --project helpee
helpee_mailbox=$(lib mailbox_dir "$repo" helpee)
send_as_sender() { (cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/role-message.sh" "$@"); }
for flag in --help -h; do
  set +e
  out=$(send_as_sender "$flag" 2>/dev/null)
  status=$?
  set -e
  check "role-message.sh $flag, its only argument, prints its usage and exits 0" eval '[ "$status" -eq 0 ] && contains "usage: role-message.sh"'
  set +e
  out=$(send_as_sender --to helpee "$flag" 2>&1 >/dev/null)
  status=$?
  set -e
  check "after an address, $flag is a message that is only an option, and is refused" eval '[ "$status" -eq 2 ] && contains "usage: role-message.sh"'
done
for body in --verbose -x '' '   ' ' --help '; do
  set +e
  out=$(send_as_sender --to helpee "$body" 2>&1 >/dev/null)
  status=$?
  set -e
  check "role-message.sh refuses the message '$body' with its usage" eval '[ "$status" -eq 2 ] && contains "usage: role-message.sh"'
done
check "and none of those reached the role's mailbox" eval '! ls "$helpee_mailbox"/[0-9]*.json >/dev/null 2>&1'
set +e
out=$(send_as_sender --to helpee -- '-- Example: a message that starts with dashes.' 2>&1)
status=$?
set -e
check "a message that starts with a dash is sent after --" eval '[ "$status" -eq 0 ] &&
  grep -qF -- "-- Example: a message that starts with dashes." "$helpee_mailbox"/[0-9]*.json'
set +e
out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/prompt.sh" --help 2>/dev/null)
status=$?
set -e
check "prompt.sh --help prints its usage, not a search for a session named --help" eval '[ "$status" -eq 0 ] && contains "usage: prompt.sh"'
# No path names a session with a leading dash: spawn.sh and adopt.sh refuse to make one, and prompt.sh refuses to look one up.
for argv in "spawn.sh --effort high -example" "adopt.sh -example" "adopt.sh --provider codex -example example-thread" "prompt.sh -example" "prompt.sh --help yes example-fingerprint"; do
  set +e
  # shellcheck disable=SC2086 # one argument per word, as typed
  out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts"/$argv 2>&1 </dev/null)
  status=$?
  set -e
  check "$argv refuses a dash-led session name with the usage" eval '[ "$status" -eq 2 ] && contains "usage: ${argv%% *}"'
done
set +e
out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/worker.sh" message example-worker --help 2>&1)
status=$?
set -e
check "worker.sh message refuses a direction that is only an option" eval '[ "$status" -eq 2 ] && contains "usage: worker.sh"'
for direction in ' --help ' '   ' ''; do
  set +e
  out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/worker.sh" message example-worker "$direction" 2>&1)
  status=$?
  set -e
  check "worker.sh message refuses the direction '$direction'" eval '[ "$status" -eq 2 ] && contains "usage: worker.sh"'
done
set +e
out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/worker.sh" message example-worker -- --help 2>&1)
status=$?
set -e
check "worker.sh message takes a dash-led direction after --, going on to look up the worker" eval '[ "$status" -ne 2 ] && ! contains "usage: worker.sh"'
set +e
out=$(send_as_sender --project --help 'Example: a project named --help is still addressable.' 2>&1)
status=$?
set -e
check "a project named --help is still parsed as a scope, not a help request" eval '! contains "usage: role-message.sh"'

# A project may be named "repository": waiting.sh's release command for it names the project, not the repository's role.
spawn; named=$pid; session "$named" named-1 named
claim "$named" named-1 --project repository
end "$named"
out=$(cd "$repo" && "$scripts/waiting.sh" 2>&1) || true
check "the release command waiting.sh prints for a project named repository names it with --project" \
  contains "release.sh --root $repo --project repository '<reason>'"

# One judgment of whether a role has a holder (role_liveness): a read that fails or cannot be resolved is unknown, and
# unknown is never released or displaced.
spawn; resumed_old=$pid; session "$resumed_old" resumed-1 resumed
claim "$resumed_old" resumed-1 --project resumed
resumed_claim=$(lib holder_path "$repo" resumed)
end "$resumed_old"
rm -f "$CLAUDE_CONFIG_DIR/sessions/$resumed_old.json"
# claude --resume: the same session, registered under a new process, before its first turn's end rebinds the claim.
spawn; resumed_new=$pid; session "$resumed_new" resumed-1 resumed
spawn; intruder=$pid; session "$intruder" intruder-1 intruder
claim "$intruder" intruder-1 --project resumed
check "a Claude session resumed in another process holds its role: another session cannot claim it" eval '[ "$status" -eq 3 ] &&
  [ "$(jq -r .sessionId "$resumed_claim")" = resumed-1 ]'
set +e
out=$(cd "$repo" && "$scripts/release.sh" --root "$repo" --project resumed 'Example.' 2>&1)
status=$?
set -e
check "nor can release.sh retire it" eval '[ "$status" -eq 3 ] && [ -f "$resumed_claim" ]'
# A failed read of the matching entry's process start leaves it unknown, never vacant: a ps that cannot say how long the
# process has run.
mkdir -p "$work/no-etime"
printf '#!/bin/sh\ncase " $* " in *" etime= "*) exit 0 ;; esac\nexec /bin/ps "$@"\n' > "$work/no-etime/ps"
chmod +x "$work/no-etime/ps"
liveness=$(PATH="$work/no-etime:$PATH" lib role_liveness "$resumed_claim")
check "a matching entry whose process start cannot be read leaves the holder unknown, naming that entry" eval '
  case $liveness in "unknown: registry entry $CLAUDE_CONFIG_DIR/sessions/$resumed_new.json names this session"*) true ;; *) false ;; esac'
# A read that fails once and then succeeds is still unknown: the one read compared with the registry failed, and a
# later read is never taken for vacant. Here only the first read of the resumed process's start fails.
mkdir -p "$work/flaky"
printf '#!/bin/sh\ncase " $* " in *" etime= -p %s "*) if [ ! -e %s ]; then : > %s; exit 0; fi ;; esac\nexec /bin/ps "$@"\n' \
  "$resumed_new" "$work/flaky/failed-once" "$work/flaky/failed-once" > "$work/flaky/ps"
chmod +x "$work/flaky/ps"
set +e
out=$(cd "$repo" && PATH="$work/flaky:$PATH" "$scripts/release.sh" --root "$repo" --project resumed 'Example.' 2>&1)
status=$?
set -e
check "a resumed holder whose start fails to read once is not released" eval '[ -e "$work/flaky/failed-once" ] &&
  [ "$status" -eq 3 ] && contains "liveness: unknown" && [ -f "$resumed_claim" ]'
# Its registry entry unreadable while its process runs: whether it is that resume cannot be told, and the refusal names
# the file and what to do.
printf 'not json' > "$CLAUDE_CONFIG_DIR/sessions/$resumed_new.json"
check "with the resumed process's registry entry unreadable, the holder is unknown" eval '
  case $(lib role_liveness "$resumed_claim") in "unknown: registry entry $CLAUDE_CONFIG_DIR/sessions/$resumed_new.json cannot be read"*) true ;; *) false ;; esac'
claim "$intruder" intruder-1 --project resumed
check "and another session still cannot claim it, told which file and what to do" eval '[ "$status" -eq 3 ] && contains "liveness: unknown" &&
  contains "$CLAUDE_CONFIG_DIR/sessions/$resumed_new.json cannot be read" && contains "Resolve that, then claim again"'
set +e
out=$(cd "$repo" && "$scripts/release.sh" --root "$repo" --project resumed 'Example.' 2>&1)
status=$?
set -e
check "nor release.sh retire it" eval '[ "$status" -eq 3 ] && contains "liveness: unknown" && contains "Resolve what that names" &&
  [ -f "$resumed_claim" ]'
end "$resumed_new"
check "an unreadable entry whose process has ended registers no one: the role is vacant" eval '
  [ -f "$CLAUDE_CONFIG_DIR/sessions/$resumed_new.json" ] && [ "$(lib role_liveness "$resumed_claim")" = vacant ]'
rm -f "$CLAUDE_CONFIG_DIR/sessions/$resumed_new.json"
jq '.pid = null' "$resumed_claim" > "$work/claim.tmp" && mv "$work/claim.tmp" "$resumed_claim"
check "and a claim that names no process is unknown" eval '
  case $(lib role_liveness "$resumed_claim") in "unknown: the claim "*" names no process") true ;; *) false ;; esac'

# release.sh keeps a message an earlier version's sender left in the claim itself, in the role's mailbox, and records why
# the role was retired in the retired claim.
spawn; slotted=$pid; session "$slotted" slotted-1 slotted
claim "$slotted" slotted-1 --project slotted
slotted_claim=$(lib holder_path "$repo" slotted)
slotted_id=$(jq -r .claimId "$slotted_claim")
jq '.peerMessage = {id: "slot-0001", from: "example-peer", text: "QUESTION: Example kept in the claim."}' "$slotted_claim" > "$work/claim.tmp" &&
  mv "$work/claim.tmp" "$slotted_claim"
end "$slotted"
set +e
out=$(cd "$repo" && "$scripts/release.sh" --root "$repo" --project slotted 'Example: done.' 2>&1)
status=$?
set -e
slotted_mailbox=$(lib mailbox_dir "$repo" slotted)
check "release.sh moves a message waiting in the claim into the role's mailbox before it retires the role" eval '[ "$status" -eq 0 ] &&
  [ ! -e "$slotted_claim" ] && grep -qF "Example kept in the claim." "$slotted_mailbox"/[0-9]*-slot-0001.json'
check "and the retired claim says why" eval '[ "$(jq -r .released.reason "$CLAUDE_CONFIG_DIR/anderton/released/$(basename "$slotted_claim" .json).$slotted_id.json")" = "Example: done." ]'

# role-message.sh sends a project's message to that project's claim in the caller's repository whenever one exists: one
# that cannot be read or names no project is refused, never passed over for the same project elsewhere.
other_repo="$work/other-repo"
mkdir -p "$other_repo"
git -C "$other_repo" init -q
spawn; elsewhere=$pid
printf '{"pid":%s,"startedAt":%s,"sessionId":"elsewhere-1","cwd":"%s","name":"elsewhere","kind":"interactive"}\n' \
  "$elsewhere" "$now_ms" "$other_repo" > "$CLAUDE_CONFIG_DIR/sessions/$elsewhere.json"
(cd "$other_repo" && env CLAUDE_CODE_SESSION_ID=elsewhere-1 CLAUDE_PID="$elsewhere" "$scripts/claim.sh" --project shared >/dev/null 2>&1)
spawn; local_holder=$pid; session "$local_holder" local-1 local-shared
claim "$local_holder" local-1 --project shared
shared_claim=$(lib holder_path "$repo" shared)
jq 'del(.scope)' "$shared_claim" > "$work/claim.tmp" && mv "$work/claim.tmp" "$shared_claim"
set +e
out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/role-message.sh" --project shared \
  'QUESTION: Example for the local project only.' 2>&1)
status=$?
set -e
check "a message to a project whose local claim names no project is refused, not sent to that project elsewhere" eval '
  [ "$status" -ne 0 ] && contains "does not name that project" &&
  ! grep -qsF "Example for the local project only." "$(lib mailbox_dir "$other_repo" shared)"/[0-9]*.json'
rm -f "$shared_claim"
set +e
out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/role-message.sh" --project shared   'QUESTION: Example with no such role here.' 2>&1)
status=$?
set -e
check "a project with no claim in the caller's repository fails closed, never reaching another repository's" eval '
  [ "$status" -ne 0 ] && contains "No such role here ($repo); pass --root <path> to reach another repository." &&
  ! grep -qsF "Example with no such role here." "$(lib mailbox_dir "$other_repo" shared)"/[0-9]*.json'
set +e
out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/role-message.sh" --to elsewhere   'QUESTION: Example by name, with no such role here.' 2>&1)
status=$?
set -e
check "and so does a name that only another repository's role has" eval '[ "$status" -ne 0 ] && contains "pass --root" &&
  ! grep -qsF "Example by name" "$(lib mailbox_dir "$other_repo" shared)"/[0-9]*.json'
set +e
out=$(cd "$repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/role-message.sh" --root "$other_repo" \
  --project shared 'QUESTION: Example sent there on purpose.' 2>&1)
status=$?
set -e
check "while --root reaches it" eval '[ "$status" -eq 0 ] &&
  grep -qsF "Example sent there on purpose." "$(lib mailbox_dir "$other_repo" shared)"/[0-9]*.json'
# A sender whose claim's repository cannot be read, for a moment, sends nothing rather than guess it from where it runs.
sender_claim=$(lib holder_path "$repo" sender)
mkdir -p "$work/jq-root-fails"
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = %s ] && case " $* " in *".root | select"*) exit 5 ;; esac; done\nexec %s "$@"\n' \
  "$sender_claim" "$(command -v jq)" > "$work/jq-root-fails/jq"
chmod +x "$work/jq-root-fails/jq"
queued_before=$(find "$CLAUDE_CONFIG_DIR/anderton/mailbox" -name '[0-9]*.json' | wc -l | tr -d ' ')
set +e
out=$(cd "$repo" && env PATH="$work/jq-root-fails:$PATH" CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" \
  "$scripts/role-message.sh" --project dup 'QUESTION: Example that must not be queued.' 2>&1)
status=$?
set -e
check "a sender whose claim's repository cannot be read is refused, and nothing is queued" eval '[ "$status" -ne 0 ] &&
  contains "the repository of this session'"'"'s claim ($sender_claim) cannot be read" &&
  [ "$(find "$CLAUDE_CONFIG_DIR/anderton/mailbox" -name "[0-9]*.json" | wc -l | tr -d " ")" = "$queued_before" ]'
# The sender's repository is its claim's, wherever it runs the command: from another repository with the same project,
# its message still goes to its own repository's.
spawn; dup_here=$pid; session "$dup_here" dup-here-1 dup-here
claim "$dup_here" dup-here-1 --project dup
spawn; dup_there=$pid
printf '{"pid":%s,"startedAt":%s,"sessionId":"dup-there-1","cwd":"%s","name":"dup-there","kind":"interactive"}\n' \
  "$dup_there" "$now_ms" "$other_repo" > "$CLAUDE_CONFIG_DIR/sessions/$dup_there.json"
(cd "$other_repo" && env CLAUDE_CODE_SESSION_ID=dup-there-1 CLAUDE_PID="$dup_there" "$scripts/claim.sh" --project dup >/dev/null 2>&1)
jq --arg cwd "$other_repo" '.cwd = $cwd' "$CLAUDE_CONFIG_DIR/sessions/$sender.json" > "$work/reg.tmp" &&
  mv "$work/reg.tmp" "$CLAUDE_CONFIG_DIR/sessions/$sender.json"
set +e
out=$(cd "$other_repo" && env CLAUDE_CODE_SESSION_ID=sender-1 CLAUDE_PID="$sender" "$scripts/role-message.sh" --project dup \
  'QUESTION: Example for the sender own repository.' 2>&1)
status=$?
set -e
session "$sender" sender-1 sender
check "an Anderton running from another repository reaches its own repository's role, not that repository's" eval '
  [ "$status" -eq 0 ] && grep -qsF "Example for the sender own repository." "$(lib mailbox_dir "$repo" dup)"/[0-9]*.json &&
  ! grep -qsF "Example for the sender own repository." "$(lib mailbox_dir "$other_repo" dup)"/[0-9]*.json'

if [ "$failures" -gt 0 ]; then
  echo "$failures roles check(s) failed"
  exit 1
fi
echo "All roles checks passed."