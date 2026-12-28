#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # assert_ok runs eval strings later, so they must not expand here and read locals set for them
# Two-tier wake pacing, deterministic whose-turn classification, post-compaction handoff reminder,
# and cross-runtime self-polling timer gates across Claude, Codex, and agy runtimes.
# Runs under macOS's bash 3.2 and BSD userland as well as Linux.
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

root="$(cd "$(dirname "$0")/.." && pwd)"
scripts="$root/skills/anderton/scripts"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-watch-pacing.XXXXXX")
work=$(cd "$work" && pwd -P)
sleepers=""
cleanup() {
  local w wf
  for p in $sleepers; do kill "$p" 2>/dev/null || true; done
  for wf in "$work"/claude/anderton/*.watch; do
    [ -f "$wf" ] || continue
    w=$(awk '{print $1}' "$wf" 2>/dev/null || true)
    [ -z "$w" ] || kill "$w" 2>/dev/null || true
  done
  rm -f "$work"/claude/anderton/*.json 2>/dev/null || true
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work" 2>/dev/null || { sleep 1; rm -rf "$work" 2>/dev/null; } || { sleep 3; rm -rf "$work" 2>/dev/null; } || true
}
trap cleanup EXIT

export CLAUDE_CONFIG_DIR="$work/claude"
export ANDERTON_HANDOFF_DIR="$work/handoff"
export HOME="$work/home"
export TZ=UTC
mkdir -p "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/anderton/workers" "$ANDERTON_HANDOFF_DIR" "$HOME"

failures=0
fail() { echo "FAIL: $1"; failures=$((failures + 1)); }
assert_ok() {
  local name=$1
  shift
  if "$@"; then
    echo "ok: $name"
  else
    fail "$name"
  fi
}

spawn() {
  sleep 600 &
  pid=$!
  sleepers="$sleepers $pid"
}

repo="$work/example-repo"
mkdir -p "$repo"
git -C "$repo" init -q
repo_root=$(cd "$repo" && pwd -P)

fake_bin="$work/fake-scripts"
mkdir -p "$fake_bin"
cp "$scripts/watch.sh" "$scripts/session-lib.sh" "$scripts/claude-worker.py" "$scripts/worker_reports.py" "$scripts/agy-worker.sh" "$fake_bin/"
cp "$scripts/owner.sh" "$fake_bin/real-owner.sh"
cat > "$fake_bin/owner.sh" <<'EOF'
#!/usr/bin/env bash
if [ "${FAKE_OWNER_MODE:-}" = strip-keys ]; then
  sed 's/^\[key [^]]*\] //'
  exit 0
fi
if [ "${FAKE_OWNER_MODE:-}" = forward-other ]; then
  grep -v '^\[key example:other\]' | sed 's/^\[key [^]]*\] //'
  exit 0
fi
exec "$(dirname "$0")/real-owner.sh" "$@"
EOF
chmod +x "$fake_bin/watch.sh" "$fake_bin/claude-worker.py" "$fake_bin/agy-worker.sh" "$fake_bin/owner.sh" "$fake_bin/real-owner.sh"

cat > "$fake_bin/waiting.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --blocked)
    [ ! -f "${FAKE_BLOCKED_FILE:-}" ] || cat "$FAKE_BLOCKED_FILE"
    ;;
  --codex-workers | --workers | --agy-workers)
    [ ! -f "${FAKE_WORKERS_LIST:-}" ] || cat "$FAKE_WORKERS_LIST"
    ;;
  --finished-probe)
    [ ! -f "${FAKE_FINISHED_OUT:-}" ] || {
      [ -z "${ANDERTON_PROBE_STAGE:-}" ] || printf 'fin-v1\n' > "$ANDERTON_PROBE_STAGE/finished-w1"
      cat "$FAKE_FINISHED_OUT"
    }
    ;;
esac
EOF
chmod +x "$fake_bin/waiting.sh"

cat > "$fake_bin/worker.sh" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = sweep ]; then
  if [ -n "${FAKE_REAL_AGY_RECORDS_FILE:-}" ] && [ -f "$FAKE_REAL_AGY_RECORDS_FILE" ]; then
    while IFS= read -r _r; do
      [ -n "$_r" ] || continue
      "$(dirname "$0")/agy-worker.sh" sweep "$_r"
    done < "$FAKE_REAL_AGY_RECORDS_FILE"
  elif [ -n "${FAKE_REAL_AGY_RECORD:-}" ]; then
    "$(dirname "$0")/agy-worker.sh" sweep "$FAKE_REAL_AGY_RECORD"
  fi
  if [ -f "${FAKE_CODEX_OUT:-}" ]; then
    [ -z "${ANDERTON_PROBE_STAGE:-}" ] || printf 'codex-v1\n' > "$ANDERTON_PROBE_STAGE/codex-w1"
    cat "$FAKE_CODEX_OUT"
  fi
fi
EOF
chmod +x "$fake_bin/worker.sh"

cat > "$fake_bin/codex-workers.sh" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = sweep ] && [ -f "${FAKE_CODEX_OUT:-}" ]; then
  [ -z "${ANDERTON_PROBE_STAGE:-}" ] || printf 'codex-v1\n' > "$ANDERTON_PROBE_STAGE/codex-w1"
  cat "$FAKE_CODEX_OUT"
fi
EOF
chmod +x "$fake_bin/codex-workers.sh"

cat > "$fake_bin/codex-worker.py" <<'EOF'
#!/usr/bin/env python3
import os, sys
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "claim-state":
    print("live")
    sys.exit(0)
if cmd == "notice":
    log = os.environ.get("FAKE_NOTICE_LOG")
    if log:
        with open(log, "a") as f:
            f.write("notice\n")
    if os.environ.get("FAKE_NOTICE_ACK") == "1":
        sys.exit(0)
    sys.exit(1)
sys.exit(0)
EOF
chmod +x "$fake_bin/codex-worker.py"

key=$(bash -c '. "$1/session-lib.sh" && basename "$(holder_path "$2" "")" .json' _ "$scripts" "$repo_root")
claim="$CLAUDE_CONFIG_DIR/anderton/$key.json"
mailbox="$CLAUDE_CONFIG_DIR/anderton/mailbox/$key"
digest_dir="$CLAUDE_CONFIG_DIR/anderton/$key.digest"
mkdir -p "$mailbox"

codex_sid="019a0000-0000-7000-8000-000000000099"
pending="$CLAUDE_CONFIG_DIR/anderton/$key.$codex_sid.pending"
reported="$CLAUDE_CONFIG_DIR/anderton/$key.$codex_sid.reported"
codex_home="$work/codex-home"
mkdir -p "$codex_home"

export FAKE_BLOCKED_FILE="$work/blocked.txt"
export FAKE_WORKERS_LIST="$work/workers-list.txt"
export FAKE_CODEX_OUT="$work/codex-out.txt"
export FAKE_FINISHED_OUT="$work/finished-out.txt"
export FAKE_NOTICE_LOG="$work/notice.log"

write_codex_claim() {
  local probe_json=${1:-null} digest_json=${2:-null}
  jq -nc --arg root "$repo_root" --arg sid "$codex_sid" --arg home "$codex_home" \
    --argjson probe "$probe_json" --argjson d "$digest_json" \
    '{root:$root, scope:null, provider:"codex", sessionId:$sid, codexHome:$home, dir:$root, name:"lead-codex", claimId:"claim-pacing-1", inbox:"mailbox-1"}
     + (if $probe == null then {} else {probe:$probe} end)
     + (if $d == null then {} else {digestEvery:$d} end)' > "$claim"
}

seq_num=0
put_peer() {
  local id=$1 text=$2 probe_field=${3:-null}
  seq_num=$((seq_num + 1))
  mkdir -p "$mailbox"
  jq -nc --arg id "$id" --arg text "$text" --argjson pf "$probe_field" \
    '{id:$id, from:"peer-example", fromScope:null, fromRoot:"/example/peer", text:$text} + (if $pf == null then {} else {probe:$pf} end)' \
    > "$mailbox/$(printf '%019d' "$seq_num")-$id.json"
}

run_codex_watch_until() { # run_codex_watch_until <max_tries> <check_fn> [env...]
  local tries=$1 fn=$2 wp=""
  shift 2
  (trap - EXIT; exec env ANDERTON_WATCH_TICK=0.1 "$@" "$fake_bin/watch.sh" --codex "$claim") > "$work/watch.out" 2>&1 &
  wp=$!
  local i=0 ok=1
  while [ "$i" -lt "$tries" ]; do
    if "$fn"; then ok=0; break; fi
    kill -0 "$wp" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  kill "$wp" 2>/dev/null || true
  wait "$wp" 2>/dev/null || true
  return "$ok"
}

reset_state() {
  rm -rf "$pending" "$reported" "$digest_dir" \
    "$CLAUDE_CONFIG_DIR/anderton/$key.$codex_sid.blocked" \
    "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe" \
    "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe" \
    "$CLAUDE_CONFIG_DIR/anderton/$key.subagent-probe" \
    "$CLAUDE_CONFIG_DIR/anderton/$key.probe" \
    "${mailbox:?}"/*
  rm -f "$FAKE_BLOCKED_FILE" "$FAKE_WORKERS_LIST" "$FAKE_CODEX_OUT" "$FAKE_FINISHED_OUT" "$FAKE_NOTICE_LOG"
  mkdir -p "$mailbox"
}

pending_ready() { [ -f "$pending/message" ]; }
pending_and_digest_cleared() { [ -f "$pending/message" ] && [ ! -d "$digest_dir" ]; }
pending_cleared() { [ ! -d "$pending" ]; }
digest_ready() { [ -f "$digest_dir/since" ]; }

# ---------------------------------------------------------------------------
# 1. claim.sh --digest-every validation, persistence across re-claim/rebind/take-over
# ---------------------------------------------------------------------------
spawn; p_c1=$pid
spawn; p_c2=$pid
jq -nc --argjson pid "$p_c1" --arg cwd "$repo_root" \
  '{pid:$pid, sessionId:"cl-dig-1", cwd:$cwd, name:"lead-cl-1", startedAt:((now * 1000) | floor), status:"idle"}' \
  > "$CLAUDE_CONFIG_DIR/sessions/$p_c1.json"
jq -nc --argjson pid "$p_c2" --arg cwd "$repo_root" \
  '{pid:$pid, sessionId:"cl-dig-2", cwd:$cwd, name:"lead-cl-2", startedAt:((now * 1000) | floor), status:"idle"}' \
  > "$CLAUDE_CONFIG_DIR/sessions/$p_c2.json"

set +e
bad_out=$(cd "$repo_root" && CLAUDE_PID="$p_c1" CLAUDE_CODE_SESSION_ID=cl-dig-1 "$scripts/claim.sh" --digest-every -5 2>&1)
bad_rc=$?
bad2_out=$(cd "$repo_root" && CLAUDE_PID="$p_c1" CLAUDE_CODE_SESSION_ID=cl-dig-1 "$scripts/claim.sh" --digest-every abc 2>&1)
bad2_rc=$?
set -e
assert_ok "(1) claim.sh rejects invalid --digest-every values" \
  eval '[ "$bad_rc" -eq 2 ] && [ "$bad2_rc" -eq 2 ] && [ ! -e "$claim" ]'

ok_out=$(cd "$repo_root" && CLAUDE_PID="$p_c1" CLAUDE_CODE_SESSION_ID=cl-dig-1 "$scripts/claim.sh" --digest-every 180 2>&1)
assert_ok "(1) claim.sh --digest-every 180 records digestEvery without requiring --probe" \
  eval '[ "$(jq -r .digestEvery "$claim")" = 180 ] && printf "%s" "$ok_out" | grep -qF "every 180 seconds"'

kept_out=$(cd "$repo_root" && CLAUDE_PID="$p_c1" CLAUDE_CODE_SESSION_ID=cl-dig-1 "$scripts/claim.sh" 2>&1)
assert_ok "(1) plain re-claim preserves digestEvery" \
  eval '[ "$(jq -r .digestEvery "$claim")" = 180 ] && printf "%s" "$kept_out" | grep -qF "Digest cadence kept: every 180 seconds."'

(cd "$repo_root" && CLAUDE_PID="$p_c1" CLAUDE_CODE_SESSION_ID=cl-dig-1 "$scripts/claim.sh" --rebind >/dev/null 2>&1)
assert_ok "(1) --rebind preserves digestEvery" test "$(jq -r .digestEvery "$claim")" = 180

take_out=$(cd "$repo_root" && CLAUDE_PID="$p_c2" CLAUDE_CODE_SESSION_ID=cl-dig-2 "$scripts/claim.sh" --take-over 2>&1)
assert_ok "(1) --take-over preserves digestEvery" \
  eval '[ "$(jq -r .digestEvery "$claim")" = 180 ] && printf "%s" "$take_out" | grep -qF "Digest cadence kept: every 180 seconds."'

zero_out=$(cd "$repo_root" && CLAUDE_PID="$p_c2" CLAUDE_CODE_SESSION_ID=cl-dig-2 "$scripts/claim.sh" --digest-every 0 2>&1)
assert_ok "(1) --digest-every 0 updates claim to immediate mode" \
  eval '[ "$(jq -r .digestEvery "$claim")" = 0 ] && printf "%s" "$zero_out" | grep -qF "Digest pacing disabled"'

# ---------------------------------------------------------------------------
# 2. Urgent items wake immediately while routine items wait for --digest-every
# ---------------------------------------------------------------------------
reset_state
rm -f "$work/routine-runs"
cat > "$work/routine-custom.sh" <<EOF
#!/usr/bin/env bash
echo run >> "$work/routine-runs"
printf 'bm-r1\n' > "\$ANDERTON_PROBE_STAGE/routine-bm"
echo "Routine untagged custom chatter line"
EOF
chmod +x "$work/routine-custom.sh"
write_codex_claim "$(jq -nc --arg c "$work/routine-custom.sh" '{command:$c, every:1}')" 300
printf '%s\n' "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json" > "$FAKE_WORKERS_LIST"
printf '{"name":"w1","provider":"codex"}\n' > "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"
printf 'agy worker w1 ended a turn; read it with worker.sh output w1.\n' > "$FAKE_CODEX_OUT"
printf 'Worker w1 has been idle 25m since its last report and is not closed.\n' > "$FAKE_FINISHED_OUT"

run_codex_watch_until 25 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_2_deferred() {
  [ ! -d "$pending" ] &&
    [ -f "$digest_dir/since" ] &&
    [ -d "$digest_dir/probes/custom/run" ] &&
    [ -d "$digest_dir/probes/finished/run" ] &&
    [ -d "$digest_dir/probes/codex/run" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/routine-bm" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/finished-w1" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/codex-w1" ]
}
assert_ok "(2) routine custom + finished + untagged agy turn-end defer into digest without waking or committing bookmarks" check_2_deferred

# Urgent: blocked session wakes immediately AND piggybacks all 3 deferred routine items WITHOUT re-running the now-due custom probe.
sleep 1.1
runs_before_block=$(wc -l < "$work/routine-runs" | tr -d ' ')
printf '=== urgent-perm (waiting on approval)\n' > "$FAKE_BLOCKED_FILE"
run_codex_watch_until 40 pending_and_digest_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
runs_after_block=$(wc -l < "$work/routine-runs" | tr -d ' ')
check_2_piggyback() {
  [ "$runs_after_block" = "$runs_before_block" ] &&
    [ -f "$pending/message" ] &&
    grep -qF "=== urgent-perm" "$pending/message" &&
    grep -qF "Routine untagged custom chatter line" "$pending/message" &&
    grep -qF "Worker w1 has been idle 25m" "$pending/message" &&
    grep -qF "agy worker w1 ended a turn" "$pending/message" &&
    [ ! -d "$digest_dir" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/routine-bm" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/finished-w1" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/codex-w1" ]
}
assert_ok "(2) urgent blocked session wakes without re-running due custom probe, piggybacks deferred items, holds bookmarks pre-ack" check_2_piggyback

run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
check_2_ack() {
  [ ! -d "$pending" ] &&
    grep -qF "=== urgent-perm" "$reported" &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/routine-bm" ] &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/finished-w1" ] &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/codex-w1" ]
}
assert_ok "(2) verified ack commits urgent blocker and all piggybacked routine bookmarks together" check_2_ack

# Urgent: BLOCKED: / QUESTION: / ANSWER: / RESULT: worker reports wake immediately under digestEvery=300.
for kind in "BLOCKED: need human choice" "QUESTION: which schema?" "ANSWER: use option A" "RESULT: PR #42 ready"; do
  reset_state
  write_codex_claim null 300
  printf '%s\n' "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json" > "$FAKE_WORKERS_LIST"
  printf 'Worker w1 (Codex t1) report:\n%s\n' "$kind" > "$FAKE_CODEX_OUT"
  run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
  assert_ok "(2) worker report '$kind' wakes immediately under digestEvery=300" \
    eval '[ -f "$pending/message" ] && grep -qF "$kind" "$pending/message"'
done

# Urgent: direct peer role-message.sh (DEPLOY:) wakes immediately; routine forwarded probe peer waits; [urgent] forwarded peer wakes.
reset_state
write_codex_claim null 300
put_peer "fwd-routine" "Routine forwarded Slack chatter" '"owner"'
run_codex_watch_until 25 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(2) untagged forwarded probe peer waits for digest in mailbox" \
  eval '[ ! -d "$pending" ] && [ -e "$digest_dir/peers-waiting" ] && ls "$mailbox"/*-fwd-routine.json >/dev/null 2>&1'

put_peer "direct-deploy" "DEPLOY: PR #99 merged" null
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(2) direct peer DEPLOY: wakes immediately and piggybacks waiting routine forwarded peer" \
  eval '[ -f "$pending/message" ] && grep -qF "DEPLOY: PR #99 merged" "$pending/message" && grep -qF "Routine forwarded Slack chatter" "$pending/message"'

reset_state
write_codex_claim null 300
put_peer "fwd-urgent" "[urgent] @anderton approve release" '"owner"'
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(2) [urgent] forwarded probe peer wakes immediately" \
  eval '[ -f "$pending/message" ] && grep -qF "[urgent] @anderton approve release" "$pending/message"'

# Urgent peer #9 sitting behind 8 routine forwards is never starved by ANDERTON_MAX_BATCH_PEERS=8.
reset_state
write_codex_claim null 300
for idx in 1 2 3 4 5 6 7 8; do
  put_peer "rt-$idx" "Routine forward $idx" '"owner"'
done
put_peer "urg-9" "DEPLOY: urgent ninth message" null
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(2) urgent peer behind 8 routine forwards wakes immediately without starvation" \
  eval '[ -f "$pending/message" ] && grep -qF "DEPLOY: urgent ninth message" "$pending/message"'

# Tight notice cap with urgent peer + deferred routine digest keeps the urgent peer and defers the digest probe.
reset_state
cat > "$work/big-routine.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-big\n' > "$ANDERTON_PROBE_STAGE/big-bm"
python3 -c 'print("R" * 900)'
EOF
chmod +x "$work/big-routine.sh"
write_codex_claim "$(jq -nc --arg c "$work/big-routine.sh" '{command:$c, every:60}')" 300
run_codex_watch_until 25 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
put_peer "tight-urg" "DEPLOY: must not be evicted by digest" null
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES=260 FAKE_NOTICE_ACK=0 || true
assert_ok "(2) tight byte cap keeps urgent peer and leaves deferred digest probe intact" \
  eval '[ -f "$pending/message" ] && grep -qF "DEPLOY: must not be evicted by digest" "$pending/message" && [ -d "$digest_dir/probes/custom/run" ]'

# Tight notice cap when a fresh 900-byte routine probe is due on the same pass as a direct DEPLOY: peer
# must ship DEPLOY: within the cap, preserve the transient fresh routine run in the digest without advancing
# its bookmark, and deliver that preserved line on the next digest pass even if the probe is now quiet.
reset_state
rm -f "$work/transient-ran"
cat > "$work/big-routine-transient.sh" <<EOF
#!/usr/bin/env bash
if [ ! -e "$work/transient-ran" ]; then
  : > "$work/transient-ran"
  printf 'bm-transient\n' > "\$ANDERTON_PROBE_STAGE/transient-bm"
  python3 -c 'print("TRANSIENT-LINE-" + "R" * 885)'
fi
EOF
chmod +x "$work/big-routine-transient.sh"
same_pass_cap=$(( $(printf '%s' "$fake_bin" | wc -c | tr -d ' ') + 240 ))
write_codex_claim "$(jq -nc --arg c "$work/big-routine-transient.sh" '{command:$c, every:60}')" 2
put_peer "tight-same-pass" "DEPLOY: same-pass urgent peer" null
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES="$same_pass_cap" FAKE_NOTICE_ACK=0 || true
check_2_same_pass_cap() {
  local bytes
  [ -f "$pending/message" ] || return 1
  bytes=$(wc -c < "$pending/message" | tr -d ' ')
  grep -qF "DEPLOY: same-pass urgent peer" "$pending/message" &&
    [ "$bytes" -le "$same_pass_cap" ] &&
    [ -d "$digest_dir/probes/custom/run" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/transient-bm" ]
}
assert_ok "(2) tight byte cap with same-pass fresh routine probe keeps DEPLOY: within cap, saves routine run to digest, holds bookmark" check_2_same_pass_cap

run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES="$same_pass_cap" FAKE_NOTICE_ACK=1 || true
sleep 2.2
run_codex_watch_until 40 pending_and_digest_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(2) evicted fresh transient routine probe is delivered on next digest pass even after probe goes quiet" \
  eval '[ -f "$pending/message" ] && grep -qF "TRANSIENT-LINE-" "$pending/message" && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/transient-bm" ]'
run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
assert_ok "(2) ack of later delivered evicted routine probe commits its bookmark" \
  eval '[ ! -d "$pending" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/transient-bm" ]'

# Real owner.sh claim-request output preserves [key <project>] [urgent] intact -> still wakes immediately!
reset_state
mkdir -p "$work/proj-maps/rocket"
printf 'Nothing mapped yet.\n' > "$work/proj-maps/rocket/PROJECT.md"
jq -nc --arg root "$repo_root" --arg files "$work/proj-maps/*/PROJECT.md" '{($root): [{scope: "rocket", files: $files}]}' \
  > "$CLAUDE_CONFIG_DIR/anderton/owners.json"
rocket_key=$(bash -c '. "$1/session-lib.sh" && basename "$(holder_path "$2" "rocket")" .json' _ "$scripts" "$repo_root")
rocket_claim="$CLAUDE_CONFIG_DIR/anderton/$rocket_key.json"
rocket_pending="$CLAUDE_CONFIG_DIR/anderton/$rocket_key.$codex_sid.pending"
cat > "$work/claim-key-urgent.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-ck\n' > "$ANDERTON_PROBE_STAGE/ck-bm"
echo "[key rocket] [urgent] Unmapped urgent mention for rocket"
EOF
chmod +x "$work/claim-key-urgent.sh"
jq -nc --arg root "$repo_root" --arg sid "$codex_sid" --arg home "$codex_home" --arg cmd "$work/claim-key-urgent.sh" \
  '{root:$root, scope:"rocket", provider:"codex", sessionId:$sid, codexHome:$home, dir:$root, name:"rocket-codex", claimId:"claim-rocket-1", inbox:"mailbox-1", probe:{command:$cmd, every:60}, digestEvery:300}' \
  > "$rocket_claim"
rm -rf "$rocket_pending" "$CLAUDE_CONFIG_DIR/anderton/$rocket_key.probe" "$CLAUDE_CONFIG_DIR/anderton/$rocket_key.digest"
(trap - EXIT; exec env ANDERTON_WATCH_TICK=0.1 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 "$fake_bin/watch.sh" --codex "$rocket_claim") > "$work/rocket-watch.out" 2>&1 &
rwp=$!
sleepers="$sleepers $rwp"
for _ in $(seq 1 40); do [ -f "$rocket_pending/message" ] && break; kill -0 "$rwp" 2>/dev/null || break; sleep 0.1; done
kill "$rwp" 2>/dev/null || true
wait "$rwp" 2>/dev/null || true
assert_ok "(2) real owner.sh preserved [key rocket] [urgent] claim line wakes immediately" \
  eval '[ -f "$rocket_pending/message" ] && grep -qF "[key rocket] [urgent] Unmapped urgent mention for rocket" "$rocket_pending/message"'
rm -rf "$rocket_claim" "$rocket_pending" "$CLAUDE_CONFIG_DIR/anderton/$rocket_key.probe" "$CLAUDE_CONFIG_DIR/anderton/$rocket_key.digest" "$CLAUDE_CONFIG_DIR/anderton/owners.json"

# Urgent: [urgent] custom probe line wakes immediately; [key ...] [urgent] after routing wakes immediately;
# [key other] [urgent] forwarded away leaves only local routine line -> stays deferred!
reset_state
cat > "$work/urgent-custom.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-u1\n' > "$ANDERTON_PROBE_STAGE/urg-bm"
echo "[key example:mine] [urgent] Actionable @mention in Slack"
echo "Routine observer line alongside it"
EOF
chmod +x "$work/urgent-custom.sh"
write_codex_claim "$(jq -nc --arg c "$work/urgent-custom.sh" '{command:$c, every:60}')" 300
FAKE_OWNER_MODE=strip-keys run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(2) [key ...] [urgent] custom probe line wakes immediately after routing" \
  eval '[ -f "$pending/message" ] && grep -qF "[urgent] Actionable @mention in Slack" "$pending/message"'

reset_state
cat > "$work/fwd-other-urgent.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-fo\n' > "$ANDERTON_PROBE_STAGE/fo-bm"
echo "[key example:other] [urgent] Urgent for another role"
echo "[key example:mine] Routine line for this role"
EOF
chmod +x "$work/fwd-other-urgent.sh"
write_codex_claim "$(jq -nc --arg c "$work/fwd-other-urgent.sh" '{command:$c, every:60}')" 300
FAKE_OWNER_MODE=forward-other run_codex_watch_until 25 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(2) urgent line forwarded to another role does not urgently wake prober with only local routine output" \
  eval '[ ! -d "$pending" ] && [ -d "$digest_dir/probes/custom/run" ]'

# Urgent: probe failing alert wakes immediately under digestEvery=300.
reset_state
cat > "$work/failing-probe.sh" <<'EOF'
#!/usr/bin/env bash
echo "slack API down" >&2
exit 1
EOF
chmod +x "$work/failing-probe.sh"
write_codex_claim "$(jq -nc --arg c "$work/failing-probe.sh" '{command:$c, every:60}')" 300
mkdir -p "$CLAUDE_CONFIG_DIR/anderton/$key.probe"
echo 2 > "$CLAUDE_CONFIG_DIR/anderton/$key.probe/failures"
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(2) probe failing: alert wakes immediately under digestEvery=300" \
  eval '[ -f "$pending/message" ] && grep -qF "probe failing: slack API down" "$pending/message"'

# ---------------------------------------------------------------------------
# 3. Deterministic agy-worker.sh milestone vs mid-flight routine classification
# ---------------------------------------------------------------------------
reset_state
agy_bin="$work/agy-herdr-bin"
mkdir -p "$agy_bin"
cat > "$agy_bin/herdr" <<'EOF'
#!/usr/bin/env bash
if [ "$1 $2 $3" = "agent get w5:p1" ]; then
  if [ -e "${FAKE_AGY_EXITED:-/nonexistent}" ]; then
    jq -nc '{error:{code:"agent_not_found"}}'
    exit 1
  else
    jq -nc --arg dir "$FAKE_AGY_DIR" --arg seq "${FAKE_AGY_SEQ:-1}" \
      --arg status "${FAKE_AGY_STATUS_1:-idle}" --arg conv "${FAKE_AGY_CONV_1:-conv-agy-pace}" \
      '{result:{agent:{agent:"agy",agent_status:$status,pane_id:"w5:p1",cwd:$dir,agent_session:{value:$conv},completion_seq:($seq|tonumber),state_change_seq:($seq|tonumber)}}}'
  fi
  exit 0
fi
if [ "$1 $2 $3" = "agent get w5:p2" ]; then
  jq -nc --arg dir "$FAKE_AGY_DIR" --arg seq "${FAKE_AGY_SEQ_2:-0}" \
    --arg status "${FAKE_AGY_STATUS_2:-working}" --arg conv "${FAKE_AGY_CONV_2:-conv-agy-b}" \
    '{result:{agent:{agent:"agy",agent_status:$status,pane_id:"w5:p2",cwd:$dir,agent_session:{value:$conv},completion_seq:($seq|tonumber),state_change_seq:($seq|tonumber)}}}'
  exit 0
fi
if [ "$1 $2 $3" = "pane get w5:p1" ] || [ "$1 $2 $3" = "pane get w5:p2" ]; then
  jq -nc --arg p "$3" '{result:{pane:{pane_id:$p}}}'
  exit 0
fi
exit 1
EOF
chmod +x "$agy_bin/herdr"

agy_worker_rec="$CLAUDE_CONFIG_DIR/anderton/workers/agy-pace.json"
agy_log="$HOME/.gemini/antigravity-cli/brain/conv-agy-pace/.system_generated/logs/transcript_full.jsonl"
mkdir -p "$(dirname "$agy_log")"
jq -nc --arg root "$repo_root" --arg dir "$repo_root" --arg sock "$work/herdr.sock" \
  '{name:"agy-pace", root:$root, dir:$dir, provider:"agy", launcher:"herdr", pane:"w5:p1", socket:$sock, agyInstance:"conv-agy-pace", spawnerScope:null, startedAt:"2026-01-01T00:00:00Z"}' \
  > "$agy_worker_rec"
printf '%s\n' "$agy_worker_rec" > "$FAKE_WORKERS_LIST"
write_codex_claim null 300

# Mid-flight routine agy turn (no RESULT:/QUESTION:/BLOCKED:/ANSWER:) -> defers to digest!
printf '%s\n' '{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-01-01T00:00:01Z","content":"Still running unit tests and inspecting output."}' > "$agy_log"
PATH="$agy_bin:$PATH" FAKE_AGY_DIR="$repo_root" FAKE_AGY_SEQ=1 FAKE_AGY_EXITED="$work/no-exit" FAKE_REAL_AGY_RECORD="$agy_worker_rec" \
  run_codex_watch_until 25 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_3_agy_routine() {
  [ ! -d "$pending" ] &&
    [ -d "$digest_dir/probes/codex/run" ] &&
    grep -qF "agy worker agy-pace ended a turn" "$digest_dir/probes/codex/news" &&
    [ "$(jq -r '.kind' "$digest_dir/probes/codex/run/stage/agy-agy-pace.json")" = "" ]
}
assert_ok "(3) agy worker mid-flight turn-end without report kind defers to digest" check_3_agy_routine

# Next turn ends with QUESTION: -> wakes immediately!
printf '%s\n' '{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-01-01T00:00:02Z","content":"QUESTION: Should I keep backward compat?"}' >> "$agy_log"
rm -f "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/last"
PATH="$agy_bin:$PATH" FAKE_AGY_DIR="$repo_root" FAKE_AGY_SEQ=2 FAKE_AGY_EXITED="$work/no-exit" FAKE_REAL_AGY_RECORD="$agy_worker_rec" \
  run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_3_agy_urgent() {
  [ -f "$pending/message" ] &&
    grep -qF "agy worker agy-pace ended a turn" "$pending/message" &&
    [ "$(jq -r '.kind' "$pending/probes/codex/run/stage/agy-agy-pace.json")" = "QUESTION" ]
}
assert_ok "(3) agy worker QUESTION: turn-end wakes immediately without leaking prose" check_3_agy_urgent
PATH="$agy_bin:$PATH" FAKE_AGY_DIR="$repo_root" FAKE_AGY_SEQ=2 FAKE_AGY_EXITED="$work/no-exit" FAKE_REAL_AGY_RECORD="$agy_worker_rec" \
  run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true

# agy worker exited -> wakes immediately!
: > "$work/agy-exited-flag"
rm -f "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/last"
PATH="$agy_bin:$PATH" FAKE_AGY_DIR="$repo_root" FAKE_AGY_SEQ=3 FAKE_AGY_EXITED="$work/agy-exited-flag" FAKE_REAL_AGY_RECORD="$agy_worker_rec" \
  run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(3) agy worker exit wakes immediately under digestEvery=300" \
  eval '[ -f "$pending/message" ] && grep -qF "agy worker agy-pace exited:" "$pending/message"'
rm -f "$agy_worker_rec" "$work/agy-exited-flag"

# Two agy workers sharing the codex probe source: agy-a ends a routine turn (deferred), then resumes working
# while agy-b finishes with QUESTION:. The urgent wake must merge agy-a's deferred turn with agy-b's QUESTION:.
reset_state
agy_a_rec="$CLAUDE_CONFIG_DIR/anderton/workers/agy-a.json"
agy_b_rec="$CLAUDE_CONFIG_DIR/anderton/workers/agy-b.json"
agy_a_log="$HOME/.gemini/antigravity-cli/brain/conv-agy-a/.system_generated/logs/transcript_full.jsonl"
agy_b_log="$HOME/.gemini/antigravity-cli/brain/conv-agy-b/.system_generated/logs/transcript_full.jsonl"
mkdir -p "$(dirname "$agy_a_log")" "$(dirname "$agy_b_log")"
jq -nc --arg root "$repo_root" --arg dir "$repo_root" --arg sock "$work/herdr.sock" \
  '{name:"agy-a", root:$root, dir:$dir, provider:"agy", launcher:"herdr", pane:"w5:p1", socket:$sock, agyInstance:"conv-agy-a", spawnerScope:null, startedAt:"2026-01-01T00:00:00Z"}' \
  > "$agy_a_rec"
jq -nc --arg root "$repo_root" --arg dir "$repo_root" --arg sock "$work/herdr.sock" \
  '{name:"agy-b", root:$root, dir:$dir, provider:"agy", launcher:"herdr", pane:"w5:p2", socket:$sock, agyInstance:"conv-agy-b", spawnerScope:null, startedAt:"2026-01-01T00:00:00Z"}' \
  > "$agy_b_rec"
printf '%s\n%s\n' "$agy_a_rec" "$agy_b_rec" > "$FAKE_WORKERS_LIST"
write_codex_claim null 300

printf '%s\n' '{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-01-01T00:00:01Z","content":"Routine progress on worker A."}' > "$agy_a_log"
: > "$agy_b_log"
PATH="$agy_bin:$PATH" FAKE_AGY_DIR="$repo_root" FAKE_AGY_CONV_1="conv-agy-a" FAKE_AGY_STATUS_1="idle" FAKE_AGY_SEQ=1 \
  FAKE_AGY_CONV_2="conv-agy-b" FAKE_AGY_STATUS_2="working" FAKE_AGY_SEQ_2=0 \
  FAKE_REAL_AGY_RECORDS_FILE="$FAKE_WORKERS_LIST" \
  run_codex_watch_until 25 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(3) agy-a routine turn defers into codex digest without committing bookmarks" \
  eval '[ ! -d "$pending" ] && grep -qF "agy worker agy-a ended a turn" "$digest_dir/probes/codex/news" && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/agy-agy-a.json" ]'

