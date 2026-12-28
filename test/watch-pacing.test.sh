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
  for p in $sleepers; do kill "$p" 2>/dev/null || true; done
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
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
  if [ -n "${FAKE_REAL_AGY_RECORD:-}" ]; then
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
  if [ -e "$FAKE_AGY_EXITED" ]; then
    jq -nc '{error:{code:"agent_not_found"}}'
    exit 1
  else
    jq -nc --arg dir "$FAKE_AGY_DIR" --arg seq "${FAKE_AGY_SEQ:-1}" \
      '{result:{agent:{agent:"agy",agent_status:"idle",pane_id:"w5:p1",cwd:$dir,agent_session:{value:"conv-agy-pace"},completion_seq:($seq|tonumber),state_change_seq:($seq|tonumber)}}}'
  fi
  exit 0
fi
if [ "$1 $2 $3" = "pane get w5:p1" ]; then
  jq -nc '{result:{pane:{pane_id:"w5:p1"}}}'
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

# First watch saves items to $digest_dir, then exits (simulating crash mid-digest-window).
run_codex_watch_until 25 digest_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(4) routine items saved to digest queue before interval elapses (pre-crash)" \
  eval '[ ! -d "$pending" ] && [ -f "$digest_dir/since" ] && [ -d "$digest_dir/probes/custom/run" ] && [ -d "$digest_dir/probes/finished/run" ]'

# Sleep past 2s digest interval, start a fresh watch -> flushes BOTH into 1 digest wake, still pre-ack!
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

# 6b. agy runtime: routine waits for digestEvery=2, stages into pending with Anderton notice prefix, commits only after received-<id>.
reset_state
spawn; p_agy=$pid
p_agy_start=$(bash -c '. "$1/session-lib.sh" && proc_start "$2"' _ "$scripts" "$p_agy")
agy_sid="agy-$p_agy-pace"
agy_pending="$CLAUDE_CONFIG_DIR/anderton/$key.$agy_sid.pending"
rm -rf "$agy_pending"
jq -nc --arg root "$repo_root" --arg sid "$agy_sid" --argjson apid "$p_agy" --arg astart "$p_agy_start" --arg cmd "$work/digest-custom.sh" \
  '{root:$root, scope:null, provider:"agy", sessionId:$sid, agyPid:$apid, agyStart:$astart, pane:"w2:p1", socket:"/nonexistent/herdr.sock", dir:$root, name:"lead-agy-pace", claimId:"claim-agy-pace", probe:{command:$cmd, every:60}, digestEvery:2}' \
  > "$claim"
(trap - EXIT; exec env ANDERTON_WATCH_TICK=0.2 ANDERTON_COALESCE_SEC=0 "$fake_bin/watch.sh" --agy "$claim") > "$work/agy-pace.out" 2>&1 &
awp=$!
sleepers="$sleepers $awp"
# Should save to digest within ~1s without staging $agy_pending yet.
for _ in $(seq 1 10); do [ -f "$digest_dir/since" ] && break; sleep 0.1; done
agy_deferred_ok=0
if [ -f "$digest_dir/since" ] && [ ! -d "$agy_pending" ]; then agy_deferred_ok=1; fi
# Wait for digest interval (2s) to elapse and stage $agy_pending.
for _ in $(seq 1 40); do [ -f "$agy_pending/message" ] && break; sleep 0.1; done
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

# 7b. Claude timer-gate.sh refuses CronCreate on probed Anderton, allows unprobed Anderton and non-Anderton.
set +e
tg_probed=$(jq -nc --arg cwd "$repo_root" '{cwd:$cwd, tool_name:"CronCreate", tool_input:{cron:"*/5 * * * *"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_probed_rc=$?
set -e
assert_ok "(7) timer-gate.sh blocks CronCreate (exit 2) on probed Claude Anderton" \
  eval '[ "$tg_probed_rc" -eq 2 ] && printf "%s\n" "$tg_probed" | grep -qF "already has a --probe"'

jq 'del(.probe)' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
set +e
tg_unprobed=$(jq -nc --arg cwd "$repo_root" '{cwd:$cwd, tool_name:"CronCreate", tool_input:{cron:"*/5 * * * *"}}' |
  env CLAUDE_PID="$p_cl" CLAUDE_CODE_SESSION_ID="$cl_sid" "$scripts/timer-gate.sh" 2>&1)
tg_unprobed_rc=$?
set -e
assert_ok "(7) timer-gate.sh allows CronCreate on unprobed Claude Anderton" \
  eval '[ "$tg_unprobed_rc" -eq 0 ] && [ -z "$tg_unprobed" ]'

# 7c. agy --agy-timer-gate denies schedule on probed agy Anderton, returns {} for unprobed / other tools / non-holder.
mkdir -p "$work/agy-proc"
cp "$(command -v bash)" "$work/agy-proc/agy"
gate_sock="$work/gate-herdr.sock"
: > "$gate_sock"
run_under_agy() {
  local payload=$1
  (
    cd "$repo_root"
    printf '%s' "$payload" | "$work/agy-proc/agy" -c '
      self_start=$(. "$1/session-lib.sh" && proc_start "$$")
      jq --argjson apid "$$" --arg astart "$self_start" ".agyPid = \$apid | .agyStart = \$astart" "$2" > "$2.tmp" && mv -f "$2.tmp" "$2"
      env HERDR_PANE_ID="w2:p1" HERDR_SOCKET_PATH="$3" ANTIGRAVITY_CONVERSATION_ID="conv-gate-1" "$1/watch.sh" --agy-timer-gate
    ' agy "$scripts" "$claim" "$gate_sock"
  )
}
jq -nc --arg root "$repo_root" --arg sid "agy-gate-1" --arg sock "$gate_sock" --arg cmd "$work/digest-custom.sh" \
  '{root:$root, scope:null, provider:"agy", sessionId:$sid, agyPid:1, agyStart:"0", pane:"w2:p1", socket:$sock, dir:$root, name:"lead-agy-gate", claimId:"claim-agy-gate", agyConversation:"conv-gate-1", probe:{command:$cmd, every:60}}' \
  > "$claim"
agy_deny=$(run_under_agy '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"DurationSeconds":60,"Prompt":"check"}}}')
assert_ok "(7) watch.sh --agy-timer-gate denies agy schedule on probed agy Anderton" \
  eval '[ "$(printf "%s" "$agy_deny" | jq -r .decision)" = deny ] && printf "%s" "$agy_deny" | jq -r .reason | grep -qF "already has a --probe"'

agy_other_tool=$(run_under_agy '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}')
assert_ok "(7) watch.sh --agy-timer-gate returns {} for non-schedule tools" test "$agy_other_tool" = "{}"

jq 'del(.probe)' "$claim" > "$claim.tmp" && mv -f "$claim.tmp" "$claim"
agy_unprobed=$(run_under_agy '{"hookEventName":"PreToolUse","conversationId":"conv-gate-1","toolCall":{"name":"schedule","args":{"CronExpression":"*/5 * * * *"}}}')
assert_ok "(7) watch.sh --agy-timer-gate returns {} on unprobed agy Anderton" test "$agy_unprobed" = "{}"

agy_empty=$("$scripts/watch.sh" --agy-timer-gate < /dev/null)
assert_ok "(7) watch.sh --agy-timer-gate returns {} on empty input" test "$agy_empty" = "{}"

if [ "$failures" -gt 0 ]; then
  echo "$failures watch-pacing check(s) failed"
  exit 1
fi
echo "watch-pacing: ok"
