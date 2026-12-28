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
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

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
mkdir -p "$work/no-python"
printf '#!/bin/sh\nexit 1\n' > "$work/no-python/python3"
chmod +x "$work/no-python/python3"
set +e
out=$(PATH="$work/no-python:$PATH" send_as_sender --to helpee 'QUESTION: Example sent while python3 fails.' 2>&1)
status=$?
set -e
check "role-message.sh says a message it cannot stamp was not sent" eval '[ "$status" -eq 1 ] && contains "Not sent: python3 failed" && ! contains "Queued"'
check "and leaves nothing of it in the mailbox" eval '! grep -rqsF "Example sent while python3 fails." "$helpee_mailbox"'
set +e
out=$(send_as_sender --to helpee -- '-- Example: a message that starts with dashes.' 2>&1)
status=$?
set -e
check "a message that starts with a dash is sent after --" eval '[ "$status" -eq 0 ] &&
  grep -qF -- "-- Example: a message that starts with dashes." "$helpee_mailbox"/[0-9]*.json'
# spawn.sh and adopt.sh never make a session whose name starts with a dash.
for argv in "spawn.sh --effort high -example" "adopt.sh -example" "adopt.sh --provider codex -example example-thread"; do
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
check "a process's parent and age are what ps says" eval '
  [ "$(lib proc_parent "$resumed_new")" = "$(ps -o ppid= -p "$resumed_new" | tr -d " ")" ] &&
  apart=$(($(lib proc_age "$resumed_new") - $(ANDERTON_PROCESS_TABLE=ps lib proc_age "$resumed_new"))) && [ "${apart#-}" -le 2 ]'
# A failed read of the matching entry's process start leaves it unknown, never vacant: a ps that cannot say how long the
# process has run.
mkdir -p "$work/no-etime"
printf '#!/bin/sh\ncase " $* " in *" etime= "*) exit 0 ;; esac\nexec /bin/ps "$@"\n' > "$work/no-etime/ps"
chmod +x "$work/no-etime/ps"
liveness=$(PATH="$work/no-etime:$PATH" ANDERTON_PROCESS_TABLE=ps lib role_liveness "$resumed_claim")
check "a matching entry whose process start cannot be read leaves the holder unknown, naming that entry" eval '
  case $liveness in "unknown: registry entry $CLAUDE_CONFIG_DIR/sessions/$resumed_new.json names this session"*) true ;; *) false ;; esac'
# A read that fails once and then succeeds is still unknown: the one read compared with the registry failed, and a
# later read is never taken for vacant. Here only the first read of the resumed process's start fails.
mkdir -p "$work/flaky"
printf '#!/bin/sh\ncase " $* " in *" etime= -p %s "*) if [ ! -e %s ]; then : > %s; exit 0; fi ;; esac\nexec /bin/ps "$@"\n' \
  "$resumed_new" "$work/flaky/failed-once" "$work/flaky/failed-once" > "$work/flaky/ps"
chmod +x "$work/flaky/ps"
set +e
out=$(cd "$repo" && PATH="$work/flaky:$PATH" ANDERTON_PROCESS_TABLE=ps "$scripts/release.sh" --root "$repo" --project resumed 'Example.' 2>&1)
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