printf '%s\n' '{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-01-01T00:00:02Z","content":"QUESTION: which branch for worker B?"}' > "$agy_b_log"
rm -f "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/last"
PATH="$agy_bin:$PATH" FAKE_AGY_DIR="$repo_root" FAKE_AGY_CONV_1="conv-agy-a" FAKE_AGY_STATUS_1="working" FAKE_AGY_SEQ=1 \
  FAKE_AGY_CONV_2="conv-agy-b" FAKE_AGY_STATUS_2="idle" FAKE_AGY_SEQ_2=1 \
  FAKE_REAL_AGY_RECORDS_FILE="$FAKE_WORKERS_LIST" \
  run_codex_watch_until 40 pending_and_digest_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_3_two_workers_merge() {
  [ -f "$pending/message" ] &&
    [ "$(grep -cF "agy worker agy-a ended a turn" "$pending/message")" -eq 1 ] &&
    [ "$(grep -cF "agy worker agy-b ended a turn" "$pending/message")" -eq 1 ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/agy-agy-a.json" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/agy-agy-b.json" ]
}
assert_ok "(3) urgent agy-b QUESTION: wake preserves deferred agy-a routine turn even after agy-a resumes working" check_3_two_workers_merge

PATH="$agy_bin:$PATH" FAKE_AGY_DIR="$repo_root" FAKE_AGY_CONV_1="conv-agy-a" FAKE_AGY_STATUS_1="working" FAKE_AGY_SEQ=1 \
  FAKE_AGY_CONV_2="conv-agy-b" FAKE_AGY_STATUS_2="idle" FAKE_AGY_SEQ_2=1 \
  FAKE_REAL_AGY_RECORDS_FILE="$FAKE_WORKERS_LIST" \
  run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
