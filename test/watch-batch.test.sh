#!/usr/bin/env bash
# Batched wakes in watch.sh: peer burst drain, crash-before-ack replay, combined multi-probe wake,
# latency protection against slow custom probes, NOT ROUTED preservation under ANDERTON_NOTICE_MAX_BYTES,
# legacy $pending/peer + $pending/probe upgrade continuity, and debounce coalescing.
# Runs under macOS's bash 3.2 and BSD userland as well as Linux.
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

root="$(cd "$(dirname "$0")/.." && pwd)"
scripts="$root/skills/anderton/scripts"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-watch-batch.XXXXXX")
work=$(cd "$work" && pwd -P)
sleepers=""
cleanup() {
  for p in $sleepers; do kill "$p" 2>/dev/null || true; done
  chmod -R u+w "$work" 2>/dev/null || true
  # What a watch started can still be writing as it ends.
  rm -rf "$work" 2>/dev/null || { sleep 1; rm -rf "$work"; }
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

# Build a fake script dir copying watch.sh + session-lib.sh + helper scripts so we can inject deterministic
# blocked/probe/codex/finished responses without modifying production code.
fake_bin="$work/fake-scripts"
mkdir -p "$fake_bin"
cp "$scripts/watch.sh" "$scripts/session-lib.sh" "$scripts/claude-worker.py" "$scripts/worker_reports.py" "$fake_bin/"
cp "$scripts/owner.sh" "$fake_bin/real-owner.sh"
cat > "$fake_bin/owner.sh" <<'EOF'
#!/usr/bin/env bash
if [ "${FAKE_OWNER_MODE:-}" = forward ]; then
  grep -v '^\[key example:other\]'
  exit 0
fi
if [ "${FAKE_OWNER_MODE:-}" = fail ]; then
  echo "simulated router outage" >&2
  exit 1
fi
exec "$(dirname "$0")/real-owner.sh" "$@"
EOF
chmod +x "$fake_bin/watch.sh" "$fake_bin/claude-worker.py" "$fake_bin/owner.sh" "$fake_bin/real-owner.sh"

cat > "$fake_bin/waiting.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --blocked)
    if [ -n "${ANDERTON_PENDING_PROBE_STAGE:-}" ] && [ -n "${FAKE_STAGE_LOG:-}" ]; then
      printf '%s\n' "$ANDERTON_PENDING_PROBE_STAGE" >> "$FAKE_STAGE_LOG"
    fi
    [ ! -f "${FAKE_BLOCKED_FILE:-}" ] || cat "$FAKE_BLOCKED_FILE"
    ;;
  --codex-workers | --workers)
    [ ! -f "${FAKE_CODEX_WORKERS:-}" ] || cat "$FAKE_CODEX_WORKERS"
    ;;
  --finished-probe)
    # Fires strictly after the first next_peers drain and before sleep "$coalesce_sec".
    if [ -n "${FAKE_DRAIN_SENTINEL:-}" ] && [ ! -e "$FAKE_DRAIN_SENTINEL" ]; then
      : > "$FAKE_DRAIN_SENTINEL"
    fi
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
if [ "${1:-}" = sweep ] && [ -f "${FAKE_CODEX_OUT:-}" ]; then
  [ -z "${ANDERTON_PROBE_STAGE:-}" ] || printf 'codex-v1\n' > "$ANDERTON_PROBE_STAGE/codex-w1"
  cat "$FAKE_CODEX_OUT"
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
mkdir -p "$mailbox"

codex_sid="019a0000-0000-7000-8000-000000000001"
pending="$CLAUDE_CONFIG_DIR/anderton/$key.$codex_sid.pending"
reported="$CLAUDE_CONFIG_DIR/anderton/$key.$codex_sid.reported"
digest_dir="$CLAUDE_CONFIG_DIR/anderton/$key.digest"
codex_home="$work/codex-home"
mkdir -p "$codex_home"

write_codex_claim() {
  local probe_json=${1:-null}
  jq -nc --arg root "$repo_root" --arg sid "$codex_sid" --arg home "$codex_home" --argjson probe "$probe_json" \
    '{root:$root, scope:null, provider:"codex", sessionId:$sid, codexHome:$home, dir:$root, name:"lead-codex", claimId:"claim-batch-1", inbox:"mailbox-1"}
     + (if $probe == null then {} else {probe:$probe} end)' > "$claim"
}

seq_num=0
put_peer() {
  local id=$1 text=$2
  seq_num=$((seq_num + 1))
  mkdir -p "$mailbox"
  jq -nc --arg id "$id" --arg text "$text" \
    '{id:$id, from:"peer-example", fromScope:null, fromRoot:"/example/peer", text:$text}' > "$mailbox/$seq_num-$id.json"
  mv "$mailbox/$seq_num-$id.json" "$mailbox/$(printf '%019d' "$seq_num")-$id.json"
}

mail_count() {
  local n=0 f
  for f in "$mailbox"/[0-9]*.json; do
    [ -f "$f" ] && n=$((n + 1))
  done
  echo "$n"
}