# Ownership routing: a probe line keyed to an item goes to the narrowest live role that owns it, by the repository's
# maps: the project that lists it, then the scope above it, then the repository's role. Nothing is dropped.
routed="$work/routed"
mkdir -p "$routed" "$work/projects/rocket" "$work/projects/comet"
git -C "$routed" init -q
rsession() { # rsession <pid> <session id> <name>: a live Claude Code session in the routed repository
  printf '{"pid":%s,"startedAt":%s,"sessionId":"%s","cwd":"%s","name":"%s","kind":"interactive"}\n' \
    "$1" "$now_ms" "$2" "$routed" "$3" > "$CLAUDE_CONFIG_DIR/sessions/$1.json"
}
rclaim() { # rclaim <pid> <session id> [claim.sh args...]
  local p=$1 id=$2
  shift 2
  (cd "$routed" && env CLAUDE_CODE_SESSION_ID="$id" CLAUDE_PID="$p" "$scripts/claim.sh" "$@" >/dev/null 2>&1)
}
spawn; r_repo=$pid; rsession "$r_repo" r-repo-1 r-repo; rclaim "$r_repo" r-repo-1
spawn; r_group=$pid; rsession "$r_group" r-group-1 r-group; rclaim "$r_group" r-group-1 --project workgroup:example
spawn; r_rocket=$pid; rsession "$r_rocket" r-rocket-1 r-rocket; rclaim "$r_rocket" r-rocket-1 --project workgroup:example/rocket
spawn; r_other=$pid; rsession "$r_other" r-other-1 r-other; rclaim "$r_other" r-other-1 --project workgroup:example/other
group_claim=$(lib holder_path "$routed" workgroup:example)
other_claim=$(lib holder_path "$routed" workgroup:example/other)
rocket_mailbox=$(lib mailbox_dir "$routed" workgroup:example/rocket)
group_mailbox=$(lib mailbox_dir "$routed" workgroup:example)
repo_mailbox=$(lib mailbox_dir "$routed" "")
printf -- '- slack:C0EXAMPLE1:1700000000.000100  the rocket launch thread\n' > "$work/projects/rocket/PROJECT.md"
printf 'Nothing listed yet.\n' > "$work/projects/comet/PROJECT.md"
jq -n --arg root "$routed" --arg files "$work/projects/*/PROJECT.md" '{($root): [{scope: "workgroup:example/{dir}", files: $files}]}' \
  > "$CLAUDE_CONFIG_DIR/anderton/owners.json"
# A card copy names its source thread by a link to one reply in it, HTML-escaped the way Slack returns message text.
card='[key https://example.slack.com/archives/C0EXAMPLE1/p1700000000000200?thread_ts=1700000000.000100&amp;cid=C0EXAMPLE1] [slack] Example card copy'
route_as() { # route_as <claim> <lines...>: routes those lines as that role's probe output; sets $out (stdout and stderr)
  # and $status
  local c=$1
  shift
  set +e
  out=$(printf '%s\n' "example probe:" "$@" | "$scripts/owner.sh" --route "$c" 2>&1)
  status=$?
  set -e
}
in_mailbox() { grep -qsF -- "$2" "$1"/[0-9]*.json; }

route_as "$group_claim" "$card" '[slack] Example item with no key'
check "a workgroup probe line keyed to a thread a live project's map lists goes to that project's mailbox, not the workgroup's" eval '
  [ "$status" -eq 0 ] && ! contains "Example card copy" && contains "Example item with no key" && contains "example probe:" &&
  in_mailbox "$rocket_mailbox" "Example card copy" && jq -se "map(select(.text | contains(\"Example card copy\")))[0].probe == \"owner\"" "$rocket_mailbox"/[0-9]*.json >/dev/null'

# The watch routes its probe's lines: one another role owns goes to that role's mailbox, never wakes this holder, and
# its bookmark still moves, since the item has been handed on.
cat > "$work/keyed-probe.sh" <<FAKE
#!/usr/bin/env bash
echo 1 > "\$ANDERTON_PROBE_STAGE/n"
echo "example probe:"
echo '[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example watched card copy'
FAKE
chmod +x "$work/keyed-probe.sh"
rclaim "$r_group" r-group-1 --project workgroup:example --probe "$work/keyed-probe.sh" --probe-every 10
printf '{"session_id":"r-group-1","cwd":"%s","hook_event_name":"Stop"}' "$routed" | "$scripts/watch.sh" > "$work/keyed.out" 2>&1 &
keyed_watch=$!
sleepers="$sleepers $keyed_watch"
for _ in $(seq 1 150); do
  [ ! -s "${group_claim%.json}.probe/bookmarks/n" ] || break
  sleep 0.1