check_3_two_workers_ack() {
  [ ! -d "$pending" ] &&
    [ "$(jq -r '.told' "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/agy-agy-a.json")" = "1@2026-01-01T00:00:01Z" ] &&
    [ "$(jq -r '.seq' "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/agy-agy-a.json")" = "1" ] &&
    [ "$(jq -r '.worked' "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/agy-agy-a.json")" = "1" ] &&
    [ "$(jq -r '.kind' "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/agy-agy-b.json")" = "QUESTION" ]
}
assert_ok "(3) ack commits merged agy-a bookmark (told + worked) and agy-b QUESTION bookmark" check_3_two_workers_ack
rm -f "$agy_a_rec" "$agy_b_rec"

# ---------------------------------------------------------------------------
# 4. Digest flushes all accumulated routine items in 1 wake after --digest-every,
#    with crash-during-wait and crash-before-ack replay safety
# ---------------------------------------------------------------------------
reset_state
cat > "$work/digest-custom.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-d1\n' > "$ANDERTON_PROBE_STAGE/digest-bm"
echo "Routine digest custom item"
EOF
chmod +x "$work/digest-custom.sh"
write_codex_claim "$(jq -nc --arg c "$work/digest-custom.sh" '{command:$c, every:60}')" 2
printf 'Worker w1 has been idle 25m since its last report and is not closed.\n' > "$FAKE_FINISHED_OUT"

