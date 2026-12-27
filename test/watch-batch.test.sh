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

# Build a fake script dir copying watch.sh + session-lib.sh + helper scripts so we can inject deterministic
# blocked/probe/codex/finished responses without modifying production code.
fake_bin="$work/fake-scripts"
mkdir -p "$fake_bin"
cp "$scripts/watch.sh" "$scripts/session-lib.sh" "$scripts/claude-worker.py" "$scripts/worker_reports.py" "$scripts/owner.sh" "$fake_bin/"
chmod +x "$fake_bin/watch.sh" "$fake_bin/claude-worker.py" "$fake_bin/owner.sh"

cat > "$fake_bin/waiting.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --blocked)
    if [ -n "${FAKE_DRAIN_SENTINEL:-}" ] && [ ! -e "$FAKE_DRAIN_SENTINEL" ]; then
      : > "$FAKE_DRAIN_SENTINEL"
    fi
    if [ -n "${ANDERTON_PENDING_PROBE_STAGE:-}" ] && [ -n "${FAKE_STAGE_LOG:-}" ]; then
      printf '%s\n' "$ANDERTON_PENDING_PROBE_STAGE" >> "$FAKE_STAGE_LOG"
    fi
    [ ! -f "${FAKE_BLOCKED_FILE:-}" ] || cat "$FAKE_BLOCKED_FILE"
    ;;
  --codex-workers | --workers)
    [ ! -f "${FAKE_CODEX_WORKERS:-}" ] || cat "$FAKE_CODEX_WORKERS"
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
  rm -rf "$pending" "$reported" "$CLAUDE_CONFIG_DIR/anderton/$key.blocked" \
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
run_codex_watch_until 50 pending_ready ANDERTON_COALESCE_SEC=0 ANDERTON_NOTICE_MAX_BYTES=600 FAKE_NOTICE_ACK=0 || true
check_d_route() {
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

if [ "$failures" -gt 0 ]; then
  echo "$failures watch-batch check(s) failed"
  exit 1
fi
echo "watch-batch: ok"