done
sleep 1
keyed_alive=""
if kill -0 "$keyed_watch" 2>/dev/null; then keyed_alive=1; fi
# Its tick's sleep would outlive it, so it ends after the watch.
keyed_children=$(pgrep -P "$keyed_watch" || true)
end "$keyed_watch"
# shellcheck disable=SC2086 # one pid per word
[ -z "$keyed_children" ] || kill $keyed_children 2>/dev/null || true
out=$(cat "$work/keyed.out")
check "the watch puts a probe line another role owns in that role's mailbox, wakes no one with it, and moves the bookmark" eval '
  [ -n "$keyed_alive" ] && [ -z "$out" ] && in_mailbox "$rocket_mailbox" "Example watched card copy" &&
  [ "$(cat "${group_claim%.json}.probe/bookmarks/n")" = 1 ]'
rclaim "$r_group" r-group-1 --project workgroup:example --no-probe
route_as "$group_claim" '[key slack:C0EXAMPLE1:1700000000.000999 rocket] [slack] Example new rocket thread'
check "a line that names a live project no map lists it under asks that project to claim it, and is not the prober's news" eval '
  [ "$status" -eq 0 ] && ! contains "Example new rocket thread" &&
  jq -se "map(select(.text | contains(\"Example new rocket thread\")))[0].text | contains(\"claim them: add their keys to your project\")" "$rocket_mailbox"/[0-9]*.json >/dev/null'
route_as "$group_claim" '[key slack:C0EXAMPLE1:1700000000.000999] [slack] Example unlisted thread'
check "a keyed line no map lists and no key of which names a project stays with the prober, without its keys" eval '
  contains "[slack] Example unlisted thread" && ! contains "[key "'
cp "$work/projects/rocket/PROJECT.md" "$work/projects/comet/PROJECT.md"
route_as "$group_claim" "$card"
check "a key two projects list reaches the prober flagged NOT ROUTED, saying why" eval '
  contains "NOT ROUTED (belongs to more than one project: " && contains "Example card copy" && contains "not routed 1: "'
printf 'Nothing listed yet.\n' > "$work/projects/comet/PROJECT.md"

cp "$work/projects/rocket/PROJECT.md" "$work/rocket.md"
printf -- '- https://example.SLACK.com/archives/C0EXAMPLE3/p1700000100000100\n' >> "$work/projects/rocket/PROJECT.md"
route_as "$group_claim" '[key slack:C0EXAMPLE3:1700000100.000100] [slack] Example linked thread'
check "a thread a map lists by its Slack link is that project's" eval '! contains "Example linked thread" && in_mailbox "$rocket_mailbox" "Example linked thread"'
cp "$work/rocket.md" "$work/projects/rocket/PROJECT.md"
route_as "$group_claim" 'Example alert:' "$card"
check "a first line that is not a probe heading is an item, kept when every keyed line went elsewhere" eval 'contains "Example alert:"'
mail_count() { find "$1" -name '[0-9]*.json' | wc -l | tr -d ' '; }
rocket_count=$(mail_count "$rocket_mailbox")
rocket_claim=$(lib holder_path "$routed" workgroup:example/rocket)
cp "$rocket_claim" "$work/rocket-claim.json"
jq 'del(.inbox)' "$work/rocket-claim.json" > "$rocket_claim"
route_as "$group_claim" '[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example unroutable card' '[slack] Example unkeyed beside it'
check "an owner whose watch reads no mailbox gets nothing; the prober gets the item flagged NOT ROUTED, and the rest as usual" eval '
  [ "$status" -eq 0 ] && contains "NOT ROUTED (belongs to r-rocket: its claim cannot take items now" &&
  contains "never report it to the user as your own news): [key slack:C0EXAMPLE1:1700000000.000100] [slack] Example unroutable card" &&
  contains "Example unkeyed beside it" && contains "not routed 1: " && [ "$(mail_count "$rocket_mailbox")" = "$rocket_count" ]'
cp "$work/rocket-claim.json" "$rocket_claim"