run_codex_watch_until 25 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(4) routine items saved to digest queue before interval elapses (pre-crash)" \
  eval '[ ! -d "$pending" ] && [ -f "$digest_dir/since" ] && [ -d "$digest_dir/probes/custom/run" ] && [ -d "$digest_dir/probes/finished/run" ]'

sleep 2.2
run_codex_watch_until 40 pending_and_digest_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_4_flush() {
  [ -f "$pending/message" ] &&
    grep -qF "Anderton watch: routine digest (batched updates)." "$pending/message" &&
    grep -qF "Routine digest custom item" "$pending/message" &&
    grep -qF "Worker w1 has been idle 25m" "$pending/message" &&
    [ ! -d "$digest_dir" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/digest-bm" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/finished-w1" ]
}
assert_ok "(4) restarted watch flushes accumulated routine items in 1 digest wake after interval elapses" check_4_flush

# Crash before ack -> replay preserves exact digest wake; ack commits both bookmarks!
saved_digest_msg=$(cat "$pending/message")
rm -f "$FAKE_NOTICE_LOG"
notice_attempted() { [ -s "$FAKE_NOTICE_LOG" ]; }
run_codex_watch_until 40 notice_attempted ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(4) crash before ack replays exact digest wake without advancing bookmarks" \
  eval '[ "$(cat "$pending/message")" = "$saved_digest_msg" ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/digest-bm" ]'

run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
assert_ok "(4) ack of digest wake commits all accumulated routine bookmarks" \
  eval '[ ! -d "$pending" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/digest-bm" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/finished-w1" ]'

# Replacing custom probe command drops stale deferred custom digest item cleanly.
reset_state
write_codex_claim "$(jq -nc --arg c "$work/digest-custom.sh" '{command:$c, every:60}')" 300
run_codex_watch_until 25 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
cat > "$work/replacement-custom.sh" <<'EOF'
#!/usr/bin/env bash
echo "[urgent] Replacement probe item"
EOF
chmod +x "$work/replacement-custom.sh"
write_codex_claim "$(jq -nc --arg c "$work/replacement-custom.sh" '{command:$c, every:60}')" 300
rm -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last"
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(4) replaced custom probe drops stale deferred custom item" \
  eval 'grep -qF "[urgent] Replacement probe item" "$pending/message" && ! grep -qF "Routine digest custom item" "$pending/message"'

# Quiet rerun of a source with a deferred digest item preserves the deferred item and does not commit bookmarks.
reset_state
cat > "$work/quiet-after-routine.sh" <<EOF
#!/usr/bin/env bash
if [ ! -e "$work/go-quiet" ]; then
  printf 'bm-qr\n' > "\$ANDERTON_PROBE_STAGE/qr-bm"
  echo "Undelivered routine item"
else
  printf 'bm-quiet-overwrite\n' > "\$ANDERTON_PROBE_STAGE/qr-bm"
fi
EOF
chmod +x "$work/quiet-after-routine.sh"
rm -f "$work/go-quiet"
write_codex_claim "$(jq -nc --arg c "$work/quiet-after-routine.sh" '{command:$c, every:1}')" 300
run_codex_watch_until 25 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
: > "$work/go-quiet"
rm -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last"
run_codex_watch_until 15 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(4) quiet rerun does not erase deferred digest item or advance its bookmark" \
  eval '[ ! -d "$pending" ] && [ -d "$digest_dir/probes/custom/run" ] && grep -qF "Undelivered routine item" "$digest_dir/probes/custom/news" && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/qr-bm" ]'

# Crash artifacts (missing since, stray .old dir, corrupt empty news) recover safely without committing bookmarks.
rm -f "$digest_dir/since"
mkdir -p "$digest_dir/probes/custom.old/run/stage" "$digest_dir/probes/finished/run/stage"
printf 'bm-old\n' > "$digest_dir/probes/custom.old/run/stage/qr-bm"
printf 'bm-corrupt\n' > "$digest_dir/probes/finished/run/stage/corrupt-bm"
printf '%s' "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe" > "$digest_dir/probes/finished/probe-dir"
: > "$digest_dir/probes/finished/news"
: > "$digest_dir/probes/finished/told"
: > "$digest_dir/probes/finished/flagged"
: > "$digest_dir/probes/finished/flagged-set"
: > "$digest_dir/probes/finished/alert"
: > "$digest_dir/probes/finished/why"
printf '1' > "$digest_dir/probes/finished/commit"
: > "$digest_dir/probes/finished/probe-cmd"
: > "$digest_dir/probes/finished/routed"
: > "$digest_dir/probes/finished/prev-last"
run_codex_watch_until 15 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(4) crash recovery removes stray .old dir, repairs missing since, and never commits corrupt empty digest entry" \
  eval '[ -s "$digest_dir/since" ] && [ ! -e "$digest_dir/probes/custom.old" ] && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/corrupt-bm" ]'

# Mid-replacement crash (live probes/custom moved to .old.<pid>.custom before .save.* took its place) must recover
# .old.* BEFORE any due quiet probe runs, so the due quiet sweep cannot commit a newer bookmark ahead of delivery.
reset_state
cat > "$work/quiet-after-crash.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-newer-quiet\n' > "$ANDERTON_PROBE_STAGE/crash-old-bm"
EOF
chmod +x "$work/quiet-after-crash.sh"
write_codex_claim "$(jq -nc --arg c "$work/quiet-after-crash.sh" '{command:$c, every:1}')" 2
mkdir -p "$CLAUDE_CONFIG_DIR/anderton/$key.probe" "$digest_dir/probes" \
  "$digest_dir/.old.99999.custom/run/stage" "$digest_dir/.save.aborted/run"
printf '1\n' > "$digest_dir/since"
printf 'bm-old-recover\n' > "$digest_dir/.old.99999.custom/run/stage/crash-old-bm"
printf 'Recovered routine line from .old\n' > "$digest_dir/.old.99999.custom/run/out"
printf '%s' "$CLAUDE_CONFIG_DIR/anderton/$key.probe" > "$digest_dir/.old.99999.custom/probe-dir"
printf 'Recovered routine line from .old' > "$digest_dir/.old.99999.custom/news"
printf 'Recovered routine line from .old' > "$digest_dir/.old.99999.custom/told"
: > "$digest_dir/.old.99999.custom/flagged"
: > "$digest_dir/.old.99999.custom/flagged-set"
: > "$digest_dir/.old.99999.custom/alert"
: > "$digest_dir/.old.99999.custom/why"
printf '1' > "$digest_dir/.old.99999.custom/commit"
printf '%s' "$work/quiet-after-crash.sh" > "$digest_dir/.old.99999.custom/probe-cmd"
printf '0' > "$digest_dir/.old.99999.custom/routed"
printf '' > "$digest_dir/.old.99999.custom/prev-last"
printf '1' > "$digest_dir/.old.99999.custom/has-stage"
run_codex_watch_until 40 pending_and_digest_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(4) crash recovery restores .old.* BEFORE due quiet probe runs and prevents premature bookmark commit" \
  eval '[ -f "$pending/message" ] && grep -qF "Recovered routine line from .old" "$pending/message" && [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/crash-old-bm" ]'
run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
assert_ok "(4) ack of recovered .old.* digest wake commits recovered bookmark (not quiet sweep)" \
  eval '[ ! -d "$pending" ] && [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/crash-old-bm" 2>/dev/null)" = "bm-old-recover" ]'

# ---------------------------------------------------------------------------
# 5. --digest-every 0 (and ANDERTON_DIGEST_EVERY=0) disables deferral
# ---------------------------------------------------------------------------
reset_state
write_codex_claim "$(jq -nc --arg c "$work/routine-custom.sh" '{command:$c, every:60}')" 0
run_codex_watch_until 40 pending_ready ANDERTON_DIGEST_EVERY=300 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(5) per-claim --digest-every 0 overrides ANDERTON_DIGEST_EVERY=300 for immediate delivery" \
  eval '[ -f "$pending/message" ] && grep -qF "Routine untagged custom chatter line" "$pending/message" && grep -qF "your probe found something new" "$pending/message"'