run_codex_watch_until() { # run_codex_watch_until <max_tries> <check_fn> [env...]
  local tries=$1 fn=$2 wp=""
  shift 2
  (trap - EXIT; exec env ANDERTON_WATCH_TICK=0.1 ANDERTON_DIGEST_EVERY=0 "$@" "$fake_bin/watch.sh" --codex "$claim") > "$work/watch.out" 2>&1 &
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
  rm -rf "$pending" "$reported" "$digest_dir" "$CLAUDE_CONFIG_DIR/anderton/$key.blocked" \
    "$CLAUDE_CONFIG_DIR/anderton/$key.$codex_sid.blocked" \
    "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe" \
    "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe" \
    "$CLAUDE_CONFIG_DIR/anderton/$key.subagent-probe" \
    "$CLAUDE_CONFIG_DIR/anderton/$key.probe" \
    "${mailbox:?}"/*
  rm -f "$FAKE_BLOCKED_FILE" "$FAKE_CODEX_WORKERS" "$FAKE_CODEX_OUT" "$FAKE_FINISHED_OUT" "$FAKE_STAGE_LOG" "$FAKE_NOTICE_LOG"
  mkdir -p "$mailbox"
}

export FAKE_BLOCKED_FILE="$work/blocked.txt"
export FAKE_CODEX_WORKERS="$work/codex-workers.txt"
export FAKE_CODEX_OUT="$work/codex-out.txt"
export FAKE_FINISHED_OUT="$work/finished-out.txt"
export FAKE_STAGE_LOG="$work/stage.log"
export FAKE_NOTICE_LOG="$work/notice.log"

# (a) 4-message mailbox burst -> 1 wake; crash-before-ack replays all 4; single ack finishes all 4.
reset_state
write_codex_claim null
put_peer "peer-1" "BURST-ONE"
put_peer "peer-2" "BURST-TWO"
put_peer "peer-3" "BURST-THREE"
put_peer "peer-4" "BURST-FOUR"

pending_ready() { [ -f "$pending/message" ]; }
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_a_stage() {
  [ -f "$pending/message" ] &&
    [ "$(mail_count)" -eq 4 ] &&
    [ "$(wc -l < "$pending/peers" | tr -d ' ')" -eq 4 ] &&
    python3 -c '
import sys
text = open(sys.argv[1]).read()
positions = [text.find(m) for m in ("BURST-ONE", "BURST-TWO", "BURST-THREE", "BURST-FOUR")]
sys.exit(0 if all(p >= 0 for p in positions) and positions == sorted(positions) else 1)
' "$pending/message"
}
assert_ok "(a) 4-message burst stages into 1 ordered wake and keeps mailbox intact before ack" check_a_stage

# Crash before ack: watch restarts with $pending already present and still unacked -> replays same 4 peers, none dropped.
first_pending_msg=$(cat "$pending/message")
rm -f "$FAKE_NOTICE_LOG"
notice_attempted() { [ -s "$FAKE_NOTICE_LOG" ]; }
run_codex_watch_until 40 notice_attempted ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_a_replay() {
  [ -s "$FAKE_NOTICE_LOG" ] && [ -f "$pending/message" ] && [ "$(cat "$pending/message")" = "$first_pending_msg" ] && [ "$(mail_count)" -eq 4 ]
}
assert_ok "(a) restart before ack preserves and replays all 4 messages" check_a_replay

# Single ack finishes all 4 peers at once.
pending_cleared() { [ ! -d "$pending" ]; }
run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
check_a_ack() { [ ! -d "$pending" ] && [ "$(mail_count)" -eq 0 ]; }
assert_ok "(a) single ack finishes all 4 staged peers" check_a_ack

# ANDERTON_MAX_BATCH_PEERS=2 leaves overflow untouched in mailbox for next tick.
reset_state
write_codex_claim null
put_peer "cap-1" "CAP-ONE"
put_peer "cap-2" "CAP-TWO"
put_peer "cap-3" "CAP-THREE"
put_peer "cap-4" "CAP-FOUR"
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_MAX_BATCH_PEERS=2 FAKE_NOTICE_ACK=0 || true
check_a_cap() {
  grep -qF "CAP-ONE" "$pending/message" &&
    grep -qF "CAP-TWO" "$pending/message" &&
    ! grep -qF "CAP-THREE" "$pending/message" &&
    [ "$(mail_count)" -eq 4 ]
}
assert_ok "(a) ANDERTON_MAX_BATCH_PEERS=2 batches 2 and leaves overflow untouched" check_a_cap

# Claude runtime: claude_peer_ready finishes already-received peer individually and batches unreceived ones.
reset_state
spawn; p_claude=$pid
claude_sid="claude-batch-1"
claude_claim="$CLAUDE_CONFIG_DIR/anderton/$key.json"
claude_transcript="$CLAUDE_CONFIG_DIR/projects/example/$claude_sid.jsonl"
mkdir -p "$(dirname "$claude_transcript")"
jq -nc --argjson pid "$p_claude" --arg sid "$claude_sid" --arg cwd "$repo_root" \
  '{pid:$pid, sessionId:$sid, cwd:$cwd, name:"lead-claude", startedAt:((now * 1000) | floor), status:"idle"}' \
  > "$CLAUDE_CONFIG_DIR/sessions/$p_claude.json"
jq -nc --arg root "$repo_root" --argjson pid "$p_claude" --arg sid "$claude_sid" \
  '{root:$root, scope:null, provider:"claude", sessionId:$sid, pid:$pid, name:"lead-claude", claimId:"claim-cl-1", inbox:"mailbox-1"}' \
  > "$claude_claim"
jq -nc --arg sid "$claude_sid" \
  '{type:"queue-operation", operation:"enqueue", sessionId:$sid, content:"Peer message cl-already from Anderton peer-example."}' \
  > "$claude_transcript"
put_peer "cl-already" "ALREADY-DELIVERED"
put_peer "cl-new-1" "NEW-CLAUDE-ONE"
put_peer "cl-new-2" "NEW-CLAUDE-TWO"
set +e
claude_out=$(jq -nc --arg sid "$claude_sid" --arg cwd "$repo_root" --arg t "$claude_transcript" \
  '{session_id:$sid, cwd:$cwd, transcript_path:$t, hook_event_name:"Stop"}' |
  env CLAUDE_PID="$p_claude" ANDERTON_WATCH_TICK=0.1 ANDERTON_COALESCE_SEC=0 "$fake_bin/watch.sh" 2>&1)
claude_rc=$?
set -e
check_a_claude() {
  [ "$claude_rc" -eq 2 ] &&
    ! printf '%s\n' "$claude_out" | grep -qF "ALREADY-DELIVERED" &&
    printf '%s\n' "$claude_out" | grep -qF "NEW-CLAUDE-ONE" &&
    printf '%s\n' "$claude_out" | grep -qF "NEW-CLAUDE-TWO" &&
    ! ls "$mailbox"/*-cl-already.json >/dev/null 2>&1 &&
    [ -s "$mailbox/.attempt-cl-new-1" ] &&
    [ -s "$mailbox/.attempt-cl-new-2" ]
}
assert_ok "(a) Claude claude_peer_ready finishes received ID and batches unreceived IDs" check_a_claude

# (b) Simultaneous peer + blocked + worker-probe + finished-probe -> 1 combined wake, atomic bookmark commit.
reset_state
write_codex_claim null
put_peer "combo-peer" "COMBO-PEER-TEXT"
printf '=== worker-held (Codex example, waiting on approval)\n' > "$FAKE_BLOCKED_FILE"
printf '%s\n' "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json" > "$FAKE_CODEX_WORKERS"
printf '{"name":"w1","provider":"codex"}\n' > "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"
printf 'Worker w1 completed task.\n' > "$FAKE_CODEX_OUT"
printf 'Worker w1 has been idle 25m since its last report.\n' > "$FAKE_FINISHED_OUT"

run_codex_watch_until 50 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_b_stage() {
  grep -qF "COMBO-PEER-TEXT" "$pending/message" &&
    grep -qF "=== worker-held" "$pending/message" &&
    grep -qF "Worker w1 completed task." "$pending/message" &&
    grep -qF "Worker w1 has been idle 25m" "$pending/message" &&
    [ -d "$pending/probes/codex/run" ] &&
    [ -d "$pending/probes/finished/run" ] &&
    [ "$(mail_count)" -eq 1 ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/codex-w1" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/finished-w1" ]
}
assert_ok "(b) peer + blocked + worker-probe + finished-probe combine into 1 wake before bookmarks advance" check_b_stage

run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
check_b_commit() {
  [ ! -d "$pending" ] &&
    [ "$(mail_count)" -eq 0 ] &&
    grep -qF "=== worker-held" "$reported" &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/codex-w1" ] &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/finished-w1" ]
}
assert_ok "(b) single ack atomically commits peer, blocked, and both probe bookmarks" check_b_commit
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"

# (c) Blocked worker does not wait on a slow custom probe; non-blocked run combines custom + fast probe.
reset_state
cat > "$work/slow-probe.sh" <<EOF
#!/usr/bin/env bash
: > "$work/slow-probe.ran"
sleep 15
echo "SLOW-CUSTOM-NEWS"
EOF
chmod +x "$work/slow-probe.sh"
rm -f "$work/slow-probe.ran"
write_codex_claim "$(jq -nc --arg c "$work/slow-probe.sh" '{command:$c, every:60}')"
printf '=== urgent-block (Codex example, waiting on user input)\n' > "$FAKE_BLOCKED_FILE"
t0=$(date +%s)
run_codex_watch_until 30 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
elapsed=$(( $(date +%s) - t0 ))
check_c_blocked() {
  [ "$elapsed" -lt 8 ] &&
    [ ! -e "$work/slow-probe.ran" ] &&
    grep -qF "=== urgent-block" "$pending/message"
}
assert_ok "(c) blocked worker wakes promptly without starting slow custom probe" check_c_blocked

# Non-blocked run combines due fast probe + due custom probe into 1 wake.
reset_state
cat > "$work/fast-custom.sh" <<'EOF'
#!/usr/bin/env bash
echo "FAST-CUSTOM-NEWS"
EOF
chmod +x "$work/fast-custom.sh"
write_codex_claim "$(jq -nc --arg c "$work/fast-custom.sh" '{command:$c, every:60}')"
printf '%s\n' "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json" > "$FAKE_CODEX_WORKERS"
printf '{"name":"w1","provider":"codex"}\n' > "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"
printf 'FAST-WORKER-NEWS\n' > "$FAKE_CODEX_OUT"
run_codex_watch_until 50 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_c_combined() {
  grep -qF "FAST-CUSTOM-NEWS" "$pending/message" &&
    grep -qF "FAST-WORKER-NEWS" "$pending/message"
}
assert_ok "(c) without blocked session, due custom + fast probe combine into 1 wake" check_c_combined
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"

# (d) NOT ROUTED / NOT FORWARDED lines survive ANDERTON_NOTICE_MAX_BYTES cap uncut; normal overflow stays valid UTF-8 and saves post-routing output to last-output.
reset_state
cat > "$work/route-probe.sh" <<'EOF'
#!/usr/bin/env bash
printf '[key example:missing-a] UNCUT-ROUTING-MARKER-ALPHA-0123456789-ABCDEFGHIJKLMNOPQRSTUVWXYZ\n'
i=0
while [ "$i" -lt 120 ]; do
  printf 'normal-overflow-line-%03d-éééé-padding-payload-abcdefghijklmnopqrstuvwxyz\n' "$i"
  i=$((i + 1))
done
EOF
chmod +x "$work/route-probe.sh"
# Ownership map intentionally missing so owner.sh flags the keyed line NOT ROUTED.
write_codex_claim "$(jq -nc --arg c "$work/route-probe.sh" '{command:$c, every:60}')"
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES=1000 FAKE_NOTICE_ACK=0 || true
check_d_route() {
  [ -f "$pending/message" ] &&
    [ "$(wc -c < "$pending/message" | tr -d ' ')" -le 1000 ] &&
    grep -qF "NOT ROUTED (" "$pending/message" &&
    grep -qF "UNCUT-ROUTING-MARKER-ALPHA-0123456789-ABCDEFGHIJKLMNOPQRSTUVWXYZ" "$pending/message" &&
    grep -qF "last-output" "$pending/message" &&
    [ -s "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" ] &&
    grep -qF "normal-overflow-line-119" "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" &&
    python3 -c 'import sys; open(sys.argv[1], "rb").read().decode("utf-8")' "$pending/message"
}
assert_ok "(d) NOT ROUTED survives cap uncut, overflow saves to last-output, and message stays valid UTF-8" check_d_route

# (e) Legacy $pending/peer + $pending/probe upgrade continuity and ANDERTON_PENDING_PROBE_STAGE.
reset_state
write_codex_claim null
put_peer "legacy-p" "LEGACY-PEER-BODY"
legacy_probe_dir="$CLAUDE_CONFIG_DIR/anderton/$key.probe"
mkdir -p "$pending/probe/stage" "$legacy_probe_dir/bookmarks"
printf 'legacy-notice-id\n' > "$pending/id"
printf 'Legacy pending message.\n' > "$pending/message"
printf 'legacy-p' > "$pending/peer"
printf '=== legacy-block' > "$pending/blocked"
printf '%s' "$legacy_probe_dir" > "$pending/probe-dir"
printf 'Legacy probe item' > "$pending/news"
printf '' > "$pending/told"
printf '' > "$pending/flagged"
printf '0' > "$pending/flagged-set"
printf '' > "$pending/alert"
printf '' > "$pending/why"
printf '1' > "$pending/commit"
printf 'bm-legacy\n' > "$pending/probe/stage/legacy-bm"

run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
check_e_legacy() {
  [ ! -d "$pending" ] &&
    [ "$(mail_count)" -eq 0 ] &&
    grep -qF "=== legacy-block" "$reported" &&
    [ "$(cat "$legacy_probe_dir/bookmarks/legacy-bm" 2>/dev/null || true)" = "bm-legacy" ] &&
    grep -qF "$pending/probe/stage" "$FAKE_STAGE_LOG"
}
assert_ok "(e) legacy pending peer + probe commits cleanly and passes ANDERTON_PENDING_PROBE_STAGE" check_e_legacy

# (f) Debounce coalescing synchronized with the first drain, plus ANDERTON_COALESCE_SEC=0 negative control.
reset_state
write_codex_claim null
put_peer "deb-1" "DEBOUNCE-FIRST"
drain_sentinel="$work/first-drain.done"
rm -f "$drain_sentinel"
(
  i=0
  while [ ! -e "$drain_sentinel" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  put_peer "deb-2" "DEBOUNCE-SECOND"
) &
deb_pid=$!
sleepers="$sleepers $deb_pid"
run_codex_watch_until 60 pending_ready FAKE_DRAIN_SENTINEL="$drain_sentinel" ANDERTON_COALESCE_SEC=1.5 FAKE_NOTICE_ACK=0 || true
wait "$deb_pid" 2>/dev/null || true
check_f_debounce() {
  grep -qF "DEBOUNCE-FIRST" "$pending/message" && grep -qF "DEBOUNCE-SECOND" "$pending/message"
}
assert_ok "(f) ANDERTON_COALESCE_SEC=1.5 coalesces peer arriving after first drain into 1 wake" check_f_debounce

reset_state
write_codex_claim null
put_peer "deb-ctrl-1" "DEBOUNCE-CTRL-FIRST"
drain_sentinel="$work/ctrl-drain.done"
rm -f "$drain_sentinel"
(
  i=0
  while [ ! -e "$drain_sentinel" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  sleep 0.2
  put_peer "deb-ctrl-2" "DEBOUNCE-CTRL-SECOND"
) &
deb_ctrl_pid=$!
sleepers="$sleepers $deb_ctrl_pid"
run_codex_watch_until 40 pending_ready FAKE_DRAIN_SENTINEL="$drain_sentinel" ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
wait "$deb_ctrl_pid" 2>/dev/null || true
check_f_control() {
  grep -qF "DEBOUNCE-CTRL-FIRST" "$pending/message" && ! grep -qF "DEBOUNCE-CTRL-SECOND" "$pending/message"
}
assert_ok "(f) ANDERTON_COALESCE_SEC=0 does not wait for late peer" check_f_control

# (g) Default ANDERTON_MAX_BATCH_PEERS is 8: 9 queued peers -> 8 staged, 9th remains queued after ack.
reset_state
write_codex_claim null
for i in 1 2 3 4 5 6 7 8 9; do
  put_peer "def-$i" "DEFAULT-PEER-$i"
done
(unset ANDERTON_MAX_BATCH_PEERS; run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0) || true
check_g_stage() {
  [ -f "$pending/peers" ] &&
    [ "$(wc -l < "$pending/peers" | tr -d ' ')" -eq 8 ] &&
    grep -qF "DEFAULT-PEER-8" "$pending/message" &&
    ! grep -qF "DEFAULT-PEER-9" "$pending/message"
}
assert_ok "(g) default ANDERTON_MAX_BATCH_PEERS=8 stages 8 of 9 peers" check_g_stage
(unset ANDERTON_MAX_BATCH_PEERS; run_codex_watch_until 100 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1) || true
assert_ok "(g) 9th peer remains queued after ack of first 8" test "$(mail_count)" -eq 1

# (h) Claude path does not commit blockers, probe bookmarks, or peer attempts when stderr write fails mid-batch.
reset_state
spawn; p_clf=$pid
clf_sid="claude-stderr-fail"
clf_claim="$CLAUDE_CONFIG_DIR/anderton/$key.json"
clf_reported="$CLAUDE_CONFIG_DIR/anderton/$key.$p_clf.reported"
clf_transcript="$CLAUDE_CONFIG_DIR/projects/example/$clf_sid.jsonl"
mkdir -p "$(dirname "$clf_transcript")"
jq -nc --argjson pid "$p_clf" --arg sid "$clf_sid" --arg cwd "$repo_root" \
  '{pid:$pid, sessionId:$sid, cwd:$cwd, name:"lead-claude", startedAt:((now * 1000) | floor), status:"idle"}' \
  > "$CLAUDE_CONFIG_DIR/sessions/$p_clf.json"
jq -nc --arg root "$repo_root" --argjson pid "$p_clf" --arg sid "$clf_sid" \
  '{root:$root, scope:null, provider:"claude", sessionId:$sid, pid:$pid, name:"lead-claude", claimId:"claim-clf-1", inbox:"mailbox-1"}' \
  > "$clf_claim"
: > "$clf_transcript"
mkdir -p "$mailbox"
python3 -c 'import json, sys; open(sys.argv[1], "w").write(json.dumps({"id": "clf-peer", "from": "peer-example", "fromScope": None, "fromRoot": "/example/peer", "text": "B" * 160000}))' \
  "$mailbox/000000000090-clf-peer.json"
printf '=== clf-block (waiting on approval)\n' > "$FAKE_BLOCKED_FILE"
printf 'Worker w1 has been idle 25m since its last report.\n' > "$FAKE_FINISHED_OUT"
clf_rc=$(python3 -c '
import json, os, signal, subprocess, sys
watch, sid, cwd, tr, p_clf = sys.argv[1:6]
env = dict(os.environ, CLAUDE_PID=p_clf, ANDERTON_WATCH_TICK="0.1", ANDERTON_COALESCE_SEC="0", ANDERTON_NOTICE_MAX_BYTES="200000")
payload = json.dumps({"session_id": sid, "cwd": cwd, "transcript_path": tr, "hook_event_name": "Stop"}).encode()
proc = subprocess.Popen(
    [watch], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env,
    preexec_fn=lambda: signal.signal(signal.SIGPIPE, signal.SIG_IGN),
)
proc.stdin.write(payload)
proc.stdin.close()
proc.stderr.read(16)
proc.stderr.close()
print(proc.wait(timeout=20))
' "$fake_bin/watch.sh" "$clf_sid" "$repo_root" "$clf_transcript" "$p_clf")
check_h_failed() {
  [ "$clf_rc" -ne 2 ] &&
    ! grep -qF "=== clf-block" "$clf_reported" 2>/dev/null &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/finished-w1" ] &&
    [ ! -e "$mailbox/.attempt-clf-peer" ]
}
assert_ok "(h) Claude aborted stderr write leaves blockers, probe bookmarks, and peer attempts uncommitted" check_h_failed
set +e
jq -nc --arg sid "$clf_sid" --arg cwd "$repo_root" --arg t "$clf_transcript" \
  '{session_id:$sid, cwd:$cwd, transcript_path:$t, hook_event_name:"Stop"}' |
  env CLAUDE_PID="$p_clf" ANDERTON_WATCH_TICK=0.1 ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES=200000 "$fake_bin/watch.sh" > "$work/clf-ok.out" 2>&1
clf_ok_rc=$?
set -e
check_h_replay() {
  [ "$clf_ok_rc" -eq 2 ] &&
    grep -qF "=== clf-block" "$work/clf-ok.out" &&
    grep -qF "=== clf-block" "$clf_reported" &&
    grep -qF "Worker w1 has been idle 25m" "$work/clf-ok.out" &&
    grep -qF "Peer message clf-peer" "$work/clf-ok.out" &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/finished-w1" ] &&
    [ -s "$mailbox/.attempt-clf-peer" ]
}
assert_ok "(h) next Claude watch replays entire batch after failed stderr write" check_h_replay

# (i) Failed second peer .text read fails closed: file survives, never staged empty, full text delivered after recovery.
fault_bin="$work/fault-bin"
mkdir -p "$fault_bin"
real_jq=$(command -v jq)
real_mktemp=$(command -v mktemp)
real_cp=$(command -v cp)
real_mv=$(command -v mv)
real_python3=$(command -v python3)
real_grep=$(command -v grep)
cat > "$fault_bin/jq" <<EOF
#!/usr/bin/env bash
if [ -e "$work/fail-peer2-text" ]; then
  case "\$*" in
    *".text"*fail-body-2.json*) exit 1 ;;
  esac
fi
if [ -e "$work/fail-jq-cmd" ] && [ -e "$pending/acked" ]; then
  case "\$*" in
    *".probe.command"*)
      : > "$work/jq-cmd.faulted"
      exit 1
      ;;
  esac
fi
exec "$real_jq" "\$@"
EOF
cat > "$fault_bin/mktemp" <<EOF
#!/usr/bin/env bash
if [ -e "$work/fail-routed-out" ]; then
  case "\$*" in
    *routed-out.tmp.*) exit 1 ;;
  esac
fi
exec "$real_mktemp" "\$@"
EOF
cat > "$fault_bin/cp" <<EOF
#!/usr/bin/env bash
if [ -e "$work/fail-last-output-cp" ]; then
  for a in "\$@"; do
    case "\$a" in
      *last-output.tmp.*)
        printf 'partial' > "\$a"
        exit 1
        ;;
    esac
  done
fi
exec "$real_cp" "\$@"
EOF
cat > "$fault_bin/mv" <<EOF
#!/usr/bin/env bash
if [ -e "$work/fail-mv-peer1" ]; then
  case "\$*" in
    *peer-c1.json*.delivered-peer-c1*)
      : > "$work/mv-peer1.faulted"
      exit 1
      ;;
  esac
fi
exec "$real_mv" "\$@"
EOF
cat > "$fault_bin/python3" <<EOF
#!/usr/bin/env bash
if [ -e "$work/fail-cut-utf8" ]; then
  case "\$*" in
    *sys.stdin.buffer.read*) exit 1 ;;
  esac
fi
exec "$real_python3" "\$@"
EOF
cat > "$fault_bin/grep" <<EOF
#!/usr/bin/env bash
if [ -e "$work/fail-key-grep" ]; then
  case "\$*" in
    *"^\\[key "*) exit 2 ;;
  esac
fi
exec "$real_grep" "\$@"
EOF
chmod +x "$fault_bin/jq" "$fault_bin/mktemp" "$fault_bin/cp" "$fault_bin/mv" "$fault_bin/python3" "$fault_bin/grep"

reset_state
write_codex_claim null
put_peer "fail-body-1" "FULL-BODY-ONE"
put_peer "fail-body-2" "FULL-BODY-TWO"
: > "$work/fail-peer2-text"
PATH="$fault_bin:$PATH" run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_i_fail_closed() {
  [ -f "$pending/peers" ] &&
    grep -qF "fail-body-1" "$pending/peers" &&
    ! grep -qF "fail-body-2" "$pending/peers" &&
    ls "$mailbox"/*-fail-body-2.json >/dev/null 2>&1
}
assert_ok "(i) failed second peer body read keeps peer-2 queued and unstaged" check_i_fail_closed
run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
rm -f "$work/fail-peer2-text"
PATH="$fault_bin:$PATH" run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_i_recovered() {
  grep -qF "FULL-BODY-TWO" "$pending/message"
}
assert_ok "(i) restored peer-2 read delivers full body" check_i_recovered
run_codex_watch_until 40 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true

# (j) Failed post-routing writes never fall back to raw out and never advance bookmarks.
reset_state
cat > "$work/fwd-probe.sh" <<EOF
#!/usr/bin/env bash
: > "$work/fwd-probe.ran"
printf 'bm-fwd\n' > "\$ANDERTON_PROBE_STAGE/fwd-bm"
printf '[key example:other] SECRET-FORWARDED-MARKER\n'
python3 -c 'print("L" * 6200)'
printf 'LOCAL-TAIL-MARKER\n'
EOF
chmod +x "$work/fwd-probe.sh"
fwd_probe_failed() {
  [ -e "$work/fwd-probe.ran" ] && ! ls -d "$CLAUDE_CONFIG_DIR/anderton/$key.probe"/run.* >/dev/null 2>&1
}
write_codex_claim "$(jq -nc --arg c "$work/fwd-probe.sh" '{command:$c, every:60}')"
rm -f "$work/fwd-probe.ran"
: > "$work/fail-routed-out"
PATH="$fault_bin:$PATH" FAKE_OWNER_MODE=forward run_codex_watch_until 100 fwd_probe_failed ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_j_routed_out() {
  [ -e "$work/fwd-probe.ran" ] &&
    [ ! -d "$pending" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/fwd-bm" ]
}
assert_ok "(j) failed routed-out write has no raw fallback and does not advance bookmark" check_j_routed_out
rm -f "$work/fail-routed-out" "$work/fwd-probe.ran"
echo 0 > "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last"
: > "$work/fail-last-output-cp"
PATH="$fault_bin:$PATH" FAKE_OWNER_MODE=forward run_codex_watch_until 100 fwd_probe_failed ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_j_last_out() {
  [ -e "$work/fwd-probe.ran" ] &&
    [ ! -d "$pending" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/fwd-bm" ]
}
assert_ok "(j) partial/failed last-output spill leaves no file and does not advance bookmark" check_j_last_out
rm -f "$work/fail-last-output-cp" "$work/fwd-probe.ran"
echo 0 > "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last"
PATH="$fault_bin:$PATH" FAKE_OWNER_MODE=forward run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_j_ok() {
  [ -s "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" ] &&
    grep -qF "LOCAL-TAIL-MARKER" "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" &&
    ! grep -qF "SECRET-FORWARDED-MARKER" "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" &&
    ! grep -qF "SECRET-FORWARDED-MARKER" "$pending/message" &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/fwd-bm" ]
}
assert_ok "(j) recovered routed spill preserves only local tail marker without advancing bookmark pre-ack" check_j_ok

# (k) UTF-8 boundary at byte 6,000 under C.UTF-8 and C locales.
cat > "$work/utf8-probe.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-utf8\n' > "$ANDERTON_PROBE_STAGE/utf8-bm"
python3 -c 'import sys; sys.stdout.buffer.write(b"A" * 5999 + "\u00e9".encode("utf-8") + b"\nUTF8-TAIL-MARKER\n")'
EOF
chmod +x "$work/utf8-probe.sh"
utf8_locale=C.UTF-8
if ! locale -a 2>/dev/null | grep -qiE '^C\.(UTF-8|utf8)$'; then
  utf8_locale=$(locale -a 2>/dev/null | grep -iE 'UTF-?8' | head -n 1 || echo C)
fi
for loc in "$utf8_locale" C; do
  reset_state
  write_codex_claim "$(jq -nc --arg c "$work/utf8-probe.sh" '{command:$c, every:60}')"
  put_peer "utf8-peer" "UTF8-PEER-OK"
  LC_ALL="$loc" run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
  check_k_stage() {
    [ -f "$pending/message" ] &&
      python3 -c 'import sys; t = open(sys.argv[1], "rb").read().decode("utf-8"); sys.exit(0 if "UTF8-PEER-OK" in t and "A" * 5999 in t else 1)' "$pending/message" &&
      python3 -c 'import sys; t = open(sys.argv[1], "rb").read().decode("utf-8"); sys.exit(0 if "\u00e9" in t and "UTF8-TAIL-MARKER" in t else 1)' "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" &&
      [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/utf8-bm" ]
  }
  assert_ok "(k) UTF-8 cut at byte 6000 stays valid with peer and spill under LC_ALL=$loc" check_k_stage
  LC_ALL="$loc" run_codex_watch_until 100 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
  assert_ok "(k) UTF-8 bookmark commits after ack under LC_ALL=$loc" test -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/utf8-bm"
done

# (l) Slow custom probe stays gated for already-reported block, BLOCKED: report, and approval text past byte 6,000.
cat > "$work/gate-probe.sh" <<EOF
#!/usr/bin/env bash
: > "$work/gate-probe.ran"
echo "GATE-CUSTOM-NEWS"
EOF
chmod +x "$work/gate-probe.sh"

check_l_gated() { [ -f "$pending/message" ] && [ ! -e "$work/gate-probe.ran" ]; }
reset_state
rm -f "$work/gate-probe.ran"
write_codex_claim "$(jq -nc --arg c "$work/gate-probe.sh" '{command:$c, every:60}')"
printf '=== already-held (waiting on approval)\n' > "$FAKE_BLOCKED_FILE"
printf '=== already-held (waiting on approval)\n' > "$reported"
put_peer "gate-peer" "GATE-PEER-TEXT"
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(l) already-reported blocker with a pending peer defers the custom probe" check_l_gated
assert_ok "(l) deferring the custom probe delivers the pending peer" grep -qF "GATE-PEER-TEXT" "$pending/message"

for blocker in 'Anderton example-lead (agy hook or agent configuration changed since it claimed the role)' \
  'example-worker (waiting on approval)'; do
  reset_state
  rm -f "$work/gate-probe.ran"
  write_codex_claim "$(jq -nc --arg c "$work/gate-probe.sh" '{command:$c, every:60}')"
  printf '=== %s\n' "$blocker" > "$FAKE_BLOCKED_FILE"
  cp "$FAKE_BLOCKED_FILE" "$reported"
  run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
  assert_ok "(l) quiet tick with already-reported $blocker runs the custom probe" test -e "$work/gate-probe.ran"
  assert_ok "(l) the custom probe's output is delivered" grep -qF "GATE-CUSTOM-NEWS" "$pending/message"
  assert_ok "(l) the blocker is not included in that notice" test ! -s "$pending/blocked"
  assert_ok "(l) the blocker stays reported" cmp -s "$FAKE_BLOCKED_FILE" "$reported"
done

reset_state
rm -f "$work/gate-probe.ran"
write_codex_claim "$(jq -nc --arg c "$work/gate-probe.sh" '{command:$c, every:60}')"
printf '=== example-worker (waiting on approval)\n' > "$FAKE_BLOCKED_FILE"
cp "$FAKE_BLOCKED_FILE" "$reported"
printf 'GATE-FAST-PROBE-NEWS\n' > "$FAKE_FINISHED_OUT"
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(l) already-reported blocker with fast-probe news defers the custom probe" check_l_gated
assert_ok "(l) deferring the custom probe delivers the fast-probe news" grep -qF "GATE-FAST-PROBE-NEWS" "$pending/message"

reset_state
write_codex_claim null
printf 'GATE-DEFERRED-DIGEST-NEWS\n' > "$FAKE_FINISHED_OUT"
gate_digest_ready() { [ -s "$digest_dir/since" ] && [ -d "$digest_dir/probes/finished/run" ]; }
run_codex_watch_until 100 gate_digest_ready ANDERTON_DIGEST_EVERY=300 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(l) routine fast-probe news is deferred into a digest" gate_digest_ready
rm -f "$FAKE_FINISHED_OUT" "$work/gate-probe.ran" "$work/slow-probe.ran"
printf '=== example-worker (waiting on approval)\n' > "$FAKE_BLOCKED_FILE"
cp "$FAKE_BLOCKED_FILE" "$reported"

write_codex_claim "$(jq -nc --arg c "$work/gate-probe.sh" '{command:$c, every:60}')"
gate_custom_deferred() { [ -d "$digest_dir/probes/custom/run" ]; }
run_codex_watch_until 100 gate_custom_deferred ANDERTON_DIGEST_EVERY=300 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(l) an already-reported blocker leaves the custom probe runnable before the digest is due" \
  test -e "$work/gate-probe.ran"
assert_ok "(l) the custom probe's output joins the waiting digest" \
  grep -qF "GATE-CUSTOM-NEWS" "$digest_dir/probes/custom/news"

write_codex_claim "$(jq -nc --arg c "$work/slow-probe.sh" '{command:$c, every:60}')"
rm -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last"
printf '1\n' > "$digest_dir/since"
run_codex_watch_until 100 pending_ready ANDERTON_DIGEST_EVERY=300 ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(l) an overdue digest flushes with an already-reported blocker" grep -qF "GATE-DEFERRED-DIGEST-NEWS" "$pending/message"
assert_ok "(l) the overdue digest is delivered before starting a slow custom probe" test ! -e "$work/slow-probe.ran"

reset_state
rm -f "$work/gate-probe.ran"
write_codex_claim "$(jq -nc --arg c "$work/gate-probe.sh" '{command:$c, every:60}')"
printf 'Worker w1 report:\nBLOCKED: I need a decision.\n' > "$FAKE_FINISHED_OUT"
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(l) BLOCKED: report prevents starting slow custom probe" check_l_gated

reset_state
rm -f "$work/gate-probe.ran"
write_codex_claim "$(jq -nc --arg c "$work/gate-probe.sh" '{command:$c, every:60}')"
python3 -c 'print("P" * 6500); print("w1 (Codex t) is waiting on approval. Open its worker tab.")' > "$FAKE_FINISHED_OUT"
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(l) approval text past byte 6000 prevents starting slow custom probe" check_l_gated

reset_state
rm -f "$work/gate-probe.ran"
write_codex_claim "$(jq -nc --arg c "$work/gate-probe.sh" '{command:$c, every:60}')"
printf 'Worker w1 report:\nBLOCKED:\nI need a decision on the next line.\n' > "$FAKE_FINISHED_OUT"
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
assert_ok "(l) multi-line BLOCKED: report prevents starting slow custom probe" check_l_gated

# (m) 3 spilling probes strictly obey ANDERTON_NOTICE_MAX_BYTES on Codex and agy (including agy's 55-byte prefix).
cat > "$work/spill-custom.sh" <<'EOF'
#!/usr/bin/env bash
python3 -c 'print("U" * 700)'
EOF
chmod +x "$work/spill-custom.sh"
reset_state
write_codex_claim "$(jq -nc --arg c "$work/spill-custom.sh" '{command:$c, every:60}')"
printf '%s\n' "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json" > "$FAKE_CODEX_WORKERS"
printf '{"name":"w1","provider":"codex"}\n' > "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"
python3 -c 'print("C" * 700)' > "$FAKE_CODEX_OUT"
python3 -c 'print("F" * 700)' > "$FAKE_FINISHED_OUT"
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES=900 FAKE_NOTICE_ACK=0 || true
check_m_codex() {
  [ -f "$pending/message" ] &&
    [ "$(wc -c < "$pending/message" | tr -d ' ')" -le 900 ] &&
    grep -qF "$key.codex-probe/last-output" "$pending/message" &&
    grep -qF "$key.finished-probe/last-output" "$pending/message" &&
    grep -qF "$key.probe/last-output" "$pending/message"
}
assert_ok "(m) 3 spills on Codex obey ANDERTON_NOTICE_MAX_BYTES=900 with all 3 pointers" check_m_codex

reset_state
spawn; p_agy=$pid
p_agy_start=$(bash -c '. "$1/session-lib.sh" && proc_start "$2"' _ "$scripts" "$p_agy")
agy_sid="agy-$p_agy-batch"
agy_pending="$CLAUDE_CONFIG_DIR/anderton/$key.$agy_sid.pending"
rm -rf "$agy_pending"
jq -nc --arg root "$repo_root" --arg sid "$agy_sid" --argjson apid "$p_agy" --arg astart "$p_agy_start" --arg cmd "$work/spill-custom.sh" \
  '{root:$root, scope:null, provider:"agy", sessionId:$sid, agyPid:$apid, agyStart:$astart, pane:"w1:p1", socket:"/nonexistent/herdr.sock", dir:$root, name:"lead-agy", claimId:"claim-agy-m", probe:{command:$cmd, every:60}}' \
  > "$claim"
printf '%s\n' "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json" > "$FAKE_CODEX_WORKERS"
printf '{"name":"w1","provider":"codex"}\n' > "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"
python3 -c 'print("C" * 700)' > "$FAKE_CODEX_OUT"
python3 -c 'print("F" * 700)' > "$FAKE_FINISHED_OUT"
(trap - EXIT; exec env ANDERTON_WATCH_TICK=0.1 ANDERTON_COALESCE_SEC=0 ANDERTON_DIGEST_EVERY=0 ANDERTON_NOTICE_MAX_BYTES=900 "$fake_bin/watch.sh" --agy "$claim") > "$work/agy-watch.out" 2>&1 &
awp=$!
for _ in $(seq 1 100); do [ -f "$agy_pending/message" ] && break; kill -0 "$awp" 2>/dev/null || break; sleep 0.1; done
kill "$awp" 2>/dev/null || true
wait "$awp" 2>/dev/null || true
check_m_agy() {
  [ -f "$agy_pending/message" ] &&
    [ "$(wc -c < "$agy_pending/message" | tr -d ' ')" -le 900 ] &&
    grep -qF "Anderton notice " "$agy_pending/message" &&
    grep -qF "$key.codex-probe/last-output" "$agy_pending/message" &&
    grep -qF "$key.finished-probe/last-output" "$agy_pending/message" &&
    grep -qF "$key.probe/last-output" "$agy_pending/message"
}
assert_ok "(m) 3 spills on agy obey ANDERTON_NOTICE_MAX_BYTES=900 including agy notice prefix" check_m_agy
rm -rf "$agy_pending" "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"

cat > "$work/spill-defer.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-deferred\n' > "$ANDERTON_PROBE_STAGE/defer-bm"
python3 -c 'print("U" * 700 + "\nDEFERRED-TAIL-MARKER")'
EOF
chmod +x "$work/spill-defer.sh"
reset_state
write_codex_claim "$(jq -nc --arg c "$work/spill-defer.sh" '{command:$c, every:60}')"
printf '%s\n' "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json" > "$FAKE_CODEX_WORKERS"
printf '{"name":"w1","provider":"codex"}\n' > "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"
python3 -c 'print("C" * 700)' > "$FAKE_CODEX_OUT"
python3 -c 'print("F" * 700)' > "$FAKE_FINISHED_OUT"
mkdir -p "$CLAUDE_CONFIG_DIR/anderton/$key.probe"
printf 'SENTINEL-PREV-OUTPUT\n' > "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output"
hdr_len=$(printf 'Anderton watch: your probe found something new. Nothing has been answered or approved.\n' | wc -c | tr -d ' ')
ptr_codex_len=$(printf '(cut: %s/anderton/%s.codex-probe/last-output)\n' "$CLAUDE_CONFIG_DIR" "$key" | wc -c | tr -d ' ')
ptr_fin_len=$(printf '(cut: %s/anderton/%s.finished-probe/last-output)\n' "$CLAUDE_CONFIG_DIR" "$key" | wc -c | tr -d ' ')
tight_cap=$((hdr_len + ptr_codex_len + ptr_fin_len))
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES="$tight_cap" FAKE_NOTICE_ACK=0 || true
check_m_defer_stage() {
  [ -f "$pending/message" ] &&
    [ "$(wc -c < "$pending/message" | tr -d ' ')" -le "$tight_cap" ] &&
    python3 -c 'import sys; open(sys.argv[1], "rb").read().decode("utf-8")' "$pending/message" &&
    grep -qF "$key.codex-probe/last-output" "$pending/message" &&
    grep -qF "$key.finished-probe/last-output" "$pending/message" &&
    ! grep -qF "$key.probe/last-output" "$pending/message" &&
    [ ! -d "$pending/probes/custom" ] &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output")" = "SENTINEL-PREV-OUTPUT" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/defer-bm" ]
}
assert_ok "(m) 3 spills under tight cap defer 3rd probe without overwriting last-output or staging it" check_m_defer_stage
run_codex_watch_until 100 pending_cleared ANDERTON_WATCH_TICK=5 ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES="$tight_cap" FAKE_NOTICE_ACK=1 || true
check_m_defer_ack1() {
  [ ! -d "$pending" ] &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/codex-w1" ] &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.finished-probe/bookmarks/finished-w1" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/defer-bm" ] &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output")" = "SENTINEL-PREV-OUTPUT" ]
}
assert_ok "(m) acking first notice commits only the 2 represented probes and leaves deferred probe intact" check_m_defer_ack1
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES="$tight_cap" FAKE_NOTICE_ACK=0 || true
check_m_defer_next() {
  [ -f "$pending/message" ] &&
    [ "$(wc -c < "$pending/message" | tr -d ' ')" -le "$tight_cap" ] &&
    python3 -c 'import sys; open(sys.argv[1], "rb").read().decode("utf-8")' "$pending/message" &&
    grep -qF "$key.probe/last-output" "$pending/message" &&
    [ -d "$pending/probes/custom" ] &&
    grep -qF "DEFERRED-TAIL-MARKER" "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/defer-bm" ]
}
assert_ok "(m) next watch delivers deferred 3rd probe cleanly without manual last reset" check_m_defer_next
run_codex_watch_until 100 pending_cleared ANDERTON_WATCH_TICK=5 ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES="$tight_cap" FAKE_NOTICE_ACK=1 || true
assert_ok "(m) acking deferred 3rd probe commits its bookmark" test -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/defer-bm"
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"

# (n) Final peer block always has a blank-line boundary before the next section (with and without reply command).
reset_state
write_codex_claim null
put_peer "sep-reply" "REPLY-PEER-BODY"
printf '=== sep-block-1 (waiting on approval)\n' > "$FAKE_BLOCKED_FILE"
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_n_reply() {
  python3 -c 'import sys; t = open(sys.argv[1]).read(); sys.exit(0 if "<message>\x27\n\nAnderton watch:" in t and "<message>\x27Anderton watch:" not in t else 1)' "$pending/message"
}
assert_ok "(n) peer with reply command separates cleanly from next section" check_n_reply

reset_state
write_codex_claim null
mkdir -p "$mailbox"
jq -nc '{id:"sep-noreply", from:"peer-example", fromScope:null, fromRoot:null, text:"NO-REPLY-BODY"}' > "$mailbox/000000000099-sep-noreply.json"
printf '=== sep-block-2 (waiting on approval)\n' > "$FAKE_BLOCKED_FILE"
run_codex_watch_until 40 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_n_noreply() {
  python3 -c 'import sys; t = open(sys.argv[1]).read(); sys.exit(0 if "NO-REPLY-BODY\n\nAnderton watch:" in t and "NO-REPLY-BODYAnderton watch:" not in t else 1)' "$pending/message"
}
assert_ok "(n) peer without reply command separates cleanly from next section" check_n_noreply

# (o) First peer commit failure and custom-probe claim-read failure retain pending state and retry without duplicate notice.
reset_state
write_codex_claim null
put_peer "peer-c1" "COMMIT-ONE"
put_peer "peer-c2" "COMMIT-TWO"
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_LOG="" FAKE_NOTICE_ACK=0 || true
o_peer_log="$work/o-peer-notice.log"
rm -f "$o_peer_log" "$work/mv-peer1.faulted"
: > "$work/fail-mv-peer1"
mv_peer1_faulted() {
  if [ -e "$pending/acked" ] && [ -e "$work/mv-peer1.faulted" ]; then
    sleep 0.2
    return 0
  fi
  return 1
}
PATH="$fault_bin:$PATH" run_codex_watch_until 100 mv_peer1_faulted ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_LOG="$o_peer_log" FAKE_NOTICE_ACK=1 || true
check_o_peer_held() {
  [ -d "$pending" ] && [ -e "$pending/acked" ] &&
    ls "$mailbox"/*-peer-c1.json >/dev/null 2>&1 &&
    [ "$(wc -l < "$o_peer_log" | tr -d ' ')" -eq 1 ]
}
assert_ok "(o) failed first peer rename keeps pending state and avoids deleting acknowledged message" check_o_peer_held
rm -f "$work/fail-mv-peer1"
PATH="$fault_bin:$PATH" run_codex_watch_until 100 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_LOG="$o_peer_log" FAKE_NOTICE_ACK=1 || true
check_o_peer_done() {
  [ ! -d "$pending" ] && [ "$(mail_count)" -eq 0 ] &&
    [ "$(wc -l < "$o_peer_log" | tr -d ' ')" -eq 1 ]
}
assert_ok "(o) retry after peer rename fault finishes both peers without duplicate submission" check_o_peer_done

reset_state
cat > "$work/cmd-check-probe.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-cmd\n' > "$ANDERTON_PROBE_STAGE/cmd-bm"
echo "CMD-CHECK-NEWS"
EOF
chmod +x "$work/cmd-check-probe.sh"
write_codex_claim "$(jq -nc --arg c "$work/cmd-check-probe.sh" '{command:$c, every:60}')"
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_LOG="" FAKE_NOTICE_ACK=0 || true
o_jq_log="$work/o-jq-notice.log"
rm -f "$o_jq_log" "$work/jq-cmd.faulted"
: > "$work/fail-jq-cmd"
jq_cmd_faulted() {
  if [ -e "$pending/acked" ] && [ -e "$work/jq-cmd.faulted" ]; then
    sleep 0.2
    return 0
  fi
  return 1
}
PATH="$fault_bin:$PATH" run_codex_watch_until 100 jq_cmd_faulted ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_LOG="$o_jq_log" FAKE_NOTICE_ACK=1 || true
check_o_jq_held() {
  [ -d "$pending" ] && [ -d "$pending/probes/custom/run" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/cmd-bm" ] &&
    [ "$(wc -l < "$o_jq_log" | tr -d ' ')" -eq 1 ]
}
assert_ok "(o) failed claim read during custom probe commit preserves staged run and bookmark" check_o_jq_held
rm -f "$work/fail-jq-cmd"
PATH="$fault_bin:$PATH" run_codex_watch_until 100 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_LOG="$o_jq_log" FAKE_NOTICE_ACK=1 || true
check_o_jq_done() {
  [ ! -d "$pending" ] &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/cmd-bm" ] &&
    [ "$(wc -l < "$o_jq_log" | tr -d ' ')" -eq 1 ]
}
assert_ok "(o) retry after claim-read fault commits custom probe bookmark without duplicate submission" check_o_jq_done

# (p) Failed cut_utf8_bytes on non-empty probe output fails closed and never advances bookmarks.
reset_state
cat > "$work/cut-probe.sh" <<EOF
#!/usr/bin/env bash
: > "$work/cut-probe.ran"
printf 'bm-cut\n' > "\$ANDERTON_PROBE_STAGE/cut-bm"
echo "CUT-MUST-NOT-DISAPPEAR"
EOF
chmod +x "$work/cut-probe.sh"
cut_probe_done() {
  [ -e "$work/cut-probe.ran" ] && ! ls -d "$CLAUDE_CONFIG_DIR/anderton/$key.probe"/run.* >/dev/null 2>&1
}
rm -f "$work/cut-probe.ran"
: > "$work/fail-cut-utf8"
write_codex_claim "$(jq -nc --arg c "$work/cut-probe.sh" '{command:$c, every:60}')"
PATH="$fault_bin:$PATH" run_codex_watch_until 100 cut_probe_done ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
rm -f "$work/fail-cut-utf8"
check_p_cut_fail() {
  [ -e "$work/cut-probe.ran" ] &&
    [ ! -d "$pending" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/cut-bm" ]
}
assert_ok "(p) failed cut_utf8_bytes on non-empty output never commits bookmark" check_p_cut_fail

# (q) Failed key-scan grep (exit 2) on oversized keyed output fails closed with no raw spill leak.
reset_state
cat > "$work/keygrep-probe.sh" <<EOF
#!/usr/bin/env bash
: > "$work/keygrep-probe.ran"
printf 'bm-grep\n' > "\$ANDERTON_PROBE_STAGE/grep-bm"
printf '[key example:other] FOREIGN-SECRET-LEAK\n'
python3 -c 'print("G" * 6200)'
EOF
chmod +x "$work/keygrep-probe.sh"
keygrep_probe_done() {
  [ -e "$work/keygrep-probe.ran" ] && ! ls -d "$CLAUDE_CONFIG_DIR/anderton/$key.probe"/run.* >/dev/null 2>&1
}
rm -f "$work/keygrep-probe.ran"
: > "$work/fail-key-grep"
write_codex_claim "$(jq -nc --arg c "$work/keygrep-probe.sh" '{command:$c, every:60}')"
PATH="$fault_bin:$PATH" FAKE_OWNER_MODE=forward run_codex_watch_until 100 keygrep_probe_done ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
rm -f "$work/fail-key-grep"
check_q_grep_fail() {
  [ -e "$work/keygrep-probe.ran" ] &&
    [ ! -d "$pending" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/grep-bm" ]
}
assert_ok "(q) failed key-scan grep (exit 2) prevents raw spill leak and bookmark commit" check_q_grep_fail

# (r) Router failure on oversized keyed output writes last-output with full tail and keeps bookmark pre-ack.
reset_state
cat > "$work/rtfail-probe.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-rtfail\n' > "$ANDERTON_PROBE_STAGE/rtfail-bm"
printf '[key example:other] KEYED-ITEM\n'
python3 -c 'print("R" * 6200)'
printf 'LOCAL-TAIL-SURVIVES\n'
EOF
chmod +x "$work/rtfail-probe.sh"
write_codex_claim "$(jq -nc --arg c "$work/rtfail-probe.sh" '{command:$c, every:60}')"
FAKE_OWNER_MODE=fail run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=0 || true
check_r_router_fail() {
  [ -f "$pending/message" ] &&
    grep -qF "NOT ROUTED (the router failed:" "$pending/message" &&
    grep -qF "$key.probe/last-output" "$pending/message" &&
    [ -s "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" ] &&
    grep -qF "LOCAL-TAIL-SURVIVES" "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/rtfail-bm" ]
}
assert_ok "(r) router failure on oversized keyed output preserves tail in last-output pre-ack" check_r_router_fail
FAKE_OWNER_MODE=fail run_codex_watch_until 100 pending_cleared ANDERTON_COALESCE_SEC=0 FAKE_NOTICE_ACK=1 || true
assert_ok "(r) router-fail bookmark commits after ack" test -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/rtfail-bm"

# (s) Mandatory-over-cap preservation: flagged (NOT ROUTED) and failure-alert probes with 6,200-byte normal payload
# still spill last-output and emit their pointer even when mandatory minimum exceeds ANDERTON_NOTICE_MAX_BYTES=332;
# when the mandatory minimum fits, a mixed batch defers plain probes so total bytes stay <= cap.
reset_state
cat > "$work/rtfail-tight-probe.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-rt-tight\n' > "$ANDERTON_PROBE_STAGE/rt-tight-bm"
printf '[key example:other] KEYED-TIGHT-ITEM\n'
python3 -c 'print("R" * 6200)'
printf 'ROUTED-FAIL-TIGHT-TAIL\n'
EOF
chmod +x "$work/rtfail-tight-probe.sh"
write_codex_claim "$(jq -nc --arg c "$work/rtfail-tight-probe.sh" '{command:$c, every:60}')"
FAKE_OWNER_MODE=fail run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES=332 FAKE_NOTICE_ACK=0 || true
check_s_rtfail_pre() {
  [ -f "$pending/message" ] &&
    python3 -c 'import sys; open(sys.argv[1], "rb").read().decode("utf-8")' "$pending/message" &&
    grep -qF "NOT ROUTED (the router failed:" "$pending/message" &&
    grep -qF "$key.probe/last-output" "$pending/message" &&
    [ -s "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" ] &&
    grep -qF "ROUTED-FAIL-TIGHT-TAIL" "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/rt-tight-bm" ]
}
assert_ok "(s) mandatory-over-cap: NOT ROUTED + 6200-byte payload under 332-byte cap spills last-output and emits pointer pre-ack" check_s_rtfail_pre
FAKE_OWNER_MODE=fail run_codex_watch_until 100 pending_cleared ANDERTON_WATCH_TICK=5 ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES=332 FAKE_NOTICE_ACK=1 || true
check_s_rtfail_post() {
  [ ! -d "$pending" ] &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/rt-tight-bm" ] &&
    grep -qF "ROUTED-FAIL-TIGHT-TAIL" "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output"
}
assert_ok "(s) mandatory-over-cap: NOT ROUTED + 6200-byte payload keeps last-output after ack" check_s_rtfail_post

reset_state
cat > "$work/alert-tight-probe.sh" <<'EOF'
#!/usr/bin/env bash
printf 'bm-alert-tight\n' > "$ANDERTON_PROBE_STAGE/alert-tight-bm"
python3 -c 'print("A" * 6200)'
printf 'ALERT-TIGHT-TAIL\n'
echo 'probe failing: simulated probe failure under tight cap' >&2
exit 1
EOF
chmod +x "$work/alert-tight-probe.sh"
write_codex_claim "$(jq -nc --arg c "$work/alert-tight-probe.sh" '{command:$c, every:60}')"
mkdir -p "$CLAUDE_CONFIG_DIR/anderton/$key.probe"
echo 2 > "$CLAUDE_CONFIG_DIR/anderton/$key.probe/failures"
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES=332 FAKE_NOTICE_ACK=0 || true
check_s_alert_pre() {
  [ -f "$pending/message" ] &&
    python3 -c 'import sys; open(sys.argv[1], "rb").read().decode("utf-8")' "$pending/message" &&
    grep -qF "probe failing: simulated probe failure under tight cap" "$pending/message" &&
    grep -qF "$key.probe/last-output" "$pending/message" &&
    [ -s "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" ] &&
    grep -qF "ALERT-TIGHT-TAIL" "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/alert-tight-bm" ]
}
assert_ok "(s) mandatory-over-cap: failure alert + 6200-byte payload under 332-byte cap spills last-output and emits pointer pre-ack" check_s_alert_pre
run_codex_watch_until 100 pending_cleared ANDERTON_WATCH_TICK=5 ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES=332 FAKE_NOTICE_ACK=1 || true
check_s_alert_post() {
  [ ! -d "$pending" ] &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/alert-tight-bm" ] &&
    grep -qF "ALERT-TIGHT-TAIL" "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output"
}
assert_ok "(s) mandatory-over-cap: failure alert + 6200-byte payload keeps last-output after ack" check_s_alert_post

reset_state
write_codex_claim "$(jq -nc --arg c "$work/alert-tight-probe.sh" '{command:$c, every:60}')"
printf '%s\n' "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json" > "$FAKE_CODEX_WORKERS"
printf '{"name":"w1","provider":"codex"}\n' > "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"
python3 -c 'print("C" * 700)' > "$FAKE_CODEX_OUT"
mkdir -p "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe" "$CLAUDE_CONFIG_DIR/anderton/$key.probe"
printf 'CODEX-SENTINEL\n' > "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/last-output"
echo 2 > "$CLAUDE_CONFIG_DIR/anderton/$key.probe/failures"
hdr_len=$(printf 'Anderton watch: your probe found something new. Nothing has been answered or approved.\n' | wc -c | tr -d ' ')
alert_line_len=$(printf 'Anderton watch: probe failing: simulated probe failure under tight cap (3 runs in a row; at most one such alert an hour). What it watches is not being checked; nothing new is not a quiet day.\n' | wc -c | tr -d ' ')
ptr_custom_len=$(printf '(cut: %s/anderton/%s.probe/last-output)\n' "$CLAUDE_CONFIG_DIR" "$key" | wc -c | tr -d ' ')
alert_fit_cap=$((hdr_len + alert_line_len + ptr_custom_len))
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES="$alert_fit_cap" FAKE_NOTICE_ACK=0 || true
check_s_mixed_pre() {
  [ -f "$pending/message" ] &&
    [ "$(wc -c < "$pending/message" | tr -d ' ')" -le "$alert_fit_cap" ] &&
    python3 -c 'import sys; open(sys.argv[1], "rb").read().decode("utf-8")' "$pending/message" &&
    grep -qF "probe failing: simulated probe failure under tight cap" "$pending/message" &&
    grep -qF "$key.probe/last-output" "$pending/message" &&
    ! grep -qF "$key.codex-probe/last-output" "$pending/message" &&
    [ -d "$pending/probes/custom" ] &&
    [ ! -d "$pending/probes/codex" ] &&
    grep -qF "ALERT-TIGHT-TAIL" "$CLAUDE_CONFIG_DIR/anderton/$key.probe/last-output" &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/last-output")" = "CODEX-SENTINEL" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/alert-tight-bm" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/codex-w1" ]
}
assert_ok "(s) mixed batch under alert_fit_cap stays <= cap and defers plain codex probe" check_s_mixed_pre
run_codex_watch_until 100 pending_cleared ANDERTON_WATCH_TICK=5 ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES="$alert_fit_cap" FAKE_NOTICE_ACK=1 || true
check_s_mixed_ack1() {
  [ ! -d "$pending" ] &&
    [ -f "$CLAUDE_CONFIG_DIR/anderton/$key.probe/bookmarks/alert-tight-bm" ] &&
    [ ! -e "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/bookmarks/codex-w1" ] &&
    [ "$(cat "$CLAUDE_CONFIG_DIR/anderton/$key.codex-probe/last-output")" = "CODEX-SENTINEL" ]
}
assert_ok "(s) mixed batch ack commits only alert probe and preserves deferred codex probe" check_s_mixed_ack1
run_codex_watch_until 100 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES="$alert_fit_cap" FAKE_NOTICE_ACK=0 || true
check_s_mixed_next() {
  [ -f "$pending/message" ] &&
    [ "$(wc -c < "$pending/message" | tr -d ' ')" -le "$alert_fit_cap" ] &&
    grep -qF "$key.codex-probe/last-output" "$pending/message" &&
    [ -d "$pending/probes/codex" ]
}
assert_ok "(s) mixed batch deferred codex probe ships next watch within alert_fit_cap" check_s_mixed_next
rm -f "$CLAUDE_CONFIG_DIR/anderton/workers/w1.json"

if [ "$failures" -gt 0 ]; then
  echo "$failures watch-batch check(s) failed"
  exit 1
fi
echo "watch-batch: ok"