# Each item goes once: its id is a hash of its line, and a mailbox marks each id it took.
rocket_count=$(mail_count "$rocket_mailbox")
route_as "$group_claim" '[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example needs review'
route_as "$group_claim" '[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example needs review' '[key slack:C0EXAMPLE3:1700000100.000100 rocket] [slack] Example needs review'
check "an item printed again is not sent again; a new item with the same words under another key is" eval '
  [ "$(mail_count "$rocket_mailbox")" = $((rocket_count + 2)) ] &&
  [ "$(grep -lF "Example needs review" "$rocket_mailbox"/[0-9]*.json | wc -l | tr -d " ")" = 2 ] &&
  newest=$(find "$rocket_mailbox" -name "[0-9]*.json" | sort | tail -n 1) &&
  [ "$(jq -r .text "$newest" | grep -c "Example needs review")" = 1 ] && jq -r .text "$newest" | grep -qF "[key slack:C0EXAMPLE3:1700000100.000100 rocket]"'

# A run that forwards to one owner and holds for another, tried again, sends the first nothing new: each forward's id
# comes from what it carries, and a mailbox takes an id once.
mkdir -p "$work/projects/other"
printf -- '- slack:C0EXAMPLE2:1700000000.000300\n' > "$work/projects/other/PROJECT.md"
other_mailbox=$(lib mailbox_dir "$routed" workgroup:example/other)
cp "$other_claim" "$work/other-claim.json"
jq 'del(.inbox)' "$work/other-claim.json" > "$other_claim"
partial_card='[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example partial for rocket'
partial_other='[key slack:C0EXAMPLE2:1700000000.000300] [slack] Example partial for other'
route_as "$group_claim" "$partial_card" "$partial_other"
rocket_count=$(mail_count "$rocket_mailbox")
route_as "$group_claim" "$partial_card" "$partial_other"
check "a run printing again what one owner took and another could not sends the first nothing, and flags the other again" eval '
  [ "$(mail_count "$rocket_mailbox")" = "$rocket_count" ] && contains "NOT ROUTED (belongs to r-other" && contains "Example partial for other"'
cp "$work/other-claim.json" "$other_claim"
route_as "$group_claim" "$partial_other"
check "and that one reaches its owner once it can" eval 'in_mailbox "$other_mailbox" "Example partial for other" && ! contains "NOT ROUTED"'
rm -f "$work/projects/other/PROJECT.md"

# A scope with nothing before its first "/" is a workgroup of its own: it forwards to nothing under it.
spawn; r_slash=$pid; rsession "$r_slash" r-slash-1 r-slash; rclaim "$r_slash" r-slash-1 --project /alpha
spawn; r_slash2=$pid; rsession "$r_slash2" r-slash2-1 r-slash2; rclaim "$r_slash2" r-slash2-1 --project /alpha/child
route_as "$(lib holder_path "$routed" /alpha)" '[key /alpha/child] [slack] Example for a slash scope'
check "a role whose scope starts with / forwards nothing, even to a scope under it" eval '
  contains "NOT FORWARDED (belongs to /alpha/child" && ! in_mailbox "$(lib mailbox_dir "$routed" /alpha/child)" "Example for a slash scope"'
end "$r_slash"
end "$r_slash2"

# A mailbox that takes an item but cannot mark it taken could take it again next run: that is said, and alerts.
mkdir -p "$rocket_mailbox/.taken"
chmod 555 "$rocket_mailbox/.taken"
route_as "$group_claim" '[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example unmarkable item'
chmod 755 "$rocket_mailbox/.taken"
check "an item sent but not marked taken is said as a routing failure" eval '
  in_mailbox "$rocket_mailbox" "Example unmarkable item" && contains "not routed 0: 1 item(s) sent but not marked taken"'