reset_state
write_codex_claim "$(jq -nc --arg c "$work/routine-custom.sh" '{command:$c, every:60}')" null
run_codex_watch_until 40 pending_ready ANDERTON_DIGEST_EVERY=0 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(5) ANDERTON_DIGEST_EVERY=0 disables deferral when claim sets no digestEvery" \
  eval '[ -f "$pending/message" ] && grep -qF "Routine untagged custom chatter line" "$pending/message"'

# ---------------------------------------------------------------------------
# 6. Cross-runtime verification: Claude and agy runtimes
# ---------------------------------------------------------------------------
# 6a. Claude runtime: routine waits for digestEvery=2, then flushes with exit 2 and commits bookmark.
reset_state
spawn; p_cl=$pid
cl_sid="claude-pace-1"
cl_transcript="$CLAUDE_CONFIG_DIR/projects/example/$cl_sid.jsonl"
mkdir -p "$(dirname "$cl_transcript")"
: > "$cl_transcript"
jq -nc --argjson pid "$p_cl" --arg sid "$cl_sid" --arg cwd "$repo_root" \
  '{pid:$pid, sessionId:$sid, cwd:$cwd, name:"lead-cl-pace", startedAt:((now * 1000) | floor), status:"idle"}' \
  > "$CLAUDE_CONFIG_DIR/sessions/$p_cl.json"
jq -nc --arg root "$repo_root" --argjson pid "$p_cl" --arg sid "$cl_sid" --arg cmd "$work/digest-custom.sh" \
  '{root:$root, scope:null, provider:"claude", sessionId:$sid, pid:$pid, name:"lead-cl-pace", claimId:"claim-cl-pace", inbox:"mailbox-1", probe:{command:$cmd, every:60}, digestEvery:2}' \
  > "$claim"

t_cl0=$(date +%s)
set +e
cl_out=$(jq -nc --arg sid "$cl_sid" --arg cwd "$repo_root" --arg t "$cl_transcript" \
  '{session_id:$sid, cwd:$cwd, transcript_path:$t, hook_event_name:"Stop"}' |
  env CLAUDE_PID="$p_cl" ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0 "$fake_bin/watch.sh" 2>&1)
cl_rc=$?
set -e
cl_elapsed=$(( $(date +%s) - t_cl0 ))
check_6_claude() {
  [ "$cl_rc" -eq 2 ] &&
    [ "$cl_elapsed" -ge 2 ] &&
    printf '%s\n' "$cl_out" | grep -qF "Anderton watch: routine digest (batched updates)." &&
    printf '%s\n' "$cl_out" | grep -qF "Routine digest custom item" &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/digest-bm" ] &&
    [ ! -d "$digest_dir" ]
}
assert_ok "(6) Claude runtime defers routine probe for digestEvery=2, flushes digest wake, commits bookmark" check_6_claude

# 6b. agy runtime: routine waits for digestEvery=3, stages into pending with Anderton notice prefix, commits only after received-<id>.
reset_state
spawn; p_agy=$pid
p_agy_start=$(bash -c '. "$1/session-lib.sh" && proc_start "$2"' _ "$scripts" "$p_agy")
agy_sid="agy-$p_agy-pace"
agy_pending="$CLAUDE_CONFIG_DIR/anderton/$key.$agy_sid.pending"
rm -rf "$agy_pending"
jq -nc --arg root "$repo_root" --arg sid "$agy_sid" --argjson apid "$p_agy" --arg astart "$p_agy_start" --arg cmd "$work/digest-custom.sh" \
  '{root:$root, scope:null, provider:"agy", sessionId:$sid, agyPid:$apid, agyStart:$astart, pane:"w2:p1", socket:"/nonexistent/herdr.sock", dir:$root, name:"lead-agy-pace", claimId:"claim-agy-pace", probe:{command:$cmd, every:60}, digestEvery:3}' \
  > "$claim"
(trap - EXIT; exec env ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0 "$fake_bin/watch.sh" --agy "$claim") > "$work/agy-pace.out" 2>&1 &
awp=$!
sleepers="$sleepers $awp"
for _ in $(seq 1 25); do [ -f "$digest_dir/since" ] && break; sleep 0.1; done
agy_deferred_ok=0
if [ -f "$digest_dir/since" ] && [ ! -d "$agy_pending" ]; then agy_deferred_ok=1; fi
for _ in $(seq 1 50); do [ -f "$agy_pending/message" ] && break; sleep 0.1; done
check_6_agy_stage() {
  [ "$agy_deferred_ok" -eq 1 ] &&
    [ -f "$agy_pending/message" ] &&
    grep -qF "Anderton notice " "$agy_pending/message" &&
    grep -qF "Anderton watch: routine digest (batched updates)." "$agy_pending/message" &&
    grep -qF "Routine digest custom item" "$agy_pending/message" &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/digest-bm" ]
}
assert_ok "(6) agy runtime defers routine probe, then stages digest notice holding bookmark pre-ack" check_6_agy_stage

agy_nid=$(cat "$agy_pending/id" 2>/dev/null || true)
[ -z "$agy_nid" ] || : > "$agy_pending/received-$agy_nid"
for _ in $(seq 1 30); do [ ! -d "$agy_pending" ] && break; sleep 0.1; done
kill "$awp" 2>/dev/null || true
wait "$awp" 2>/dev/null || true
assert_ok "(6) agy runtime commits digest bookmark only after received-<id> ack" \
  eval '[ ! -d "$agy_pending" ] && [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/digest-bm" ]'

# ---------------------------------------------------------------------------
# 7. Post-compaction hook (--claude-compact) and self-polling timer gates
# ---------------------------------------------------------------------------
# 7a. --claude-compact prints handoff.sh show for active Claude Anderton and nothing for non-holder.
reset_state
jq -nc --arg root "$repo_root" --argjson pid "$p_cl" --arg sid "$cl_sid" --arg cmd "$work/digest-custom.sh" \
  '{root:$root, scope:null, provider:"claude", sessionId:$sid, pid:$pid, name:"lead-cl-pace", claimId:"claim-cl-compact", inbox:"mailbox-1", probe:{command:$cmd, every:60}}' \
  > "$claim"
compact_out=$(jq -nc --arg sid "$cl_sid" --arg cwd "$repo_root" '{session_id:$sid, cwd:$cwd, source:"compact"}' |
  env CLAUDE_PID="$p_cl" "$scripts/watch.sh" --claude-compact 2>&1)
assert_ok "(7) watch.sh --claude-compact instructs active Claude Anderton to run handoff.sh show" \
  eval 'printf "%s\n" "$compact_out" | grep -qF "handoff.sh show" && printf "%s\n" "$compact_out" | grep -qF "waiting.sh --workers"'

compact_non=$(jq -nc --arg sid "unrelated-session" --arg cwd "$repo_root" '{session_id:$sid, cwd:$cwd, source:"compact"}' |
  "$scripts/watch.sh" --claude-compact 2>&1)
assert_ok "(7) watch.sh --claude-compact prints nothing for non-Anderton sessions" test -z "$compact_non"

