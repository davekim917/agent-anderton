#!/usr/bin/env bash
# Structured SQLite handoff store: schema, CLI round-trip, 8 KB cap, auth, legacy .md preservation, permissions, concurrency.
# Runs under macOS's bash 3.2 and BSD userland as well as Linux.
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

root="$(cd "$(dirname "$0")/.." && pwd)"
scripts="$root/skills/anderton/scripts"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-handoff.XXXXXX")
sleepers=""
cleanup() {
  for p in $sleepers; do kill "$p" 2>/dev/null || true; done
  chmod -R u+rwx "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

export CLAUDE_CONFIG_DIR="$work/claude"
export ANDERTON_HANDOFF_DIR="$work/handoff"
export TZ=UTC
mkdir -p "$CLAUDE_CONFIG_DIR/sessions" "$ANDERTON_HANDOFF_DIR"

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

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

spawn() {
  sleep 600 &
  pid=$!
  sleepers="$sleepers $pid"
}

session() { # session <pid> <sid> <cwd> <name>
  local now_ms
  now_ms="$(date +%s)000"
  jq -nc --argjson pid "$1" --arg sid "$2" --arg cwd "$3" --arg name "$4" --argjson started "$now_ms" \
    '{pid:$pid, sessionId:$sid, cwd:$cwd, name:$name, startedAt:$started, status:"idle"}' \
    > "$CLAUDE_CONFIG_DIR/sessions/$1.json"
}

repo="$work/example-repo"
empty_repo="$work/empty-repo"
mkdir -p "$repo" "$empty_repo"
git -C "$repo" init -q
git -C "$empty_repo" init -q
repo_root=$(cd "$repo" && pwd -P)
empty_root=$(cd "$empty_repo" && pwd -P)
key=$(bash -c '. "$1/session-lib.sh" && basename "$(holder_path "$2" "$3")" .json' _ "$scripts" "$repo_root" "")
empty_key=$(bash -c '. "$1/session-lib.sh" && basename "$(holder_path "$2" "$3")" .json' _ "$scripts" "$empty_root" "")
proj_key=$(bash -c '. "$1/session-lib.sh" && basename "$(holder_path "$2" "$3")" .json' _ "$scripts" "$repo_root" "alpha-svc")
db="$ANDERTON_HANDOFF_DIR/$key.db"
empty_db="$ANDERTON_HANDOFF_DIR/$empty_key.db"
legacy_md="$ANDERTON_HANDOFF_DIR/$key.md"
proj_db="$ANDERTON_HANDOFF_DIR/$proj_key.db"

spawn; p_holder=$pid; session "$p_holder" "sess-holder" "$repo_root" "lead-example"
spawn; p_other=$pid; session "$p_other" "sess-other" "$repo_root" "bystander-example"
spawn; p_proj=$pid; session "$p_proj" "sess-proj" "$repo_root" "alpha-example"

as_holder() {
  (cd "$repo_root" && env CLAUDE_PID="$p_holder" CLAUDE_CODE_SESSION_ID="sess-holder" "$@")
}
as_other() {
  (cd "$repo_root" && env CLAUDE_PID="$p_other" CLAUDE_CODE_SESSION_ID="sess-other" "$@")
}
as_proj() {
  (cd "$repo_root" && env CLAUDE_PID="$p_proj" CLAUDE_CODE_SESSION_ID="sess-proj" "$@")
}

# 0. Reads on a repo with no DB must not create one.
as_other "$scripts/handoff.sh" --root "$empty_root" show >/dev/null
as_other "$scripts/handoff.sh" --root "$empty_root" log >/dev/null
as_other "$scripts/handoff.sh" --root "$empty_root" export >/dev/null
assert_ok "read-only commands do not create a missing DB" test ! -e "$empty_db"

# 1. Legacy .md preservation + banner + waiting.sh --handoff fallback before .db exists
cat > "$legacy_md" <<'EOF'
# Handoff: Example Legacy

## Open
- legacy-item: move checkout helper
EOF
TZ=UTC touch -t 202601020304.05 "$legacy_md"
legacy_sha=$(sha256_file "$legacy_md")

as_holder "$scripts/claim.sh" > "$work/claim-first.out" 2>&1
check_claim() {
  [ -f "$db" ] &&
    grep -qF "Handoff DB: $db (0 open, 0 blocked; updated " "$work/claim-first.out" &&
    grep -qF "Run handoff.sh show." "$work/claim-first.out"
}
assert_ok "claim creates .db with legacy_md_path and prints DB summary" check_claim
check_mode() {
  [ "$(python3 -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$db")" = "0o600" ]
}
assert_ok "db file mode is 0600" check_mode
check_legacy_sha() { [ "$(sha256_file "$legacy_md")" = "$legacy_sha" ]; }
assert_ok "legacy .md unchanged after claim" check_legacy_sha

mv "$db" "$work/saved.db"
md_fallback=$(as_holder "$scripts/waiting.sh" --handoff)
assert_ok "waiting.sh --handoff falls back to .md when no .db exists" \
  test "$md_fallback" = "Handoff file: $legacy_md (last changed 2026-01-02T03:04:05Z)."
mv "$work/saved.db" "$db"

schema_check=$(python3 -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
mode = c.execute("PRAGMA journal_mode").fetchone()[0].lower()
tables = sorted(r[0] for r in c.execute("SELECT name FROM sqlite_master WHERE type=\"table\" AND name NOT LIKE \"sqlite_%\""))
print(mode, ",".join(tables))
c.close()
' "$db")
assert_ok "db uses WAL mode and has exactly meta, items, events tables" \
  test "$schema_check" = "wal events,items,meta"

show_before_ack=$(as_holder "$scripts/handoff.sh" show)
check_banner_before() {
  printf '%s\n' "$show_before_ack" | grep -qF "Legacy handoff file (read-only): $legacy_md."
}
assert_ok "show displays legacy migration banner before ack-legacy" check_banner_before

show_json_before_ack=$(as_holder "$scripts/handoff.sh" show --json)
check_json_banner_before() {
  printf '%s' "$show_json_before_ack" |
    jq -e --arg p "$legacy_md" '.legacy_md_path == $p and .legacy_acked_at == null and (.legacy_banner | length > 0)' >/dev/null
}
assert_ok "show --json includes legacy_banner before ack-legacy" check_json_banner_before

# 2. Round-trip upsert / show / export / close / log
as_holder "$scripts/handoff.sh" upsert --id task-alpha --kind work --title "Migrate billing export" \
  --status blocked --waiting-on "owner-input" --owner "worker-a" --body "Waiting for schema choice." \
  --expires-at "2027-01-15T12:00:00Z" >/dev/null
as_holder "$scripts/handoff.sh" upsert --id dec-one --kind decision --title "Keep single export table" \
  --body "Avoid dual-write drift." >/dev/null
as_holder "$scripts/handoff.sh" upsert --id job-night --kind job --title "Nightly dry-run watcher" \
  --parent task-alpha --owner "session-1" --body "PID 4242 started 2026-12-27T01:00:00Z" >/dev/null
as_holder "$scripts/handoff.sh" upsert --id script-check --kind script --title "Smoke verifier" \
  --body "scripts/example-check.sh" >/dev/null
as_holder "$scripts/handoff.sh" upsert --id task-alpha --kind work --title "Migrate billing export v2" >/dev/null
as_holder "$scripts/handoff.sh" upsert --id task-done --kind work --title "Old task" >/dev/null
as_holder "$scripts/handoff.sh" close task-done --status "done" --note "Shipped in PR #1" >/dev/null
as_holder "$scripts/handoff.sh" upsert --id task-drop --kind work --title "Dropped idea" >/dev/null
as_holder "$scripts/handoff.sh" close task-drop --status dropped --note "Superseded" >/dev/null

show_rt=$(as_holder "$scripts/handoff.sh" show)
check_show_rt() {
  printf '%s\n' "$show_rt" | grep -qF "[blocked] task-alpha (work): Migrate billing export v2" &&
    printf '%s\n' "$show_rt" | grep -qF "waiting on: owner-input" &&
    printf '%s\n' "$show_rt" | grep -qF "Waiting for schema choice." &&
    printf '%s\n' "$show_rt" | grep -qF "[open] dec-one (decision)" &&
    printf '%s\n' "$show_rt" | grep -qF "[open] job-night (job)" &&
    printf '%s\n' "$show_rt" | grep -qF "[open] script-check (script)" &&
    ! printf '%s\n' "$show_rt" | grep -qF "task-done" &&
    ! printf '%s\n' "$show_rt" | grep -qF "task-drop" &&
    printf '%s\n' "$show_rt" | grep -qF "Closed: 2 item(s) (1 done, 1 dropped). History: handoff.sh log"
}
assert_ok "show lists active items (blocked first) and excludes closed items" check_show_rt

export_md=$(as_holder "$scripts/handoff.sh" export)
check_export_md() {
  printf '%s\n' "$export_md" | grep -qF "## Open work" &&
    printf '%s\n' "$export_md" | grep -qF "## Decisions and constraints" &&
    printf '%s\n' "$export_md" | grep -qF "## Running or scheduled jobs" &&
    printf '%s\n' "$export_md" | grep -qF "## Helper scripts" &&
    printf '%s\n' "$export_md" | grep -qF "Migrate billing export v2" &&
    ! printf '%s\n' "$export_md" | grep -qF "task-done"
}
assert_ok "export outputs Markdown sections with active items only" check_export_md

log_item=$(as_holder "$scripts/handoff.sh" log --item task-alpha --json)
check_log_item() {
  printf '%s' "$log_item" | jq -e 'length == 2 and all(.[]; .item_id == "task-alpha")' >/dev/null
}
assert_ok "log --item returns only that item's events" check_log_item

log_lim=$(as_holder "$scripts/handoff.sh" log --limit 3 --json)
check_log_lim() {
  printf '%s' "$log_lim" | jq -e 'length == 3 and (.[0].seq > .[1].seq)' >/dev/null
}
assert_ok "log --limit bounds event count" check_log_lim

db_status=$(as_holder "$scripts/waiting.sh" --handoff)
check_db_status() {
  printf '%s\n' "$db_status" |
    grep -qE '^Handoff DB: .* \(3 open, 1 blocked; updated [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\)\.$'
}
assert_ok "waiting.sh --handoff reports .db updated_at" check_db_status

# 3. Non-holder write refusal; read-only allowed with --root / --project
as_proj "$scripts/claim.sh" --project alpha-svc >/dev/null
as_proj "$scripts/handoff.sh" upsert --id alpha-task --kind work --title "Alpha service task" >/dev/null

set +e
as_other "$scripts/handoff.sh" --root "$repo_root" upsert --id illegal-write --kind work --title "Nope" >/dev/null 2>&1
rc_upsert=$?
as_other "$scripts/handoff.sh" --root "$repo_root" close task-alpha --status "done" >/dev/null 2>&1
rc_close=$?
as_other "$scripts/handoff.sh" --root "$repo_root" ack-legacy >/dev/null 2>&1
rc_ack=$?
set -e
check_refused() { [ "$rc_upsert" -eq 3 ] && [ "$rc_close" -eq 3 ] && [ "$rc_ack" -eq 3 ]; }
assert_ok "non-holder writes (upsert, close, ack-legacy) are refused" check_refused
check_unchanged() { ! as_other "$scripts/handoff.sh" --root "$repo_root" show | grep -qF "illegal-write"; }
assert_ok "refused write left DB unchanged" check_unchanged

ro_repo=$(as_other "$scripts/handoff.sh" --root "$repo_root" show)
ro_proj=$(as_other "$scripts/handoff.sh" --root "$repo_root" --project alpha-svc show)
ro_log=$(as_other "$scripts/handoff.sh" --root "$repo_root" --project alpha-svc log --limit 5)
ro_export=$(as_other "$scripts/handoff.sh" --root "$repo_root" --project alpha-svc export)
check_ro() {
  printf '%s\n' "$ro_repo" | grep -qF "task-alpha" &&
    printf '%s\n' "$ro_proj" | grep -qF "alpha-task" &&
    printf '%s\n' "$ro_log" | grep -qF "alpha-task" &&
    printf '%s\n' "$ro_export" | grep -qF "Alpha service task" &&
    [ -f "$proj_db" ]
}
assert_ok "non-holder reads succeed with --root and --project" check_ro

# 4. ack-legacy clears banner without modifying legacy .md
as_holder "$scripts/handoff.sh" ack-legacy >/dev/null
show_after_ack=$(as_holder "$scripts/handoff.sh" show)
show_json_after_ack=$(as_holder "$scripts/handoff.sh" show --json)
check_after_ack() {
  ! printf '%s\n' "$show_after_ack" | grep -qF "Legacy handoff file (read-only):" &&
    printf '%s' "$show_json_after_ack" | jq -e '.legacy_acked_at != null and (has("legacy_banner") | not)' >/dev/null &&
    [ "$(sha256_file "$legacy_md")" = "$legacy_sha" ]
}
assert_ok "ack-legacy clears banner and preserves legacy .md checksum" check_after_ack

# 5. Concurrent writes succeed cleanly via WAL + busy_timeout
pids=""
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
  (as_holder "$scripts/handoff.sh" upsert --id "conc-$i" --kind work --title "Concurrent item $i" --body "Writer $i") >/dev/null 2>"$work/conc-$i.err" &
  pids="$pids $!"
done
conc_ok=1
for p in $pids; do
  if ! wait "$p"; then conc_ok=0; fi
done
if [ "$conc_ok" -eq 0 ]; then
  for ef in "$work"/conc-*.err; do
    if [ -s "$ef" ]; then echo "--- $ef ---"; cat "$ef"; fi
  done
fi
conc_count=$(python3 -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
print(c.execute("SELECT COUNT(*) FROM items WHERE id LIKE \"conc-%\"").fetchone()[0])
c.close()
' "$db")
check_conc() { [ "$conc_ok" -eq 1 ] && [ "$conc_count" -eq 12 ]; }
assert_ok "12 concurrent upserts all succeed without lock failure" check_conc

# 6. 8 KB cap with 500 closed + 50 open items
python3 -c '
import datetime, json, sqlite3, sys
db_path = sys.argv[1]
c = sqlite3.connect(db_path)
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
body = "x" * 350
c.execute("BEGIN IMMEDIATE")
c.execute("DELETE FROM items")
c.execute("DELETE FROM events")
for i in range(500):
    st = "done" if i % 2 == 0 else "dropped"
    c.execute(
        "INSERT INTO items (id, kind, status, title, body, created_at, updated_at, closed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        (f"closed-{i:03d}", "work", st, f"Closed example item {i}", body, now, now, now),
    )
    c.execute(
        "INSERT INTO events (item_id, at, actor_claim_id, op, detail) VALUES (?, ?, ?, ?, ?)",
        (f"closed-{i:03d}", now, "cap-claim", "close", json.dumps({"status": st})),
    )
for i in range(50):
    c.execute(
        "INSERT INTO items (id, kind, status, title, body, created_at, updated_at, closed_at) VALUES (?, ?, ?, ?, ?, ?, ?, NULL)",
        (f"open-{i:03d}", "work", "open", f"Open example item {i} with a moderately descriptive title", body, now, now),
    )
c.commit()
c.close()
' "$db"

cap_text=$(as_holder "$scripts/handoff.sh" show --max-bytes 8192)
cap_text_bytes=$(printf '%s' "$cap_text" | wc -c | tr -d ' ')
cap_json=$(as_holder "$scripts/handoff.sh" show --json --max-bytes 8192)
cap_json_bytes=$(printf '%s' "$cap_json" | wc -c | tr -d ' ')

check_cap_text() {
  [ "$cap_text_bytes" -le 8192 ] &&
    printf '%s\n' "$cap_text" | grep -qF "Closed: 500 item(s) (250 done, 250 dropped)." &&
    printf '%s\n' "$cap_text" | grep -qF "handoff.sh log" &&
    printf '%s\n' "$cap_text" | grep -qF "omitted"
}
assert_ok "show text obeys 8192-byte cap with 500 closed + 50 open and keeps count + log pointer" check_cap_text

check_cap_json() {
  [ "$cap_json_bytes" -le 8192 ] &&
    printf '%s' "$cap_json" | jq -e '.closed_count == 500 and .active_count == 50 and .omitted_count > 0 and .log_command == "handoff.sh log"' >/dev/null
}
assert_ok "show --json obeys 8192-byte cap, stays valid JSON, and keeps closed count + log pointer" check_cap_json

assert_ok "db permissions remain 0600 after writes" check_mode

# 7. Argument smuggling rejected; pre-existing 0644 DB tightened; interrupted 0-byte DB still records legacy .md;
# oversized first item does not hide smaller subsequent items; dash-led project name initializes its DB.
set +e
as_holder "$scripts/handoff.sh" upsert --db="$proj_db" --id smuggled --kind work --title "Bad" >/dev/null 2>&1
rc_smuggle_db=$?
as_holder "$scripts/handoff.sh" upsert --claim-id=spoofed --id smuggled --kind work --title "Bad" >/dev/null 2>&1
rc_smuggle_claim=$?
as_holder "$scripts/handoff.sh" upsert --role=other --id smuggled --kind work --title "Bad" >/dev/null 2>&1
rc_smuggle_role=$?
set -e
check_smuggle() { [ "$rc_smuggle_db" -eq 2 ] && [ "$rc_smuggle_claim" -eq 2 ] && [ "$rc_smuggle_role" -eq 2 ]; }
assert_ok "handoff.sh rejects smuggled --db, --claim-id, and --role flags" check_smuggle

chmod 0644 "$db"
as_holder "$scripts/handoff.sh" upsert --id perm-check --kind work --title "Retighten mode" >/dev/null
assert_ok "pre-existing 0644 db is tightened back to 0600 on write" check_mode

# Interrupted 0-byte DB before commit still records legacy_md_path on retry
retry_repo="$work/retry-repo"
mkdir -p "$retry_repo"
git -C "$retry_repo" init -q
retry_root=$(cd "$retry_repo" && pwd -P)
retry_key=$(bash -c '. "$1/session-lib.sh" && basename "$(holder_path "$2" "")" .json' _ "$scripts" "$retry_root")
retry_db="$ANDERTON_HANDOFF_DIR/$retry_key.db"
retry_md="$ANDERTON_HANDOFF_DIR/$retry_key.md"
printf 'legacy retry note\n' > "$retry_md"
: > "$retry_db"
chmod 0600 "$retry_db"
spawn; p_retry=$pid; session "$p_retry" "sess-retry" "$retry_root" "retry-example"
(cd "$retry_root" && env CLAUDE_PID="$p_retry" CLAUDE_CODE_SESSION_ID="sess-retry" "$scripts/claim.sh" >/dev/null)
retry_show=$(cd "$retry_root" && env CLAUDE_PID="$p_retry" CLAUDE_CODE_SESSION_ID="sess-retry" "$scripts/handoff.sh" show)
check_retry_banner() {
  printf '%s\n' "$retry_show" | grep -qF "Legacy handoff file (read-only): $retry_md."
}
assert_ok "interrupted 0-byte DB still records legacy_md_path and shows banner" check_retry_banner

# Dash-led project name initializes its DB cleanly via --key=value
dash_repo="$work/dash-repo"
mkdir -p "$dash_repo"
git -C "$dash_repo" init -q
dash_root=$(cd "$dash_repo" && pwd -P)
dash_key=$(bash -c '. "$1/session-lib.sh" && basename "$(holder_path "$2" "-ops")" .json' _ "$scripts" "$dash_root")
dash_db="$ANDERTON_HANDOFF_DIR/$dash_key.db"
spawn; p_dash=$pid; session "$p_dash" "sess-dash" "$dash_root" "dash-example"
(cd "$dash_root" && env CLAUDE_PID="$p_dash" CLAUDE_CODE_SESSION_ID="sess-dash" "$scripts/claim.sh" --project -ops >/dev/null)
assert_ok "dash-led project name initializes its handoff DB" test -f "$dash_db"

# Oversized first item in JSON does not hide smaller subsequent items
python3 -c '
import datetime, sqlite3, sys
c = sqlite3.connect(sys.argv[1])
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
c.execute("DELETE FROM items")
c.execute(
    "INSERT INTO items (id, kind, status, title, body, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
    ("huge-blocked", "work", "blocked", "Huge item", "b" * 2000, now, now),
)
c.execute(
    "INSERT INTO items (id, kind, status, title, body, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
    ("tiny-open", "work", "open", "Tiny", "ok", now, now),
)
c.commit(); c.close()
' "$retry_db"
skip_json=$(cd "$retry_root" && env CLAUDE_PID="$p_retry" CLAUDE_CODE_SESSION_ID="sess-retry" "$scripts/handoff.sh" show --json --max-bytes 1200)
skip_bytes=$(printf '%s' "$skip_json" | wc -c | tr -d ' ')
check_skip_json() {
  [ "$skip_bytes" -le 1200 ] &&
    printf '%s' "$skip_json" | jq -e '(.items | map(.id) == ["tiny-open"]) and .omitted_count == 1 and (.legacy_banner | length > 0)' >/dev/null
}
assert_ok "oversized first item is skipped while smaller item and legacy banner fit" check_skip_json

# Legacy machine-wide anderton.json holder resolves to canonical repo-hash DB, not anderton.db
legacy_repo="$work/legacy-holder-repo"
mkdir -p "$legacy_repo"
git -C "$legacy_repo" init -q
legacy_root=$(cd "$legacy_repo" && pwd -P)
legacy_repo_key=$(bash -c '. "$1/session-lib.sh" && basename "$(holder_path "$2" "")" .json' _ "$scripts" "$legacy_root")
legacy_repo_db="$ANDERTON_HANDOFF_DIR/$legacy_repo_key.db"
spawn; p_leg=$pid; session "$p_leg" "sess-leg" "$legacy_root" "leg-example"
jq -nc --argjson pid "$p_leg" --arg sid "sess-leg" --arg root "$legacy_root" \
  '{pid:$pid, sessionId:$sid, root:$root, startedAt:((now * 1000) | floor)}' > "$CLAUDE_CONFIG_DIR/anderton.json"
(cd "$legacy_root" && env CLAUDE_PID="$p_leg" CLAUDE_CODE_SESSION_ID="sess-leg" \
  "$scripts/handoff.sh" upsert --id leg-item --kind work --title "Canonical store" >/dev/null)
check_legacy_store() {
  [ -f "$legacy_repo_db" ] && [ ! -e "$ANDERTON_HANDOFF_DIR/anderton.db" ]
}
assert_ok "legacy anderton.json holder writes canonical repo-hash DB" check_legacy_store
rm -f "$CLAUDE_CONFIG_DIR/anderton.json"

# 8. EACCES (unreadable parent dir) fails loud across status/show/log/export, while ENOENT keeps missing-DB behavior.
perm_dir="$work/perm-handoff"
mkdir -p "$perm_dir"
perm_db="$perm_dir/$key.db"
cp "$db" "$perm_db"
chmod 000 "$perm_dir"
set +e
ANDERTON_HANDOFF_DIR="$perm_dir" "$scripts/handoff.sh" --root "$repo_root" show >/dev/null 2>&1; rc_p_show=$?
ANDERTON_HANDOFF_DIR="$perm_dir" "$scripts/handoff.sh" --root "$repo_root" show --json >/dev/null 2>&1; rc_p_show_json=$?
ANDERTON_HANDOFF_DIR="$perm_dir" "$scripts/handoff.sh" --root "$repo_root" log >/dev/null 2>&1; rc_p_log=$?
ANDERTON_HANDOFF_DIR="$perm_dir" "$scripts/handoff.sh" --root "$repo_root" export >/dev/null 2>&1; rc_p_export=$?
python3 -B "$scripts/handoff.py" status --db="$perm_db" >/dev/null 2>&1; rc_p_status=$?
set -e
chmod 700 "$perm_dir"
check_eacces() {
  [ "$rc_p_show" -ne 0 ] && [ "$rc_p_show_json" -ne 0 ] && [ "$rc_p_log" -ne 0 ] &&
    [ "$rc_p_export" -ne 0 ] && [ "$rc_p_status" -ne 0 ]
}
assert_ok "EACCES fails loud on show, show --json, log, export, and status" check_eacces

enoent_dir="$work/enoent-handoff"
mkdir -p "$enoent_dir"
enoent_db="$enoent_dir/$empty_key.db"
enoent_show=$(ANDERTON_HANDOFF_DIR="$enoent_dir" "$scripts/handoff.sh" --root "$empty_root" show)
enoent_log=$(ANDERTON_HANDOFF_DIR="$enoent_dir" "$scripts/handoff.sh" --root "$empty_root" log)
enoent_export=$(ANDERTON_HANDOFF_DIR="$enoent_dir" "$scripts/handoff.sh" --root "$empty_root" export)
enoent_status=$(python3 -B "$scripts/handoff.py" status --db="$enoent_db")
check_enoent() {
  printf '%s\n' "$enoent_show" | grep -qF "(no active items)" &&
    [ "$enoent_log" = "No events." ] &&
    printf '%s\n' "$enoent_export" | grep -qF "# Handoff:" &&
    printf '%s\n' "$enoent_status" | grep -qF "(not initialized)"
}
assert_ok "ENOENT preserves missing-DB behavior on show, log, export, and status" check_enoent

mkdir -p "$work/linked/real/deep"
ln -s real/deep "$work/linked/alias"
dotdot_db="$work/linked/alias/../store/example.db"
python3 -B "$scripts/handoff.py" init --db="$dotdot_db" --role="Example role" --root="$empty_root" --scope= \
  --legacy-md="$work/linked/none.md" --claim-id=claim-example >/dev/null 2>&1 && rc_dotdot=0 || rc_dotdot=$?
dotdot_status=$(python3 -B "$scripts/handoff.py" status --db="$dotdot_db" 2>&1) && rc_dotdot_status=0 || rc_dotdot_status=$?
check_dotdot() {
  [ "$rc_dotdot" -eq 0 ] && [ -f "$work/linked/real/store/example.db" ] && [ ! -e "$work/linked/store" ] &&
    [ "$rc_dotdot_status" -eq 0 ] && printf '%s\n' "$dotdot_status" | grep -qF "Handoff DB: $dotdot_db (0 open, 0 blocked; updated "
}
assert_ok "a store under a symbolic link and .. is made and read where they lead" check_dotdot

# The system refuses a ".." after a directory that does not exist, and after a file, so no store is made elsewhere.
: > "$work/linked/file"
store_at() { # store_at <db> <command> [args...]: handoff.py on that store; sets out and rc
  local store=$1 cmd=$2
  shift 2
  out=$(python3 -B "$scripts/handoff.py" "$cmd" --db="$store" "$@" 2>&1) && rc=0 || rc=$?
}
refused_store() { # refused_store <db> <reason>: init and upsert fail with it
  store_at "$1" init --role="Example role" --root="$empty_root" --claim-id=claim-example
  [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -qF "$2" || return 1
  store_at "$1" upsert --role="Example role" --root="$empty_root" --claim-id=claim-example --id=example-item --kind=decision --title=Example
  [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -qF "$2"
}
gap_db="$work/linked/alias/../missing/../gap-store/example.db"
check_gap() {
  refused_store "$gap_db" "No such file or directory" || return 1
  store_at "$gap_db" status
  [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qF "(not initialized)" &&
    [ ! -e "$work/linked/real/gap-store" ] && [ ! -e "$work/linked/real/missing" ] && [ ! -e "$work/linked/gap-store" ]
}
assert_ok "a store under a missing directory and .. is refused, made nowhere, and reads as not initialized" check_gap
file_db="$work/linked/file/../file-store/example.db"
check_file() {
  local cmd
  refused_store "$file_db" "Not a directory" || return 1
  for cmd in status show log export; do
    store_at "$file_db" "$cmd"
    [ "$rc" -eq 1 ] && printf '%s\n' "$out" | grep -qF "Not a directory" || return 1
  done
  [ ! -e "$work/linked/file-store" ]
}
assert_ok "a store under a file and .. is refused by every command and made nowhere" check_file

# 9. Killing only the handoff.sh wrapper while handoff.py waits on SQLite keeps the repo lock held until Python exits.
lock_repo="$work/lock-race-repo"
mkdir -p "$lock_repo"
git -C "$lock_repo" init -q
lock_root=$(cd "$lock_repo" && pwd -P)
lock_key=$(bash -c '. "$1/session-lib.sh" && basename "$(holder_path "$2" "")" .json' _ "$scripts" "$lock_root")
lock_claim="$CLAUDE_CONFIG_DIR/anderton/$lock_key.json"
lock_db="$ANDERTON_HANDOFF_DIR/$lock_key.db"
spawn; p_lk1=$pid; session "$p_lk1" "sess-lk1" "$lock_root" "lk-one"
spawn; p_lk2=$pid; session "$p_lk2" "sess-lk2" "$lock_root" "lk-two"
(cd "$lock_root" && env CLAUDE_PID="$p_lk1" CLAUDE_CODE_SESSION_ID="sess-lk1" "$scripts/claim.sh" >/dev/null)
lk_held="$work/lk-sqlite.held"
lk_release="$work/lk-sqlite.release"
rm -f "$lk_held" "$lk_release"
python3 -c '
import sqlite3, sys, time
db_path, held, release = sys.argv[1:4]
conn = sqlite3.connect(db_path, isolation_level=None, timeout=10)
conn.execute("BEGIN IMMEDIATE")
open(held, "w").close()
while not __import__("os").path.exists(release):
    time.sleep(0.05)
conn.execute("COMMIT")
conn.close()
' "$lock_db" "$lk_held" "$lk_release" &
blocker_pid=$!
sleepers="$sleepers $blocker_pid"
for _ in $(seq 1 100); do [ -e "$lk_held" ] && break; sleep 0.05; done
(
  cd "$lock_root" && exec env CLAUDE_PID="$p_lk1" CLAUDE_CODE_SESSION_ID="sess-lk1" \
    "$scripts/handoff.sh" upsert --id lock-race --kind work --title "Must wait" >/dev/null 2>&1
) &
wrapper_pid=$!
py_writer=""
for _ in $(seq 1 100); do
  py_writer=$(pgrep -P "$wrapper_pid" -f "handoff.py upsert" 2>/dev/null | head -n 1 || true)
  [ -n "$py_writer" ] && break
  sleep 0.05
done
# Wait a moment so handoff.py is blocked inside BEGIN IMMEDIATE.
sleep 0.3
kill -TERM "$wrapper_pid" 2>/dev/null || true
sleep 0.2
(
  cd "$lock_root" && env CLAUDE_PID="$p_lk2" CLAUDE_CODE_SESSION_ID="sess-lk2" \
    "$scripts/claim.sh" --take-over >/dev/null 2>&1
) &
takeover_pid=$!
sleep 0.6
takeover_blocked=0
if kill -0 "$takeover_pid" 2>/dev/null; then takeover_blocked=1; fi
py_alive=0
if [ -n "$py_writer" ] && kill -0 "$py_writer" 2>/dev/null; then py_alive=1; fi
holder_before_release=$(jq -r '.sessionId // empty' "$lock_claim" 2>/dev/null || true)
: > "$lk_release"
wait "$blocker_pid" 2>/dev/null || true
wait "$wrapper_pid" 2>/dev/null || true
for _ in $(seq 1 150); do
  if [ -n "$py_writer" ] && ! kill -0 "$py_writer" 2>/dev/null; then break; fi
  sleep 0.05
done
takeover_rc=0
wait "$takeover_pid" || takeover_rc=$?
holder_after_release=$(jq -r '.sessionId // empty' "$lock_claim" 2>/dev/null || true)
lock_item=$(python3 -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
row = c.execute("SELECT title FROM items WHERE id = ?", ("lock-race",)).fetchone()
c.close()
print(row[0] if row else "")
' "$lock_db")
check_lock_inherit() {
  [ "$py_alive" -eq 1 ] && [ "$takeover_blocked" -eq 1 ] && [ "$holder_before_release" = "sess-lk1" ] &&
    [ "$takeover_rc" -eq 0 ] && [ "$holder_after_release" = "sess-lk2" ] && [ "$lock_item" = "Must wait" ]
}
assert_ok "terminating handoff.sh wrapper leaves repo lock held until Python writer commits" check_lock_inherit

# 10. Tiny --max-bytes preserves mandatory notices intact (or errors when too small).
tiny_db="$work/tiny.db"
tiny_md="/example/legacy.md"
python3 -c '
import datetime, json, sqlite3, sys
db_path, md_path = sys.argv[1:3]
c = sqlite3.connect(db_path)
c.executescript("""
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE items (id TEXT PRIMARY KEY, kind TEXT NOT NULL, status TEXT NOT NULL, title TEXT NOT NULL,
  waiting_on TEXT, owner TEXT, parent_id TEXT, body TEXT NOT NULL DEFAULT "", expires_at TEXT,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL, closed_at TEXT);
CREATE TABLE events (seq INTEGER PRIMARY KEY AUTOINCREMENT, item_id TEXT, at TEXT NOT NULL,
  actor_claim_id TEXT, op TEXT NOT NULL, detail TEXT NOT NULL);
""")
now = "2026-01-02T03:04:05Z"
c.executemany("INSERT INTO meta (key, value) VALUES (?, ?)", [
    ("schema_version", "1"), ("role", "Anderton for /example"), ("updated_at", now),
])
c.execute("INSERT INTO items (id, kind, status, title, body, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
    ("act-1", "work", "open", "Active item", "details", now, now))
for i in range(4):
    st = "done" if i < 2 else "dropped"
    c.execute("INSERT INTO items (id, kind, status, title, body, created_at, updated_at, closed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        (f"cls-{i}", "work", st, f"Closed {i}", "", now, now, now))
c.commit(); c.close()
' "$tiny_db" "$tiny_md"

tiny80=$(python3 -B "$scripts/handoff.py" show --db="$tiny_db" --max-bytes 80)
tiny80_bytes=$(printf '%s' "$tiny80" | wc -c | tr -d ' ')
python3 -c 'import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute("INSERT INTO meta (key, value) VALUES (?, ?)", ("legacy_md_path", sys.argv[2])); c.commit(); c.close()' "$tiny_db" "$tiny_md"
tiny220=$(python3 -B "$scripts/handoff.py" show --db="$tiny_db" --max-bytes 220)
tiny220_bytes=$(printf '%s' "$tiny220" | wc -c | tr -d ' ')
set +e
python3 -B "$scripts/handoff.py" show --db="$tiny_db" --max-bytes 20 >/dev/null 2>&1
rc_tiny20=$?
set -e
check_tiny_notices() {
  [ "$tiny80_bytes" -le 80 ] &&
    printf '%s\n' "$tiny80" | grep -qF "Closed: 4 item(s) (2 done, 2 dropped). History: handoff.sh log" &&
    [ "$tiny220_bytes" -le 220 ] &&
    printf '%s\n' "$tiny220" | grep -qF "Legacy handoff file (read-only): $tiny_md." &&
    printf '%s\n' "$tiny220" | grep -qF "Closed: 4 item(s) (2 done, 2 dropped). History: handoff.sh log" &&
    [ "$rc_tiny20" -ne 0 ]
}
assert_ok "text show preserves mandatory notices intact under tiny --max-bytes and errors if too small" check_tiny_notices

if [ "$failures" -gt 0 ]; then
  echo "$failures handoff check(s) failed"
  exit 1
fi
echo "handoff: ok"