# A role holding a scope forwards only inside its own workgroup; what belongs elsewhere stays with it, said and logged.
spawn; r_far=$pid; rsession "$r_far" r-far-1 r-far; rclaim "$r_far" r-far-1 --project workgroup:faraway
route_as "$(lib holder_path "$routed" workgroup:faraway)" '[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example from another workgroup'
check "another workgroup's probe keeps an item a project of this workgroup owns, flagged NOT FORWARDED, and logs it" eval '
  [ "$status" -eq 0 ] && contains "NOT FORWARDED (belongs to workgroup:example/rocket, outside this role" && contains "Example from another workgroup" &&
  contains "not forwarded: [key slack:C0EXAMPLE1:1700000000.000100] belongs to workgroup:example/rocket, outside workgroup workgroup:faraway" &&
  ! in_mailbox "$rocket_mailbox" "Example from another workgroup"'
end "$r_far"

cp "$CLAUDE_CONFIG_DIR/anderton/owners.json" "$work/owners.json"
for bad in missing other-repo not-a-list; do
  case $bad in
    missing) rm -f "$CLAUDE_CONFIG_DIR/anderton/owners.json" ;;
    other-repo) echo '{"/elsewhere": []}' > "$CLAUDE_CONFIG_DIR/anderton/owners.json" ;;
    not-a-list) jq -n --arg root "$routed" '{($root): {}}' > "$CLAUDE_CONFIG_DIR/anderton/owners.json" ;;
  esac
  route_as "$group_claim" "$card"
  check "a keyed line with an ownership map that is $bad reaches the prober flagged NOT ROUTED, never as plain news" eval '
    [ "$status" -eq 0 ] && contains "NOT ROUTED (belongs to an owner that cannot be found: the ownership maps" && contains "not routed 1: "'
done
route_as "$group_claim" '[slack] Example item with no key'
check "output with no keyed line needs no map" eval '[ "$status" -eq 0 ] && contains "Example item with no key"'
cat > "$work/keyed-probe-2.sh" <<FAKE
#!/usr/bin/env bash
b=\$(cat "\$ANDERTON_PROBE_STATE/n")
echo \$((b + 1)) > "\$ANDERTON_PROBE_STAGE/n"
echo "[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example watched item \$((b + 1))"
FAKE
chmod +x "$work/keyed-probe-2.sh"
rclaim "$r_group" r-group-1 --project workgroup:example --probe "$work/keyed-probe-2.sh" --probe-every 10
rm -f "${group_claim%.json}.probe/last"
rocket_count=$(mail_count "$rocket_mailbox")
group_watch() { # group_watch <ANDERTON_PROBE_FAILURES>: the group's watch, ended after 20 seconds at most; sets $out
  # and $status, 124 when it was still running then
  local w kids
  printf '{"session_id":"r-group-1","cwd":"%s","hook_event_name":"Stop"}' "$routed" |
    ANDERTON_PROBE_FAILURES=$1 ANDERTON_DIGEST_EVERY=0 "$scripts/watch.sh" > "$work/group-watch.out" 2>&1 &
  w=$!
  sleepers="$sleepers $w"
  for _ in $(seq 1 200); do
    kill -0 "$w" 2>/dev/null || break
    sleep 0.1
  done
  kids=$(pgrep -P "$w" || true)
  status=124
  if ! kill -0 "$w" 2>/dev/null; then
    set +e
    wait "$w"
    status=$?
    set -e
  fi
  end "$w"
  # shellcheck disable=SC2086 # one pid per word
  [ -z "$kids" ] || kill $kids 2>/dev/null || true
  out=$(cat "$work/group-watch.out")
}
group_watch 1
check "the watch tells its holder an item it could not route, flagged NOT ROUTED, moves the bookmark, and raises the alert" eval '
  [ "$status" -eq 2 ] && contains "NOT ROUTED (belongs to an owner that cannot be found" && contains "Example watched item 2" &&
  contains "probe failing: routing: not routed 1: " && [ "$(cat "${group_claim%.json}.probe/bookmarks/n")" = 2 ] &&
  [ "$(mail_count "$rocket_mailbox")" = "$rocket_count" ]'