# 7b. Claude timer-gate.sh + Stop turn lock: recurring CronCreate is always refused on a probed role;
# one-shot reminders (including "vote in the poll" and multiple reminders in the same human turn) are allowed
# during an active human turn, refused on autonomous/timer/watch turns after Stop locks the human turn (or on a
# task-notification wake), and allowed again once a new human turn arrives.
rm -f "${claim%.json}.oneshot-timer"
printf '%s\n' '{"type":"user","uuid":"u1","message":{"role":"user","content":"Remind me at noon to vote in the poll and at 5pm about sign-off"}}' > "$cl_transcript"
set +e
tg_probed=$(jq -nc --arg cwd "$repo_root" --arg t "$cl_transcript" \
  '{cwd:$cwd, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"*/5 * * * *", prompt:"Remind me at 4pm"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_probed_rc=$?
tg_poll_word=$(jq -nc --arg cwd "$repo_root" --arg t "$cl_transcript" \
  '{cwd:$cwd, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"0 12 * * *", recurring:false, prompt:"Remind me at noon to vote in the poll"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_poll_word_rc=$?
tg_second_same_turn=$(jq -nc --arg cwd "$repo_root" --arg t "$cl_transcript" \
  '{cwd:$cwd, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"0 17 * * *", recurring:false, prompt:"Remind Alice at 5pm about release sign-off"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_second_same_turn_rc=$?
set -e
assert_ok "(7) timer-gate.sh blocks recurring CronCreate (exit 2) during a human turn on probed Claude Anderton" \
  eval '[ "$tg_probed_rc" -eq 2 ] && printf "%s\n" "$tg_probed" | grep -qF "already has a --probe"'
assert_ok "(7) timer-gate.sh allows one-shot 'Remind me at noon to vote in the poll' during an active human turn" \
  eval '[ "$tg_poll_word_rc" -eq 0 ] && [ -z "$tg_poll_word" ]'
assert_ok "(7) timer-gate.sh allows a second one-shot reminder in the same active human turn" \
  eval '[ "$tg_second_same_turn_rc" -eq 0 ] && [ -z "$tg_second_same_turn" ]'

# Stop ends human turn u1 and locks u1; subsequent autonomous/timer/watch turns cannot arm any one-shot.
(
  trap - EXIT
  jq -nc --arg sid "$cl_sid" --arg cwd "$repo_root" --arg t "$cl_transcript" \
    '{session_id:$sid, cwd:$cwd, transcript_path:$t, hook_event_name:"Stop"}' |
    exec env CLAUDE_PID="$p_cl" ANDERTON_WATCH_TICK=60 "$fake_bin/watch.sh"
) >/dev/null 2>&1 &
cl_stop_wp=$!
for _ in $(seq 1 30); do [ -f "${claim%.json}.oneshot-timer" ] && break; sleep 0.1; done
kill "$cl_stop_wp" 2>/dev/null || true
wait "$cl_stop_wp" 2>/dev/null || true
set +e
tg_quiet_after_stop=$(jq -nc --arg cwd "$repo_root" --arg t "$cl_transcript" \
  '{cwd:$cwd, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"5 16 * * *", recurring:false, prompt:"Quiet."}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_quiet_after_stop_rc=$?
tg_build_after_stop=$(jq -nc --arg cwd "$repo_root" --arg t "$cl_transcript" \
  '{cwd:$cwd, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"10 16 * * *", recurring:false, prompt:"See whether the build passed"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_build_after_stop_rc=$?
# Defense-in-depth: non-human origins (auto-continuation, peer, task-notification) and unreadable/empty transcripts
# must all be refused even without the Stop lock file.
printf '%s\n' '{"type":"user","uuid":"ac1","origin":{"kind":"auto-continuation"},"message":{"role":"user","content":"Continue."}}' >> "$cl_transcript"
tg_autocont=$(jq -nc --arg cwd "$repo_root" --arg sid "$cl_sid" --arg t "$cl_transcript" \
  '{cwd:$cwd, session_id:$sid, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"12 16 * * *", recurring:false, prompt:"Quiet."}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_autocont_rc=$?
printf '%s\n' '{"type":"user","uuid":"pr1","origin":{"kind":"peer"},"message":{"role":"user","content":"Peer message from another session"}}' >> "$cl_transcript"
tg_peer_origin=$(jq -nc --arg cwd "$repo_root" --arg sid "$cl_sid" --arg t "$cl_transcript" \
  '{cwd:$cwd, session_id:$sid, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"13 16 * * *", recurring:false, prompt:"Quiet."}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_peer_origin_rc=$?
printf '%s\n' '{"type":"user","uuid":"tm1","message":{"role":"user","content":"<teammate-message teammate_id=\"helper\">Done</teammate-message>"}}' >> "$cl_transcript"
tg_teammate_attr=$(jq -nc --arg cwd "$repo_root" --arg sid "$cl_sid" --arg t "$cl_transcript" \
  '{cwd:$cwd, session_id:$sid, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"14 16 * * *", recurring:false, prompt:"Quiet."}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_teammate_attr_rc=$?
rm -f "${claim%.json}.oneshot-timer"
printf '%s\n' '{"type":"user","uuid":"n1","message":{"role":"user","content":"<task-notification>timer fired</task-notification>"}}' >> "$cl_transcript"
tg_task_notif=$(jq -nc --arg cwd "$repo_root" --arg sid "$cl_sid" --arg t "$cl_transcript" \
  '{cwd:$cwd, session_id:$sid, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"15 16 * * *", recurring:false, prompt:"Quiet."}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_task_notif_rc=$?
tg_missing_transcript=$(jq -nc --arg cwd "$repo_root" --arg sid "$cl_sid" --arg t "$work/nonexistent-transcript.jsonl" \
  '{cwd:$cwd, session_id:$sid, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"16 16 * * *", recurring:false, prompt:"Remind Alice at 6pm"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_missing_transcript_rc=$?
: > "$work/empty-transcript.jsonl"
tg_empty_transcript=$(jq -nc --arg cwd "$repo_root" --arg sid "$cl_sid" --arg t "$work/empty-transcript.jsonl" \
  '{cwd:$cwd, session_id:$sid, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"17 16 * * *", recurring:false, prompt:"Remind Alice at 6pm"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_empty_transcript_rc=$?
printf '%s\n' '{"type":"user","uuid":"u-unreadable","message":{"role":"user","content":"Remind Alice at 6pm"}}' > "$work/unreadable-transcript.jsonl"
chmod 000 "$work/unreadable-transcript.jsonl"
tg_unreadable_transcript=$(jq -nc --arg cwd "$repo_root" --arg sid "$cl_sid" --arg t "$work/unreadable-transcript.jsonl" \
  '{cwd:$cwd, session_id:$sid, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"18 16 * * *", recurring:false, prompt:"Remind Alice at 6pm"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_unreadable_transcript_rc=$?
chmod 600 "$work/unreadable-transcript.jsonl"
printf '%s\n' '{"type":"user","uuid":"u2","origin":{"kind":"human"},"message":{"role":"user","content":"Also remind me at 6pm"}}' >> "$cl_transcript"
tg_next_turn=$(jq -nc --arg cwd "$repo_root" --arg sid "$cl_sid" --arg t "$cl_transcript" \
  '{cwd:$cwd, session_id:$sid, transcript_path:$t, tool_name:"CronCreate", tool_input:{cron:"0 18 * * *", recurring:false, prompt:"Remind Alice at 6pm"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_next_turn_rc=$?
set -e
assert_ok "(7) timer-gate.sh refuses one-shot 'Quiet.' on autonomous turn after Stop locks human turn" \
  eval '[ "$tg_quiet_after_stop_rc" -eq 2 ] && printf "%s\n" "$tg_quiet_after_stop" | grep -qF "active human turn"'
assert_ok "(7) timer-gate.sh refuses one-shot 'See whether the build passed' after Stop locks human turn" \
  eval '[ "$tg_build_after_stop_rc" -eq 2 ] && printf "%s\n" "$tg_build_after_stop" | grep -qF "active human turn"'
assert_ok "(7) timer-gate.sh refuses one-shot on auto-continuation entry after u1 locked" \
  eval '[ "$tg_autocont_rc" -eq 2 ] && printf "%s\n" "$tg_autocont" | grep -qF "active human turn"'
assert_ok "(7) timer-gate.sh refuses one-shot on peer origin entry after u1 locked" \
  eval '[ "$tg_peer_origin_rc" -eq 2 ] && printf "%s\n" "$tg_peer_origin" | grep -qF "active human turn"'
assert_ok "(7) timer-gate.sh refuses one-shot on origin-less <teammate-message ...> with attributes after u1 locked" \
  eval '[ "$tg_teammate_attr_rc" -eq 2 ] && printf "%s\n" "$tg_teammate_attr" | grep -qF "active human turn"'
assert_ok "(7) timer-gate.sh refuses one-shot on task-notification wake even without Stop lock file" \
  eval '[ "$tg_task_notif_rc" -eq 2 ] && printf "%s\n" "$tg_task_notif" | grep -qF "active human turn"'
assert_ok "(7) timer-gate.sh refuses one-shot when transcript is missing" \
  eval '[ "$tg_missing_transcript_rc" -eq 2 ] && printf "%s\n" "$tg_missing_transcript" | grep -qF "active human turn"'
assert_ok "(7) timer-gate.sh refuses one-shot when transcript is empty (0 bytes)" \
  eval '[ "$tg_empty_transcript_rc" -eq 2 ] && printf "%s\n" "$tg_empty_transcript" | grep -qF "active human turn"'
if [ "$(id -u)" != 0 ]; then
  assert_ok "(7) timer-gate.sh refuses one-shot when transcript file exists but is unreadable (chmod 000)" \
    eval '[ "$tg_unreadable_transcript_rc" -eq 2 ] && printf "%s\n" "$tg_unreadable_transcript" | grep -qF "active human turn"'
fi
assert_ok "(7) timer-gate.sh allows a new one-shot deadline reminder after a new human turn" \
  eval '[ "$tg_next_turn_rc" -eq 0 ] && [ -z "$tg_next_turn" ]'

jq 'del(.probe)' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
set +e
tg_unprobed=$(jq -nc --arg cwd "$repo_root" '{cwd:$cwd, tool_name:"CronCreate", tool_input:{cron:"*/5 * * * *"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_unprobed_rc=$?
set -e
assert_ok "(7) timer-gate.sh allows CronCreate on unprobed Claude Anderton" \
  eval '[ "$tg_unprobed_rc" -eq 0 ] && [ -z "$tg_unprobed" ]'

# 7c. agy --agy-timer-gate + --agy-stop turn lock: recurring CronExpression is always denied on a probed role;
# one-shot DurationSeconds reminders (including "vote in the poll" and multiple reminders in the same human turn)
# are allowed during an active human turn, denied on autonomous/timer/watch turns after Stop locks the human turn,
# and allowed again after a new USER_INPUT turn.
mkdir -p "$work/agy-proc"
cp "$(command -v bash)" "$work/agy-proc/agy"
gate_sock="$work/gate-herdr.sock"
: > "$gate_sock"
gate_log="$HOME/.gemini/antigravity-cli/brain/conv-gate-1/.system_generated/logs/transcript_full.jsonl"
mkdir -p "$(dirname "$gate_log")"
printf '%s\n' '{"step_index":1,"type":"USER_INPUT","created_at":"2026-01-01T00:00:01Z","content":"Remind me at noon to vote in the poll and at 5pm about sign-off"}' > "$gate_log"
run_under_agy() {
  local flag=$1 payload=$2
  (
    cd "$repo_root"
    printf '%s' "$payload" | "$work/agy-proc/agy" -c '
      self_start=$(. "$1/session-lib.sh" && proc_start "$$")
      jq --argjson apid "$$" --arg astart "$self_start" ".agyPid = \$apid | .agyStart = \$astart" "$2" > "$2.tmp" && mv -f "$2.tmp" "$2"
      env HERDR_PANE_ID="w2:p1" HERDR_SOCKET_PATH="$3" ANTIGRAVITY_CONVERSATION_ID="conv-gate-1" "$1/watch.sh" "$4"
    ' agy "$scripts" "$claim" "$gate_sock" "$flag"
  )
}
rm -f "${claim%.json}.oneshot-timer"
jq -nc --arg root "$repo_root" --arg sid "agy-gate-1" --arg sock "$gate_sock" --arg cmd "$work/digest-custom.sh" \
  '{root:$root, scope:null, provider:"agy", sessionId:$sid, agyPid:1, agyStart:"0", pane:"w2:p1", socket:$sock, dir:$root, name:"lead-agy-gate", claimId:"claim-agy-gate", agyConversation:"conv-gate-1", probe:{command:$cmd, every:60}}' \
  > "$claim"
agy_cron_deny=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"CronExpression":"*/5 * * * *","Prompt":"Remind Alice at 4pm"}}}')
assert_ok "(7) watch.sh --agy-timer-gate denies recurring CronExpression during a human turn on probed agy Anderton" \
  eval '[ "$(printf "%s" "$agy_cron_deny" | jq -r .decision)" = deny ] && printf "%s" "$agy_cron_deny" | jq -r .reason | grep -qF "already has a --probe"'

agy_poll_word_ok=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":300,"Prompt":"Remind me at noon to vote in the poll"}}}')
assert_ok "(7) watch.sh --agy-timer-gate allows one-shot 'Remind me at noon to vote in the poll' during an active human turn" \
  test "$agy_poll_word_ok" = "{}"

agy_second_ok=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":600,"Prompt":"Remind Alice at 5pm about release sign-off"}}}')
assert_ok "(7) watch.sh --agy-timer-gate allows a second one-shot reminder in the same active human turn" \
  test "$agy_second_ok" = "{}"

# Stop ends human turn step 1 and locks it; stop any background watch agy_stop spawned in this fixture.
run_under_agy --agy-stop '{"hookEventName":"Stop","conversationId":"conv-gate-1","executionNum":0}' >/dev/null
gate_agy_wp=$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)
[ -z "$gate_agy_wp" ] || kill "$gate_agy_wp" 2>/dev/null || true

printf '%s\n' '{"step_index":2,"type":"SYSTEM_MESSAGE","created_at":"2026-01-01T00:05:00Z","content":"timer fired"}' >> "$gate_log"
agy_quiet_deny=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":60,"Prompt":"Quiet."}}}')
assert_ok "(7) watch.sh --agy-timer-gate denies one-shot 'Quiet.' after Stop locks human turn" \
  eval '[ "$(printf "%s" "$agy_quiet_deny" | jq -r .decision)" = deny ] && printf "%s" "$agy_quiet_deny" | jq -r .reason | grep -qF "active human turn"'

agy_build_deny=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":60,"Prompt":"See whether the build passed"}}}')
assert_ok "(7) watch.sh --agy-timer-gate denies one-shot 'See whether the build passed' after Stop locks human turn" \
  eval '[ "$(printf "%s" "$agy_build_deny" | jq -r .decision)" = deny ] && printf "%s" "$agy_build_deny" | jq -r .reason | grep -qF "active human turn"'

# Empty, whitespace-only, or missing USER_INPUT content after SYSTEM_MESSAGE & locked step 1 must never unlock.
cp "$gate_log" "$gate_log.saved"
printf '%s\n' '{"step_index":3,"type":"USER_INPUT","created_at":"2026-01-01T00:05:10Z","content":""}' >> "$gate_log"
agy_empty_input_deny=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":60,"Prompt":"Quiet."}}}')
assert_ok "(7) watch.sh --agy-timer-gate denies one-shot when USER_INPUT has empty content" \
  eval '[ "$(printf "%s" "$agy_empty_input_deny" | jq -r .decision)" = deny ] && printf "%s" "$agy_empty_input_deny" | jq -r .reason | grep -qF "active human turn"'

printf '%s\n' '{"step_index":4,"type":"USER_INPUT","created_at":"2026-01-01T00:05:20Z","content":"   \t\n  "}' >> "$gate_log"
printf '%s\n' '{"step_index":5,"type":"USER_INPUT","created_at":"2026-01-01T00:05:30Z"}' >> "$gate_log"
agy_blank_input_deny=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":60,"Prompt":"Quiet."}}}')
assert_ok "(7) watch.sh --agy-timer-gate denies one-shot when USER_INPUT has whitespace-only or missing content" \
  eval '[ "$(printf "%s" "$agy_blank_input_deny" | jq -r .decision)" = deny ] && printf "%s" "$agy_blank_input_deny" | jq -r .reason | grep -qF "active human turn"'

# Missing/unreadable transcript log, SYSTEM_MESSAGE after USER_INPUT with NO Stop lock, and SYSTEM_MESSAGE-only log must all be refused.
rm -f "$gate_log"
agy_nolog_deny=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":60,"Prompt":"Quiet."}}}')
assert_ok "(7) watch.sh --agy-timer-gate denies one-shot when transcript log is missing/unreadable" \
  eval '[ "$(printf "%s" "$agy_nolog_deny" | jq -r .decision)" = deny ] && printf "%s" "$agy_nolog_deny" | jq -r .reason | grep -qF "active human turn"'

rm -f "${claim%.json}.oneshot-timer"
cp "$gate_log.saved" "$gate_log"
agy_sys_unlocked_deny=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":60,"Prompt":"Quiet."}}}')
assert_ok "(7) watch.sh --agy-timer-gate denies one-shot on SYSTEM_MESSAGE after USER_INPUT even without Stop lock" \
  eval '[ "$(printf "%s" "$agy_sys_unlocked_deny" | jq -r .decision)" = deny ] && printf "%s" "$agy_sys_unlocked_deny" | jq -r .reason | grep -qF "active human turn"'

printf '%s\n' '{"step_index":1,"type":"SYSTEM_MESSAGE","created_at":"2026-01-01T00:05:00Z","content":"timer fired"}' > "$gate_log"
agy_sysonly_deny=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":60,"Prompt":"Quiet."}}}')
assert_ok "(7) watch.sh --agy-timer-gate denies one-shot on SYSTEM_MESSAGE-only transcript with no USER_INPUT" \
  eval '[ "$(printf "%s" "$agy_sysonly_deny" | jq -r .decision)" = deny ] && printf "%s" "$agy_sysonly_deny" | jq -r .reason | grep -qF "active human turn"'
mv -f "$gate_log.saved" "$gate_log"

printf '%s\n' '{"step_index":3,"type":"USER_INPUT","created_at":"2026-01-01T00:06:00Z","content":"Also remind me at 6pm"}' >> "$gate_log"
agy_next_ok=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":600,"Prompt":"Remind Alice at 6pm"}}}')
assert_ok "(7) watch.sh --agy-timer-gate allows a new one-shot deadline reminder after a new USER_INPUT turn" \
  test "$agy_next_ok" = "{}"

agy_other_tool=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}')
assert_ok "(7) watch.sh --agy-timer-gate returns {} for non-schedule tools" test "$agy_other_tool" = "{}"

jq 'del(.probe)' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
agy_unprobed=$(run_under_agy --agy-timer-gate '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"CronExpression":"*/5 * * * *"}}}')
assert_ok "(7) watch.sh --agy-timer-gate returns {} on unprobed agy Anderton" test "$agy_unprobed" = "{}"

agy_empty=$("$scripts/watch.sh" --agy-timer-gate < /dev/null)
assert_ok "(7) watch.sh --agy-timer-gate returns {} on empty input" test "$agy_empty" = "{}"

# 7d. claim.sh --probe on an agy session requires the PreToolUse schedule timer-gate hook in hooks.json,
# refusing legacy Stop-only registrations with an upgrade instruction while still allowing unprobed claims.
reset_state
rm -f "$claim"
claim_guard="$work/claim-guard"
mkdir -p "$claim_guard/plugins/workflow-agents/hooks" "$work/claim-bin" "$HOME/.gemini/config"
cat > "$claim_guard/plugins/workflow-agents/hooks/agy-guard.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
printf 'export const WATCHDOG_SECONDS = 3630;\n' > "$claim_guard/plugins/workflow-agents/hooks/agy-supervisor.ts"
printf '#!/bin/sh\nexit 0\n' > "$work/claim-bin/bun"
cat > "$work/claim-bin/herdr" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "pane get")
    jq -nc --arg p "$3" '{result:{pane:{pane_id:$p}}}'
    exit 0
    ;;
  "agent get")
    jq -nc --arg dir "$CLAIM_AGY_DIR" --arg p "$3" \
      '{result:{agent:{agent:"agy",agent_status:"working",pane_id:$p,cwd:$dir}}}'
    exit 0
    ;;
  "pane process-info")
    printf '{"result":{"process_info":{"foreground_process_group_id":%s,"foreground_processes":[{"name":"agy","pid":%s}]}}}\n' \
      "$CLAIM_AGY_PID" "$CLAIM_AGY_PID"
    exit 0
    ;;
esac
exit 0
EOF
chmod +x "$claim_guard/plugins/workflow-agents/hooks/agy-guard.sh" "$work/claim-bin/bun" "$work/claim-bin/herdr"
: > "$HOME/.gemini/config/.migrated"
printf '{}' > "$HOME/.gemini/config/hooks.json"
PATH="$work/claim-bin:$PATH" "$scripts/agy-hooks.sh" register --guard "$claim_guard" >/dev/null
PATH="$work/claim-bin:$PATH" "$scripts/agy-hooks.sh" skill >/dev/null
chmod u+w "$HOME/.gemini/config/hooks.json"
jq -c --arg k agent-anderton-agy-inbox --arg cmd "/bin/bash $(cd "$scripts" && pwd -P)/watch.sh --agy-stop" \
  '.[$k] = {Stop: [{type: "command", command: $cmd, timeout: 10}]}' \
  "$HOME/.gemini/config/hooks.json" > "$HOME/.gemini/config/hooks.json.tmp"
mv -f "$HOME/.gemini/config/hooks.json.tmp" "$HOME/.gemini/config/hooks.json"
chmod 0444 "$HOME/.gemini/config/hooks.json"

# Seed existing probe state files so we verify a rejected claim never clears them.
mkdir -p "$CLAUDE_CONFIG_DIR/anderton/$key.probe"
printf '2\n' > "$CLAUDE_CONFIG_DIR/anderton/$key.probe/failures"
printf 'prior-alert\n' > "$CLAUDE_CONFIG_DIR/anderton/$key.probe/alerted"
printf 'prior-told\n' > "$CLAUDE_CONFIG_DIR/anderton/$key.probe/told"
printf '123456\n' > "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last"

set +e
claim_probed_legacy=$(
  cd "$repo_root"
  "$work/agy-proc/agy" -c '
    env PATH="$1:$PATH" CLAIM_AGY_DIR="$5" CLAIM_AGY_PID="$$" ANDERTON_AGY_DIR="$5" \
      HERDR_PANE_ID="w2:p1" HERDR_SOCKET_PATH="$2" ANTIGRAVITY_CONVERSATION_ID="conv-claim-1" \
      "$3/claim.sh" --probe "$4" 2>&1
  ' agy "$work/claim-bin" "$gate_sock" "$scripts" "$work/digest-custom.sh" "$repo_root"
)
claim_probed_legacy_rc=$?
set -e
check_7d_rejected_preserves_state() {
  [ "$claim_probed_legacy_rc" -eq 1 ] &&
    printf "%s\n" "$claim_probed_legacy" | grep -qF "schedule timer-gate PreToolUse hook" &&
    printf "%s\n" "$claim_probed_legacy" | grep -qF "agy-hooks.sh register --guard" &&
    [ ! -e "$claim" ] &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.probe/failures" 2>/dev/null)" = "2" ] &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.probe/alerted" 2>/dev/null)" = "prior-alert" ] &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.probe/told" 2>/dev/null)" = "prior-told" ] &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last" 2>/dev/null)" = "123456" ]
}
assert_ok "(7) claim.sh --probe refuses legacy Stop-only agy hooks.json with upgrade instruction and preserves existing probe state" check_7d_rejected_preserves_state

set +e
claim_unprobed_legacy=$(
  cd "$repo_root"
  "$work/agy-proc/agy" -c '
    env PATH="$1:$PATH" CLAIM_AGY_DIR="$4" CLAIM_AGY_PID="$$" ANDERTON_AGY_DIR="$4" \
      HERDR_PANE_ID="w2:p1" HERDR_SOCKET_PATH="$2" ANTIGRAVITY_CONVERSATION_ID="conv-claim-1" \
      "$3/claim.sh" 2>&1
  ' agy "$work/claim-bin" "$gate_sock" "$scripts" "$repo_root"
)
claim_unprobed_legacy_rc=$?
set -e
assert_ok "(7) unprobed claim.sh still accepts legacy Stop-only agy hooks.json" \
  eval '[ "$claim_unprobed_legacy_rc" -eq 0 ] && [ -f "$claim" ]'
# Stop the background agy watch spawned by unprobed claim.sh before cleanup.
claim_agy_wp=$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null | awk '{print $1}' || true)
[ -z "$claim_agy_wp" ] || kill "$claim_agy_wp" 2>/dev/null || true

# ---------------------------------------------------------------------------
# 8. Codex watchGeneration handoff and in-place watch.sh self-reload
# ---------------------------------------------------------------------------
reset_state
write_codex_claim null 300
jq -c '.watchGeneration = "gen-1"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
env ANDERTON_WATCH_TICK=30 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 \
  "$fake_bin/watch.sh" --codex "$claim" >/dev/null 2>&1 &
codex_w1=$!
sleepers="$sleepers $codex_w1"
w1_up=0
for _ in $(seq 1 50); do
  if [ "$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$codex_w1" ] &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.watch.gen" 2>/dev/null || true)" = "$codex_w1" ]; then
    w1_up=1
    break
  fi
  sleep 0.1