# A second such run counts as the second failure in a row, though the probe itself exits 0 each time.
rm -f "${group_claim%.json}.probe/last" "${group_claim%.json}.probe/alerted"
group_watch 2
check "runs in a row that cannot route add up to the probe's alert, though the probe itself exits 0" eval '
  [ "$status" -eq 2 ] && contains "probe failing: routing: not routed 1: " && contains "2 runs in a row" && [ "$(cat "${group_claim%.json}.probe/failures")" = 2 ]'
# A flagged item comes first in the wake, never cut, and is kept in not-routed.log, whatever else the run printed.
cat > "$work/keyed-probe-big.sh" <<FAKE
#!/usr/bin/env bash
b=\$(cat "\$ANDERTON_PROBE_STATE/n")
echo \$((b + 1)) > "\$ANDERTON_PROBE_STAGE/n"
for i in \$(seq 1 120); do echo "[slack] Example filler line \$i of an unkeyed report that runs long"; done
echo "[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example item after a long report"
FAKE
chmod +x "$work/keyed-probe-big.sh"
rclaim "$r_group" r-group-1 --project workgroup:example --probe "$work/keyed-probe-big.sh" --probe-every 10
rm -f "${group_claim%.json}.probe/last" "${group_claim%.json}.probe/alerted"
group_watch 1
check "a NOT ROUTED item after a long report still leads the wake, uncut, and is kept in not-routed.log" eval '
  [ "$status" -eq 2 ] && contains "(cut at 6000 bytes" &&
  [ "$(printf "%s\n" "$out" | grep -n "NOT ROUTED" | head -n 1 | cut -d: -f1)" -lt "$(printf "%s\n" "$out" | grep -n "Example filler line 1 " | cut -d: -f1)" ] &&
  contains "Example item after a long report" && grep -qF "Example item after a long report" "${group_claim%.json}.probe/not-routed.log" &&
  contains "not-routed.log"'

# A run that only repeats keyed output already told still runs the router, so a map that broke since is counted.
cat > "$work/keyed-probe-same.sh" <<FAKE
#!/usr/bin/env bash
echo '[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example repeated item'
FAKE
chmod +x "$work/keyed-probe-same.sh"
cp "$work/owners.json" "$CLAUDE_CONFIG_DIR/anderton/owners.json"
rclaim "$r_group" r-group-1 --project workgroup:example --probe "$work/keyed-probe-same.sh" --probe-every 10
rm -f "${group_claim%.json}.probe/last" "${group_claim%.json}.probe/alerted" "${group_claim%.json}.probe/failures"
group_watch 3
rm -f "$CLAUDE_CONFIG_DIR/anderton/owners.json" "${group_claim%.json}.probe/last"
group_watch 1
check "a repeat of told keyed output whose item cannot be routed since the map broke tells it flagged, logs it and counts it" eval '
  [ "$status" -eq 2 ] && contains "probe failing: routing: not routed 1: " && contains "NOT ROUTED (belongs to an owner that cannot be found" &&
  contains "Example repeated item" && grep -qF "Example repeated item" "${group_claim%.json}.probe/not-routed.log"'
rm -f "${group_claim%.json}.probe/last"
group_watch 3
check "and the next repeat, its outcome unchanged, tells it no more" eval '! contains "Example repeated item"'

# An item already told plainly, whose owner turns out to be in another workgroup, is told again flagged NOT FORWARDED.
cat > "$work/keyed-probe-moving.sh" <<FAKE
#!/usr/bin/env bash
echo '[key slack:C0EXAMPLE5:1700000500.000100] [slack] Example moving item'
FAKE
chmod +x "$work/keyed-probe-moving.sh"
cp "$work/owners.json" "$CLAUDE_CONFIG_DIR/anderton/owners.json"
rclaim "$r_group" r-group-1 --project workgroup:example --probe "$work/keyed-probe-moving.sh" --probe-every 10
rm -f "${group_claim%.json}.probe/last" "${group_claim%.json}.probe/alerted" "${group_claim%.json}.probe/failures"
group_watch 3
check "an item no map lists is told plainly" eval '[ "$status" -eq 2 ] && contains "[slack] Example moving item" && ! contains "NOT "'
mkdir -p "$work/far/x"
echo 'slack:C0EXAMPLE5:1700000500.000100' > "$work/far/x/PROJECT.md"
jq --arg root "$routed" --arg files "$work/far/*/PROJECT.md" '.[$root] += [{scope: "workgroup:faraway/{dir}", files: $files}]' \
  "$work/owners.json" > "$CLAUDE_CONFIG_DIR/anderton/owners.json"