done
assert_ok "(8) codex watch publishes .watch and .watch.gen" [ "$w1_up" -eq 1 ]

jq -c '.watchGeneration = "gen-2"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
env ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 \
  "$fake_bin/watch.sh" --codex "$claim" >/dev/null 2>&1 &
codex_w2=$!
sleepers="$sleepers $codex_w2"
handed_off=0
for _ in $(seq 1 60); do
  if ! kill -0 "$codex_w1" 2>/dev/null &&
    [ "$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$codex_w2" ] &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.watch.gen" 2>/dev/null || true)" = "$codex_w2" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.watch.next" ]; then
    handed_off=1
    break
  fi
  sleep 0.1
done
assert_ok "(8) codex watch hands off 30s-tick daemon on watchGeneration change and clears .watch.next" [ "$handed_off" -eq 1 ]

# Transient missing or failing replacement script never drops the running daemon or leaves the role unwatched.
# Replace atomically (new inode, as git pull / install does) rather than truncating the running shell's open fd.
cp "$fake_bin/watch.sh" "$work/watch.sh.orig"
cat > "$fake_bin/watch.sh.new" <<'BROKEN'
#!/usr/bin/env bash
exit 1
BROKEN
chmod +x "$fake_bin/watch.sh.new"
mv -f "$fake_bin/watch.sh.new" "$fake_bin/watch.sh"
sleep 0.8
assert_ok "(8) failing replacement script keeps existing daemon alive and holding .watch" \
  eval 'kill -0 "$codex_w2" 2>/dev/null && [ "$(awk "{print \$1}" "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$codex_w2" ]'
rm -f "$fake_bin/watch.sh"
sleep 0.6
assert_ok "(8) transiently missing watch.sh keeps existing daemon alive and holding .watch" \
  eval 'kill -0 "$codex_w2" 2>/dev/null && [ "$(awk "{print \$1}" "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$codex_w2" ]'