rm -f "${group_claim%.json}.probe/last"
group_watch 1
check "the same item, once a map puts it in another workgroup, is told again flagged NOT FORWARDED, logged and counted" eval '
  [ "$status" -eq 2 ] && contains "NOT FORWARDED (belongs to " && contains "Example moving item" &&
  contains "probe failing: routing: 1 item(s) not forwarded" && grep -qF "Example moving item" "${group_claim%.json}.probe/not-routed.log"'
cp "$work/owners.json" "$CLAUDE_CONFIG_DIR/anderton/owners.json"
rclaim "$r_group" r-group-1 --project workgroup:example --probe "$work/keyed-probe-2.sh" --probe-every 10
rm -f "${group_claim%.json}.probe/last" "${group_claim%.json}.probe/failures"
group_watch 3
check "once the map is back, the next run routes its item, and the count clears" eval '
  [ ! -s "${group_claim%.json}.probe/failures" ] && in_mailbox "$rocket_mailbox" "Example watched item"'
rclaim "$r_group" r-group-1 --project workgroup:example --no-probe

end "$r_rocket"
route_as "$(lib holder_path "$routed" "")" "$card" '[key rocket] [slack] Example rocket mention'
check "with the project's holder gone, its items go to the workgroup's role, as news, never a claim request" eval '
  [ "$status" -eq 0 ] && ! contains "Example card copy" && in_mailbox "$group_mailbox" "Example card copy" &&
  in_mailbox "$group_mailbox" "Example rocket mention" && ! in_mailbox "$rocket_mailbox" "Example rocket mention"'
(cd "$routed" && "$scripts/release.sh" --root "$routed" --project workgroup:example/rocket 'Example.' >/dev/null 2>&1)
route_as "$group_claim" "$card"
check "with the project's role released, the workgroup's probe keeps its item" eval '
  [ "$status" -eq 0 ] && contains "[slack] Example card copy" && [ ! -e "$(lib holder_path "$routed" workgroup:example/rocket)" ]'
end "$r_group"
set +e
out=$(cd "$routed" && "$scripts/owner.sh" --root "$routed" slack:C0EXAMPLE1:1700000000.000100 2>&1)
set -e
check "with no live project or workgroup holder, the item's owner is the repository's role" eval '
  [ "$out" = "$(printf "owner\t%s" "$(lib holder_path "$routed" "")")" ]'
route_as "$other_claim" "$card"
check "which a project's probe, being inside one workgroup, does not forward to: it keeps the item flagged NOT FORWARDED" eval '
  contains "NOT FORWARDED (belongs to the repository, outside this role" && ! in_mailbox "$repo_mailbox" "Example card copy"'
# Every role of the chain gone: the item has an owner no one can take it for, and says so rather than pass as news.
end "$r_repo"
route_as "$other_claim" '[key slack:C0EXAMPLE1:1700000000.000100] [slack] Example orphaned item'
check "an item whose project and every role above it have no live holder reaches the prober flagged NOT ROUTED" eval '
  contains "NOT ROUTED (belongs to a project whose roles have no live holder" && contains "Example orphaned item" && contains "not routed 1: "'
route_as "$other_claim" '[key rocket] [slack] Example named orphan'
check "so does an item that names a project whose chain has no live holder" eval '
  contains "NOT ROUTED (belongs to a project whose roles have no live holder" && contains "Example named orphan" && contains "not routed 1: "'


if [ "$failures" -gt 0 ]; then
  echo "$failures roles check(s) failed"
  exit 1
fi
echo "All roles checks passed."