# In-place watch.sh upgrade with an observable marker starts the replacement before releasing .watch.flock,
# hands off to the new PID, executes the new script, and continues serving the role.
reload_marker="$work/reloaded-watch.pid"
rm -f "$reload_marker"
{
  printf '#!/usr/bin/env bash\n'
  printf 'printf "%%s\\n" "$$" > %q\n' "$reload_marker"
  tail -n +2 "$work/watch.sh.orig"
} > "$fake_bin/watch.sh.new"
chmod +x "$fake_bin/watch.sh.new"
mv -f "$fake_bin/watch.sh.new" "$fake_bin/watch.sh"
reloaded_ok=0
codex_w3=""
for _ in $(seq 1 60); do
  codex_w3=$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)
  if [ -n "$codex_w3" ] && [ "$codex_w3" != "$codex_w2" ] &&
    ! kill -0 "$codex_w2" 2>/dev/null &&
    kill -0 "$codex_w3" 2>/dev/null &&
    [ "$(cat "$reload_marker" 2>/dev/null || true)" = "$codex_w3" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.watch.next" ]; then
    reloaded_ok=1
    break
  fi
  sleep 0.1
done
assert_ok "(8) in-place watch.sh update hands off to new PID with observable script execution" [ "$reloaded_ok" -eq 1 ]
printf '=== post-upgrade-block (waiting on approval)\n' > "$FAKE_BLOCKED_FILE"
served_ok=0
for _ in $(seq 1 50); do
  if grep -qsF "=== post-upgrade-block" "$pending/message"; then
    served_ok=1
    break
  fi
  sleep 0.1
done
assert_ok "(8) reloaded watch continues serving new notices" [ "$served_ok" -eq 1 ]
[ -z "$codex_w3" ] || kill "$codex_w3" 2>/dev/null || true
wait "$codex_w3" 2>/dev/null || true
cp "$work/watch.sh.orig" "$fake_bin/watch.sh"
chmod +x "$fake_bin/watch.sh"

# Settings-only re-claim during a running probe preserves the completed output (no discard, no 300s deferral).
reset_state
rm -f "$work/inflight-started"
cat > "$work/inflight-probe.sh" <<EOF
#!/usr/bin/env bash
: > "$work/inflight-started"
sleep 1.5
printf 'bm-inflight\n' > "\$ANDERTON_PROBE_STAGE/inflight-bm"
echo "[urgent] In-flight probe result preserved across re-claim"
EOF
chmod +x "$work/inflight-probe.sh"
write_codex_claim "$(jq -nc --arg c "$work/inflight-probe.sh" '{command:$c, every:300}')" 300
jq -c '.watchGeneration = "gen-inflight-1"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
env ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 \
  "$fake_bin/watch.sh" --codex "$claim" >/dev/null 2>&1 &
inf_w1=$!
sleepers="$sleepers $inf_w1"
inf_started=0
for _ in $(seq 1 50); do
  if [ -e "$work/inflight-started" ]; then inf_started=1; break; fi
  sleep 0.1
done
assert_ok "(8) in-flight probe fixture started" [ "$inf_started" -eq 1 ]
# Re-claim (bump watchGeneration) while the probe is mid-run.
jq -c '.watchGeneration = "gen-inflight-2"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
env ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 \
  "$fake_bin/watch.sh" --codex "$claim" >/dev/null 2>&1 &
inf_w2=$!
sleepers="$sleepers $inf_w2"
inf_preserved=0
for _ in $(seq 1 80); do
  if ! kill -0 "$inf_w1" 2>/dev/null &&
    [ "$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$inf_w2" ] &&
    grep -qsF "In-flight probe result preserved across re-claim" "$pending/message" &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/inflight-bm" ]; then
    inf_preserved=1
    break
  fi
  sleep 0.1
done
assert_ok "(8) settings-only re-claim during running probe preserves completed output and holds bookmark pre-ack" [ "$inf_preserved" -eq 1 ]
kill "$inf_w2" 2>/dev/null || true
wait "$inf_w2" 2>/dev/null || true
run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
assert_ok "(8) ack commits preserved in-flight probe bookmark" [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/inflight-bm" ]

# Rapid N -> N+1 -> N+2 re-claims hand off cleanly to N+2 with no stale .watch.next left behind.
reset_state
write_codex_claim null 300
jq -c '.watchGeneration = "gen-r1"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
env ANDERTON_WATCH_TICK=30 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 \
  "$fake_bin/watch.sh" --codex "$claim" >/dev/null 2>&1 &
rap_w1=$!
sleepers="$sleepers $rap_w1"
for _ in $(seq 1 50); do
  [ "$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$rap_w1" ] && break
  sleep 0.1
done
jq -c '.watchGeneration = "gen-r2"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
env ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 \
  "$fake_bin/watch.sh" --codex "$claim" >/dev/null 2>&1 &
rap_w2=$!
sleepers="$sleepers $rap_w2"
# Wait until N+1 has snapshotted gen-r2 and queued on .watch.next (or taken .watch) before N+2 supersedes it.
for _ in $(seq 1 50); do
  if [ "$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch.next" 2>/dev/null || true)" = "$rap_w2" ] ||
    [ "$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$rap_w2" ]; then
    break
  fi
  sleep 0.05
done
jq -c '.watchGeneration = "gen-r3"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
env ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 \
  "$fake_bin/watch.sh" --codex "$claim" >/dev/null 2>&1 &
rap_w3=$!
sleepers="$sleepers $rap_w3"
rapid_ok=0
for _ in $(seq 1 80); do
  if ! kill -0 "$rap_w1" 2>/dev/null && ! kill -0 "$rap_w2" 2>/dev/null &&
    kill -0 "$rap_w3" 2>/dev/null &&
    [ "$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$rap_w3" ] &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.watch.gen" 2>/dev/null || true)" = "$rap_w3" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.watch.next" ]; then
    rapid_ok=1
    break
  fi
  sleep 0.1
done
assert_ok "(8) rapid N -> N+1 -> N+2 re-claims settle cleanly on N+2 with no stale .watch.next" [ "$rapid_ok" -eq 1 ]
kill "$rap_w3" 2>/dev/null || true
wait "$rap_w3" 2>/dev/null || true

# P2-1: stop_codex_watch never signals another role's watch (wrong claim path) or a mismatched start time.
reset_state
write_codex_claim null 300
bash -c 'sleep 60; :' "$scripts/watch.sh" --codex "$work/other-codex-role.json" &
wrong_path_pid=$!
sleepers="$sleepers $wrong_path_pid"
wrong_path_start=$(bash -c '. "$1/session-lib.sh" && proc_start "$2"' proc-start "$scripts" "$wrong_path_pid")
printf '%s %s 0 %s\n' "$wrong_path_pid" "codex-t1" "$wrong_path_start" > "$CLAUDE_CONFIG_DIR/anderton/$key.watch"
bash -c '. "$1/session-lib.sh" && stop_codex_watch "$2"' stop-test "$scripts" "$claim"
assert_ok "(8) stop_codex_watch does not signal a watch belonging to another claim path" kill -0 "$wrong_path_pid"
kill "$wrong_path_pid" 2>/dev/null || true

bash -c 'sleep 60; :' "$scripts/watch.sh" --codex "$claim" &
wrong_start_pid=$!
sleepers="$sleepers $wrong_start_pid"
printf '%s %s 0 %s\n' "$wrong_start_pid" "codex-t1" "9999999999" > "$CLAUDE_CONFIG_DIR/anderton/$key.watch"
bash -c '. "$1/session-lib.sh" && stop_codex_watch "$2"' stop-test "$scripts" "$claim"
assert_ok "(8) stop_codex_watch does not signal a watch with a mismatched start time" kill -0 "$wrong_start_pid"
kill "$wrong_start_pid" 2>/dev/null || true
rm -f "$CLAUDE_CONFIG_DIR/anderton/$key.watch"

# P2-3: if watchGeneration bumps but replacement fails before opening .watch.flock, live daemon keeps watching and delivering.
reset_state
write_codex_claim null 300
jq -c '.watchGeneration = "gen-fail-1"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
env ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 \
  "$fake_bin/watch.sh" --codex "$claim" >/dev/null 2>&1 &
stay_w1=$!
sleepers="$sleepers $stay_w1"
for _ in $(seq 1 50); do
  [ "$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$stay_w1" ] && break
  sleep 0.1
done
# Bump generation without launching a live replacement (simulates replacement failing before opening .watch.flock).
jq -c '.watchGeneration = "gen-fail-2"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
sleep 0.8
printf '=== still-watched-block (waiting on approval)\n' > "$FAKE_BLOCKED_FILE"
stay_ok=0
for _ in $(seq 1 50); do
  if kill -0 "$stay_w1" 2>/dev/null &&
    [ "$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$stay_w1" ] &&
    grep -qsF "=== still-watched-block" "$pending/message"; then
    stay_ok=1
    break
  fi
  sleep 0.1
done
assert_ok "(8) failed replacement launch keeps live daemon running and delivering wakes" [ "$stay_ok" -eq 1 ]
kill "$stay_w1" 2>/dev/null || true
wait "$stay_w1" 2>/dev/null || true

# P2-4: settings-only re-claim during nonzero coalescing sleep preserves completed probe output instead of discarding
# and re-running it (unique batch-1 output + exact 1 invocation).
reset_state
rm -f "$work/coal-probe-runs"
cat > "$work/coal-probe.sh" <<EOF
#!/usr/bin/env bash
n=\$(cat "$work/coal-probe-runs" 2>/dev/null || echo 0)
n=\$((n + 1))
printf '%s\n' "\$n" > "$work/coal-probe-runs"
printf 'bm-coal-%s\n' "\$n" > "\$ANDERTON_PROBE_STAGE/coal-bm"
echo "[urgent] Coalescing probe result batch-\$n"
EOF
chmod +x "$work/coal-probe.sh"
write_codex_claim "$(jq -nc --arg c "$work/coal-probe.sh" '{command:$c, every:300}')" 300
jq -c '.watchGeneration = "gen-coal-1"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
env ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=1.5 FAKE_NOTICE_ACK=0 \
  "$fake_bin/watch.sh" --codex "$claim" >/dev/null 2>&1 &
coal_w1=$!
sleepers="$sleepers $coal_w1"
coal_in_debounce=0
for _ in $(seq 1 80); do
  if [ "$(cat "$work/coal-probe-runs" 2>/dev/null || echo 0)" = 1 ] &&
    ps -eo ppid=,args= | awk -v p="$coal_w1" '$1 == p && $2 == "sleep" && $3 == "1.5" { found=1; exit 0 } END { exit !found }'; then
    coal_in_debounce=1
    break
  fi
  sleep 0.05
done
assert_ok "(8) coalescing probe fixture ran once and entered debounce sleep" [ "$coal_in_debounce" -eq 1 ]
jq -c '.watchGeneration = "gen-coal-2"' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
env ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 \
  "$fake_bin/watch.sh" --codex "$claim" >/dev/null 2>&1 &
coal_w2=$!
sleepers="$sleepers $coal_w2"
coal_preserved=0
for _ in $(seq 1 80); do
  if ! kill -0 "$coal_w1" 2>/dev/null &&
    [ "$(awk '{print $1}' "$CLAUDE_CONFIG_DIR/anderton/$key.watch" 2>/dev/null || true)" = "$coal_w2" ] &&
    grep -qsF "Coalescing probe result batch-1" "$pending/message" &&
    ! grep -qsF "Coalescing probe result batch-2" "$pending/message" &&
    [ "$(cat "$work/coal-probe-runs" 2>/dev/null || echo 0)" = 1 ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/coal-bm" ]; then
    coal_preserved=1
    break
  fi
  sleep 0.1
done
assert_ok "(8) settings-only re-claim during nonzero coalescing sleep preserves batch-1 with exactly 1 probe run" [ "$coal_preserved" -eq 1 ]
kill "$coal_w2" 2>/dev/null || true
wait "$coal_w2" 2>/dev/null || true
run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
assert_ok "(8) ack commits preserved coalescing probe bookmark bm-coal-1" \
  eval '[ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/coal-bm" 2>/dev/null || true)" = "bm-coal-1" ]'

if [ "$failures" -gt 0 ]; then
  echo "$failures watch-pacing check(s) failed"
  exit 1
fi
echo "watch-pacing: ok"
