#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # check runs its eval strings later, so they must not expand here
# You Should Know notes: waiting.sh lists them, note.sh records what was done with each, and the watch wakes the one
# Anderton each goes to. Drives the scripts against a throwaway Claude Code home, as the user's sessions would. Runs under
# macOS's bash 3.2 and BSD userland as well as Linux: bash test/notes.test.sh
set -euo pipefail

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-notes.XXXXXX")
work=$(cd "$work" && pwd -P)
sleepers=""
cleanup() {
  for p in $sleepers; do kill "$p" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT

export CLAUDE_CONFIG_DIR="$work/claude" ANDERTON_HANDOFF_DIR="$work/handoff" ANDERTON_WATCH_TICK=0.05 ANDERTON_NOTE_LIVENESS=1
unset CLAUDE_PID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID HERDR_ENV HERDR_WORKSPACE_ID HERDR_PANE_ID HERDR_TAB_ID HERDR_SOCKET_PATH TMUX \
  ANTIGRAVITY_CONVERSATION_ID ANDERTON_AGY_SESSION ANDERTON_AGY_SANDBOXED ANDERTON_EVENT_COMMAND ANDERTON_NOTE_GRACE ANDERTON_NOTE_RETRY
export ANDERTON_CODEX_ACCOUNTS="$work/no-codex-accounts"
mkdir -p "$work/bin" "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/projects/p" "$CLAUDE_CONFIG_DIR/anderton/workers" \
  "$CLAUDE_CONFIG_DIR/plugins/store"
# A claude CLI that lists no background sessions, so nothing reaches this machine's real ones.
printf '#!/usr/bin/env bash\n[ "$1" = agents ] && echo "[]"\nexit 0\n' > "$work/bin/claude"
# A herdr whose every answer takes $FAKE_HERDR_DELAY seconds, then reports the pane closed: a slow liveness check.
printf '#!/usr/bin/env bash\necho "$*" >> "%s/herdr.calls"\nsleep "${FAKE_HERDR_DELAY:-0}"\necho %s >&2\nexit 1\n' "$work" "'{\"error\":{\"code\":\"pane_not_found\"}}'" > "$work/bin/herdr"
chmod +x "$work/bin/claude" "$work/bin/herdr"
real_jq=$(command -v jq)
# A jq that, while $work/stall exists, holds any call whose program contains $STALL_AT before running it.
cat > "$work/bin/stall-jq" <<EOF
#!/usr/bin/env bash
case "\$*" in *"\${STALL_AT:-}"*) if [ -n "\${STALL_AT:-}" ]; then : > "$work/stalled"; while [ -e "$work/stall" ]; do sleep 0.05; done; fi ;; esac
exec "$real_jq" "\$@"
EOF
chmod +x "$work/bin/stall-jq"
mkdir -p "$work/stallbin" && ln -s "$work/bin/stall-jq" "$work/stallbin/jq"
export PATH="$work/bin:$PATH"

# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
. "$scripts/session-lib.sh"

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
spawn() { # sets $pid to a process that stays alive until cleanup
  sleep 3600 >/dev/null 2>&1 &
  pid=$!
  sleepers="$sleepers $pid"
}
now_ms() { echo "$(date +%s)000"; }
session() { # session <pid> <id> <cwd> <name>
  printf '{"pid":%s,"startedAt":%s,"sessionId":"%s","cwd":"%s","name":"%s","kind":"interactive"}\n' \
    "$1" "$(now_ms)" "$2" "$3" "$4" > "$CLAUDE_CONFIG_DIR/sessions/$1.json"
  printf '{"type":"user","sessionId":"%s","timestamp":"%s","message":{"role":"user","content":"start"}}\n' "$2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "$CLAUDE_CONFIG_DIR/projects/p/$2.jsonl"
}
registry() { # registry <pid> <status> [waitingFor]
  local f="$CLAUDE_CONFIG_DIR/sessions/$1.json"
  jq -c --arg status "$2" --arg why "${3:-}" --argjson at "$(now_ms)" \
    '.status = $status | .statusUpdatedAt = $at | if $why != "" then .waitingFor = $why else . end' "$f" > "$f.tmp"
  mv "$f.tmp" "$f"
}
asking() { # asking <session id>: its turn ended on a question to the user
  printf '{"type":"assistant","sessionId":"%s","timestamp":"%s","message":{"content":[{"type":"tool_use","id":"t2","name":"AskUserQuestion","input":{"questions":[{"question":"Ship it?","options":[{"label":"Yes"},{"label":"No"}]}]}}]}}\n' \
    "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$CLAUDE_CONFIG_DIR/projects/p/$1.jsonl"
}
queued() { # queued <session id> <text>: Claude Code queued that text for the session
  jq -nc --arg sid "$1" --arg text "$2" '{type: "queue-operation", operation: "enqueue", sessionId: $sid, content: $text}' \
    >> "$CLAUDE_CONFIG_DIR/projects/p/$1.jsonl"
}
received() { # received <session id> <note id>: the watch's wake for that note reached the session, as asyncRewake queues it
  queued "$1" "<task-notification>
<summary>Stop hook feedback</summary>
</task-notification>
<system-reminder>
Stop hook blocking error from command \"Stop\": Anderton watch: a new You Should Know note is yours to triage. Nothing has been answered or approved.
=== You Should Know note $2
Run waiting.sh to read it, resolve or route it this turn, and record what you did with note.sh.
</system-reminder>"
}
claim() { # claim <pid> <session id> <dir> [claim.sh args...]
  local p=$1 id=$2 d=$3
  shift 3
  (cd "$d" && env CLAUDE_PID="$p" CLAUDE_CODE_SESSION_ID="$id" "$scripts/claim.sh" "$@" > /dev/null)
}
repo() { mkdir -p "$1" && git -C "$1" init -q && (cd "$1" && pwd -P); }

store="$CLAUDE_CONFIG_DIR/plugins/store"
ysk="$store/cc-plugin-you-should-know_builtin-abc123.json"
notes="$CLAUDE_CONFIG_DIR/anderton/notes"
store_set() { jq -c "$@" "$ysk" > "$ysk.tmp" && mv "$ysk.tmp" "$ysk"; }
shown_at() { echo "$((($(date +%s) - ${1:-0}) * 1000))"; } # shown_at [seconds ago]: a view's shownAt
waiting_as() { # waiting_as <pid> <dir> [args...]: sets $out
  local p=$1 d=$2
  shift 2
  out=$(cd "$d" && env CLAUDE_PID="$p" "$scripts/waiting.sh" "$@")
}
note_id() { # note_id <note text>: the id waiting.sh printed under that note in $out
  awk -v line="- $1" 'found { sub(/^  note /, ""); sub(/,.*/, ""); print; exit } $0 == line { found = 1 }' <<EOF
$out
EOF
}
note() { # note <pid> <dir> <note.sh args...>: sets $out and $status
  local p=$1 d=$2
  shift 2
  set +e; out=$(cd "$d" && env CLAUDE_PID="$p" "$scripts/note.sh" "$@" 2>&1); status=$?; set -e
}
watch_start() { # watch_start <session id> <dir> <output file> [env...]: the holder's Stop hook, in the background; sets $watch_pid
  local sid=$1 d=$2 o=$3
  shift 3
  printf '{"session_id":"%s","cwd":"%s","hook_event_name":"Stop","transcript_path":"%s"}' "$sid" "$d" "$CLAUDE_CONFIG_DIR/projects/p/$sid.jsonl" |
    env "$@" "$scripts/watch.sh" > "$o" 2>&1 &
  watch_pid=$!
  sleepers="$sleepers $watch_pid"
}
watch_end() { # watch_end <seconds>: waits that long at most for $watch_pid, then stops it; sets $status (2: it woke the holder)
  local n=0
  while kill -0 "$watch_pid" 2>/dev/null && [ "$n" -lt "$(($1 * 10))" ]; do sleep 0.1; n=$((n + 1)); done
  kill "$watch_pid" 2>/dev/null || true
  set +e; wait "$watch_pid" 2>/dev/null; status=$?; set -e
}
watch_for() { # watch_for <session id> <dir> <seconds> [env...]: runs the watch until it exits or the time is up; sets $out, $status
  local sid=$1 d=$2 s=$3
  shift 3
  watch_start "$sid" "$d" "$work/watch.out" "$@"
  watch_end "$s"
  out=$(cat "$work/watch.out")
}
woke_for() { [ "$status" -eq 2 ] && contains "=== You Should Know note $1"; } # woke_for <note id>: the last watch woke its holder for it
logged() { jq -c "select(.type == \"$1\")" "$notes/events.jsonl" 2>/dev/null | grep -c . || true; } # logged <type>: events of that type
delivered_to() { # delivered_to <session id>: note-delivered events recorded for the role that session holds
  local f
  f=$(grep -lF "\"$1\"" "$CLAUDE_CONFIG_DIR/anderton/"*.json 2>/dev/null | head -n 1)
  jq -c --arg r "$(basename "$f" .json)" 'select(.type == "note-delivered" and .role == $r)' "$notes/events.jsonl" 2>/dev/null | grep -c . || true
}

# Two repositories, each with a repository Anderton; in alpha, project lead's Anderton and its worker, and a tab no one
# started.
alpha=$(repo "$work/alpha") beta=$(repo "$work/beta")
mkdir -p "$alpha/wt-worker"
spawn; p_ha=$pid; session "$p_ha" ha-1 "$alpha" alpha-holder; claim "$p_ha" ha-1 "$alpha"
spawn; p_hb=$pid; session "$p_hb" hb-1 "$beta" beta-holder; claim "$p_hb" hb-1 "$beta"
spawn; p_lead=$pid; session "$p_lead" ld-1 "$alpha" lead-holder; claim "$p_lead" ld-1 "$alpha" --project lead
jq -nc --arg d "$alpha/wt-worker" --arg r "$alpha" \
  '{name: "lead-worker", dir: $d, root: $r, spawnerScope: "lead", worktree: true, claudeSession: {id: "lw-1"}}' \
  > "$CLAUDE_CONFIG_DIR/anderton/workers/lead-worker.json"
spawn; p_lw=$pid; session "$p_lw" lw-1 "$alpha/wt-worker" lead-worker
spawn; p_tab=$pid; session "$p_tab" tb-1 "$alpha" alpha-tab
key_ha=$(basename "$(holder_path "$alpha")" .json) key_hb=$(basename "$(holder_path "$beta")" .json)
# The repository Anderton a note whose source is unknown goes to: the live one with the lowest key.
if [ "$key_ha" \< "$key_hb" ]; then first=alpha; else first=beta; fi
fallback_pid() { if [ "$first" = alpha ]; then echo "$p_ha"; else echo "$p_hb"; fi; }
fallback_sid() { if [ "$first" = alpha ]; then echo ha-1; else echo hb-1; fi; }
fallback_dir() { if [ "$first" = alpha ]; then echo "$alpha"; else echo "$beta"; fi; }
other_sid() { if [ "$first" = alpha ]; then echo hb-1; else echo ha-1; fi; }
other_dir() { if [ "$first" = alpha ]; then echo "$beta"; else echo "$alpha"; fi; }
fresh() { rm -rf "$notes" "$ysk"; } # each scenario starts from no notes

# --- What waiting.sh lists, and for whom ---
jq -nc --argjson at "$(shown_at 10800)" '{seen: ["A note from a worker.", "A note from a tab.", "A note from nowhere.", "Old note."],
  known: ["Old note."],
  sessions: [{id: "lw-1", view: {kind: "offer", line: "A note from a worker.", shownAt: $at}},
             {id: "tb-1", view: {kind: "offer", line: "A note  from\na tab.", shownAt: $at}}, {id: "gone-1"}]}' > "$ysk"
waiting_as "$p_lead" "$alpha"
check "a project Anderton lists its worker's note" contains "- A note from a worker."
check "  with its source session, worker and repository" contains "from session lead-worker, worker lead-worker, in $alpha"
check "  its age" contains "shown 3h ago"
check "  and whose it is" contains "for project lead's Anderton (lead-holder)"
check "  but not a tab's note, which is the repository's" eval '! contains "A note from a tab."'
worker_note=$(note_id "A note from a worker.")
waiting_as "$p_ha" "$alpha"
check "the repository's Anderton does not list its project Anderton's worker's note" eval '! contains "A note from a worker."'
check "  but lists a tab's note, matched to its view across spacing" contains "from session alpha-tab, a tab no Anderton started, in $alpha"
check "  and the note whose source is unknown" eval 'contains "- A note from nowhere." && contains "source unknown"'
check "  and not one already dismissed" eval '! contains "Old note."'
tab_note=$(note_id "A note from a tab.")
nowhere_note=$(note_id "A note from nowhere.")
waiting_as "$p_hb" "$beta"
check "another repository's Anderton also lists a note whose source is unknown" contains "- A note from nowhere."
check "  and not another repository's tab's note" eval '! contains "A note from a tab."'
waiting_as "$p_ha" "$alpha" --blocked
check "--blocked leaves the notes out" eval '! contains "You Should Know"'
log_size() { if [ -f "$notes/events.jsonl" ]; then wc -c < "$notes/events.jsonl" | tr -d ' '; else echo none; fi; }
size=$(log_size)
waiting_as "$p_ha" "$alpha"
waiting_as "$p_lead" "$alpha"
check "reading the notes again with the store unchanged records nothing" eval '[ "$size" != none ] && [ "$(log_size)" = "$size" ]'
check "every event is one line of at most 400 bytes" eval '[ -s "$notes/events.jsonl" ] && [ "$(awk "length(\$0) >= 400" "$notes/events.jsonl" | wc -l | tr -d " ")" -eq 0 ]'

# The store keeps a note's session only while that session shows it; the log keeps it after.
store_set '.sessions = [{id: "lw-1"}, {id: "tb-1"}]'
waiting_as "$p_lead" "$alpha"
check "a worker's note keeps its source after its session stops showing it" contains "from session lead-worker, worker lead-worker"
# A rewrite that only changes spacing is the same note.
store_set '.seen = [.seen[] | if . == "A note from a worker." then "A note  from a\nworker." else . end]'
waiting_as "$p_lead" "$alpha"
check "a note rewritten only in spacing keeps its id" [ "$(note_id "A note from a worker.")" = "$worker_note" ]
store_sum=$(cksum < "$ysk")

# note.sh records what was done with a note, and the note leaves every list. The store is never written.
note "$p_ha" "$alpha" "$tab_note" routed "The tab owns it."
check "note.sh refuses routed without --to" [ "$status" -eq 2 ]
note "$p_ha" "$alpha" "$tab_note" handled ""
check "  and a disposition with no reason" [ "$status" -eq 2 ]
note "$p_ha" "$alpha" "$tab_note" closed "Done."
check "  and a disposition it does not know" [ "$status" -eq 2 ]
note "$p_ha" "$alpha" 0000000000ff handled "Done."
check "  and an id no note has" [ "$status" -eq 1 ]
note "$p_ha" "$alpha" "$tab_note" routed --to alpha-tab "Its tab is working on it."
check "note.sh records a routed note" eval '[ "$status" -eq 0 ] && contains "Recorded note $tab_note as routed to alpha-tab"'
note "$p_hb" "$beta" "$(printf '%s' "$nowhere_note" | cut -c1-6)" obsolete "No longer true."
check "  and a short id is enough" eval '[ "$status" -eq 0 ] && contains "Recorded note $nowhere_note as obsolete"'
waiting_as "$p_ha" "$alpha"
check "a note with a disposition no longer lists" eval '! contains "A note from a tab."'
check "  nor one another Anderton recorded" eval '! contains "A note from nowhere."'
waiting_as "$p_hb" "$beta"
check "  for any Anderton" eval '! contains "A note from nowhere."'
check "recording leaves the You Should Know store as it was" [ "$(cksum < "$ysk")" = "$store_sum" ]
# A store that cannot be read, or is gone, changes nothing.
cp "$ysk" "$work/ysk.bak"
printf 'not json' > "$ysk"
waiting_as "$p_lead" "$alpha"
check "an open note stays listed while the store cannot be read" contains "- A note from a worker."
waiting_as "$p_ha" "$alpha"
check "  and a recorded one stays hidden" eval '! contains "A note from a tab."'
rm -f "$ysk"
waiting_as "$p_lead" "$alpha"
check "  as they do once the store is gone" contains "- A note from a worker."
mv "$work/ysk.bak" "$ysk"
# A note dismissed in the tab that showed it leaves the list.
store_set '.known += ["A note  from a\nworker."]'
waiting_as "$p_lead" "$alpha"
check "a dismissed note no longer lists" eval '! contains "A note from a worker."'
# A note dropped from the store without a disposition stays listed until it gets one.
store_set '.seen += ["A note dropped unanswered."]'
waiting_as "$p_ha" "$alpha"
dropped=$(note_id "A note dropped unanswered.")
store_set '.seen -= ["A note dropped unanswered."]'
waiting_as "$p_ha" "$alpha"
check "a note dropped from the store without being dismissed stays listed" contains "since dropped from the You Should Know store"
note "$p_ha" "$alpha" "$dropped" obsolete "Gone from the store."
waiting_as "$p_ha" "$alpha"
check "  until it is recorded" eval '! contains "A note dropped unanswered."'

# --- The review findings at 1c22248, one scenario each: each fails there and passes here ---

# b1: a lock's takeover could delete a live writer's lock, and a killed write could land over a later one. There is no lock
# now. A note.sh stopped partway holds nothing: another records at once, and both dispositions stand.
fresh
jq -nc '{seen: ["A note two Andertons answer at once."], known: []}' > "$ysk"
waiting_as "$p_ha" "$alpha"
race_note=$(note_id "A note two Andertons answer at once.")
: > "$work/stall"
rm -f "$work/stalled"
(cd "$alpha" && env PATH="$work/stallbin:$PATH" STALL_AT='startswith($p)' CLAUDE_PID="$p_ha" "$scripts/note.sh" "$race_note" handled "First answer.") \
  > "$work/note1.out" 2>&1 &
n1=$!
for _ in $(seq 1 100); do if [ -e "$work/stalled" ]; then break; fi; sleep 0.1; done
check "(b1) the first note.sh is stopped partway" [ -e "$work/stalled" ]
started=$(date +%s)
note "$p_hb" "$beta" "$race_note" handled "Second answer."
check "b1: a disposition records at once while another note.sh is stopped partway" eval '[ "$status" -eq 0 ] && [ "$(($(date +%s) - started))" -lt 4 ]'
rm -f "$work/stall"
set +e; wait "$n1"; s1=$?; set -e
check "  the stopped one records too once it goes on" [ "$s1" -eq 0 ]
check "  saying the other came first" grep -qF "earlier disposition, handled by the repository's Anderton (beta-holder)" "$work/note1.out"

# b2: note work delayed blocker alerts: the watch's --blocked read liveness for notes, which can wait on herdr or Codex.
# Here a note's Anderton runs on agy, whose herdr takes 20 seconds to answer, while a worker blocks on a prompt.
fresh
gamma=$(repo "$work/gamma")
jq -nc --arg r "$gamma" --arg s "$work/herdr.sock" '{provider: "agy", root: $r, dir: $r, scope: null, socket: $s, pane: "w1:p1", sessionId: "agy-gamma"}' \
  > "$(holder_path "$gamma")"
spawn; p_gt=$pid; session "$p_gt" gt-1 "$gamma" gamma-tab
jq -nc --argjson at "$(shown_at 5)" '{seen: ["A note for an Anderton on agy."], known: [], sessions: [{id: "gt-1", view: {kind: "offer", line: "A note for an Anderton on agy.", shownAt: $at}}]}' > "$ysk"
export FAKE_HERDR_DELAY=20
rm -f "$work/herdr.calls"
watch_start ld-1 "$alpha" "$work/watch.out"
for _ in $(seq 1 150); do if [ -s "$work/herdr.calls" ] || ! kill -0 "$watch_pid" 2>/dev/null; then break; fi; sleep 0.1; done
check "(b2) a note's liveness check is waiting on herdr" [ -s "$work/herdr.calls" ]
asking lw-1
registry "$p_lw" waiting "permission prompt"
started=$(date +%s)
watch_end 12
out=$(cat "$work/watch.out")
check "b2: a worker blocking then wakes its Anderton at once" \
  eval '[ "$status" -eq 2 ] && contains "=== lead-worker (worker)" && [ "$(($(date +%s) - started))" -lt 8 ]'
unset FAKE_HERDR_DELAY
registry "$p_lw" idle
rm -f "$(holder_path "$gamma")"

# b3: a Claude watch recorded a note delivered before it exited 2, so a watch killed in between lost the wake. Now a wake
# is delivered only once the holder's transcript shows it. Here the watch is killed after recording the wake, before it
# could hand it over.
fresh
jq -nc --argjson at "$(shown_at 5)" '{seen: ["A note the lead must hear."], known: [], sessions: [{id: "lw-1", view: {kind: "offer", line: "A note the lead must hear.", shownAt: $at}}]}' > "$ysk"
waiting_as "$p_lead" "$alpha"
lead_note=$(note_id "A note the lead must hear.")
: > "$work/stall"
rm -f "$work/stalled"
watch_start ld-1 "$alpha" "$work/killed.out" PATH="$work/stallbin:$PATH" STALL_AT='split(" ")) as $w'
for _ in $(seq 1 100); do if [ -e "$work/stalled" ] || ! kill -0 "$watch_pid" 2>/dev/null; then break; fi; sleep 0.1; done
kill -9 "$watch_pid" 2>/dev/null || true
set +e; wait "$watch_pid" 2>/dev/null; set -e
rm -f "$work/stall"
check "(b3) the watch was killed after recording the wake, which no one received" \
  eval '[ -e "$work/stalled" ] && [ "$(logged note-woken)" -eq 1 ] && [ "$(logged note-delivered)" -eq 0 ] && ! grep -qF "You Should Know note" "$work/killed.out"'
sleep 1.2
watch_for ld-1 "$alpha" 20 ANDERTON_NOTE_RETRY=1
check "b3: a wake its watch was killed before handing over is sent again" woke_for "$lead_note"
watch_for ld-1 "$alpha" 5
check "  not again while it may still be on its way" eval '! woke_for "$lead_note"'
queued ld-1 "<cross-session-message from=\"x\">Quoting a wake: === You Should Know note $lead_note
=== You Should Know note $lead_note</cross-session-message> Stop hook"
sleep 1.2
watch_for ld-1 "$alpha" 20 ANDERTON_NOTE_RETRY=1
check "  a message quoting the wake is no receipt: it is sent again" woke_for "$lead_note"
received ld-1 "$lead_note"
sleep 1.2
watch_start ld-1 "$alpha" "$work/watch.out" ANDERTON_NOTE_RETRY=1
for _ in $(seq 1 100); do if [ "$(logged note-delivered)" -ge 1 ] || ! kill -0 "$watch_pid" 2>/dev/null; then break; fi; sleep 0.1; done
watch_end 1
out=$(cat "$work/watch.out")
check "  and never once the holder's transcript shows it, which records it delivered" eval '! woke_for "$lead_note" && [ "$(logged note-delivered)" -ge 1 ]'

# b4 (and a1): a note woken for a fallback Anderton, then attributed, was hidden from it and never woke its owner. Now no
# fallback is woken during the grace period, and the first wake fixes the note's owner: one Anderton is woken per note.
fresh
jq -nc '{seen: ["A note whose source comes within the grace period."], known: [], sessions: []}' > "$ysk"
waiting_as "$p_ha" "$alpha"
soon=$(note_id "A note whose source comes within the grace period.")
watch_for "$(fallback_sid)" "$(fallback_dir)" 5
check "b4: a note with no source wakes no fallback Anderton during the grace period" eval '! woke_for "$soon"'
store_set --argjson at "$(shown_at 2)" '.sessions = [{id: "lw-1", view: {kind: "offer", line: "A note whose source comes within the grace period.", shownAt: $at}}]'
watch_for ld-1 "$alpha" 20
check "  one whose source comes within it wakes the Anderton the source names" woke_for "$soon"
watch_for "$(fallback_sid)" "$(fallback_dir)" 5 ANDERTON_NOTE_GRACE=0
check "  and no other, even after the grace period" eval '! woke_for "$soon"'
watch_for "$(other_sid)" "$(other_dir)" 5 ANDERTON_NOTE_GRACE=0
check "  on either repository" eval '! woke_for "$soon"'
fresh
jq -nc '{seen: ["A note whose source comes after the grace period."], known: [], sessions: []}' > "$ysk"
waiting_as "$p_ha" "$alpha"
late=$(note_id "A note whose source comes after the grace period.")
watch_start "$(fallback_sid)" "$(fallback_dir)" "$work/race1.out" ANDERTON_NOTE_GRACE=0
w1=$watch_pid
watch_start "$(other_sid)" "$(other_dir)" "$work/race2.out" ANDERTON_NOTE_GRACE=0
w2=$watch_pid
watch_pid=$w1
watch_end 6
watch_pid=$w2
watch_end 1
check "  one with no source after the grace period wakes exactly one Anderton" \
  [ "$(cat "$work/race1.out" "$work/race2.out" | grep -cF "=== You Should Know note $late")" -eq 1 ]
check "  the one that has it" grep -qF "=== You Should Know note $late" "$work/race1.out"
store_set --argjson at "$(shown_at 2)" '.sessions = [{id: "lw-1", view: {kind: "offer", line: "A note whose source comes after the grace period.", shownAt: $at}}]'
waiting_as "$p_lead" "$alpha"
watch_for ld-1 "$alpha" 5 ANDERTON_NOTE_GRACE=0
check "  and a source found after it wakes no second Anderton" eval '[ "$(logged note-attributed)" -ge 1 ] && ! woke_for "$late"'
waiting_as "$(fallback_pid)" "$(fallback_dir)"
check "  while the note stays listed for the one woken" contains "- A note whose source comes after the grace period."

# b5: once a note's owner went offline, the fallback that took it over was woken again on every watch; and a role whose
# claim file was removed read as live, so no one took its notes over. A repository Anderton in delta goes offline.
fresh
delta=$(repo "$work/delta")
spawn; p_hd=$pid; session "$p_hd" hd-1 "$delta" delta-holder; claim "$p_hd" hd-1 "$delta"
spawn; p_dt=$pid; session "$p_dt" dt-1 "$delta" delta-tab
jq -nc --argjson at "$(shown_at 5)" '{seen: ["A note for delta."], known: [], sessions: [{id: "dt-1", view: {kind: "offer", line: "A note for delta.", shownAt: $at}}]}' > "$ysk"
waiting_as "$p_hd" "$delta"
delta_note=$(note_id "A note for delta.")
watch_for hd-1 "$delta" 20
check "(b5) its Anderton is woken for a note from its repository" woke_for "$delta_note"
received hd-1 "$delta_note"
kill "$p_hd"
sleep 1.2
waiting_as "$(fallback_pid)" "$(fallback_dir)"
check "once that Anderton is offline, every live repository Anderton lists its note, marked owner offline" \
  contains "owner offline: the repository's Anderton (delta-holder)"
watch_for "$(fallback_sid)" "$(fallback_dir)" 20
check "b5: and one of them takes it over and is woken" woke_for "$delta_note"
received "$(fallback_sid)" "$delta_note"
sleep 1.2
watch_for "$(fallback_sid)" "$(fallback_dir)" 5 ANDERTON_NOTE_RETRY=1
check "  once: its transcript shows the wake, which is recorded delivered" eval '! woke_for "$delta_note" && [ "$(delivered_to "$(fallback_sid)")" -ge 1 ]'
waiting_as "$(fallback_pid)" "$(fallback_dir)"
check "  and lists it as its own" contains "for the repository's Anderton ($first-holder)"
fresh
jq -nc --argjson at "$(shown_at 5)" '{seen: ["A note for a role that is released."], known: [], sessions: [{id: "lw-1", view: {kind: "offer", line: "A note for a role that is released.", shownAt: $at}}]}' > "$ysk"
waiting_as "$p_lead" "$alpha"
released_note=$(note_id "A note for a role that is released.")
watch_for ld-1 "$alpha" 20
check "(b5) project lead's Anderton is woken for its worker's note" woke_for "$released_note"
received ld-1 "$released_note"
mv "$(holder_path "$alpha" lead)" "$work/lead-claim.json"
sleep 1.2
watch_for ha-1 "$alpha" 20
check "b5: a note whose Anderton's claim file is gone goes to its repository's Anderton" woke_for "$released_note"
mv "$work/lead-claim.json" "$(holder_path "$alpha" lead)"

# b6: a note recorded while it was out of the store, then seen again, kept its old disposition and never listed again.
fresh
jq -nc '{seen: ["A note that comes back."], known: []}' > "$ysk"
waiting_as "$p_ha" "$alpha"
back=$(note_id "A note that comes back.")
store_set '.seen -= ["A note that comes back."]'
waiting_as "$p_ha" "$alpha"
note "$p_ha" "$alpha" "$back" handled "Answered."
check "(b6) the disposition is recorded while the note is out of the store" [ "$status" -eq 0 ]
store_set '.seen += ["A note that comes back."]'
waiting_as "$p_ha" "$alpha"
check "b6: a note recorded while out of the store, then seen again, is listed again" contains "- A note that comes back."
check "  as a new note" eval '[ -n "$(note_id "A note that comes back.")" ] && [ "$(note_id "A note that comes back.")" != "$back" ]'

# b7: the whole ledger went to jq as one argument, so past Linux's 128 KiB limit no new note was taken in. Seven stores of
# 50 long notes each go by, every note left open.
fresh
long=$(printf '%450s' '' | tr ' ' w)
for batch in 1 2 3 4 5 6 7; do
  jq -nc --arg b "$batch" --arg long "$long" '{seen: [range(50) | "Note \(.) of batch \($b), \($long)."], known: []}' > "$ysk"
  waiting_as "$p_lead" "$alpha"
done
jq -nc '{seen: ["A note after many."], known: []}' > "$ysk"
waiting_as "$p_ha" "$alpha"
check "b7: a new note is taken in and listed after 350 open notes of 450 characters" contains "- A note after many."
check "  with the first of them still listed" contains "- Note 0 of batch 1, "
watch_for "$(fallback_sid)" "$(fallback_dir)" 20 ANDERTON_NOTE_GRACE=0
check "  and a watch is woken for ten of them at a time" eval 'woke_for "" && [ "$(grep -c "^=== You Should Know note " "$work/watch.out")" -eq 10 ]'

# --- The log as two writers can leave it, read the same way by every reader ---
fixture() { # fixture <event JSON lines...>: a notes log of just these events, with no liveness read
  printf '%s\n' "$@" > "$work/fixture.jsonl"
}
fold_fixture() { # fold_fixture <jq filter over the fold>
  (notes_log="$work/fixture.jsonl" notes_claims=/dev/null && notes_query "" false "notes_fold | $1" -r)
}
seen='{"type":"note-seen","id":"n1","at":"2026-01-01T00:00:00Z","t":"x"}'
woken() { printf '{"type":"note-woken","id":"w%s","at":"2026-01-01T00:00:01Z","o":"n1","role":"%s"%s}' "$1" "$2" "${3:+,\"over\":\"$3\"}"; }
fixture "$seen" "$(woken 1 ra)" "$(woken 2 rb)"
check "two watches recording a wake at once: the one first in the log owns the note" [ "$(fold_fixture '.o.n1.owner' 2>/dev/null)" = ra ]
fixture "$seen" "$(woken 1 ra)" "$(woken 2 rb ra)" "$(woken 3 rc ra)"
check "  two taking it over at once: the first to name the owner" [ "$(fold_fixture '.o.n1.owner' 2>/dev/null)" = rb ]
fixture "$seen" "$(woken 1 ra)" "$(woken 2 rc rb)"
check "  and one naming a role that does not own it changes nothing" [ "$(fold_fixture '.o.n1.owner' 2>/dev/null)" = ra ]
fixture "$seen" '{"type":"note-seen","id":"n2","at":"2026-01-01T00:00:02Z","t":"x"}'
check "two scans recording one text as seen: one note" [ "$(fold_fixture '.o | keys | join(" ")' 2>/dev/null)" = n1 ]
fixture "$seen" '{"type":"note-departed","id":"d1","at":"2026-01-01T00:00:02Z","t":"x"}' '{"type":"note-seen","id":"n2","at":"2026-01-01T00:00:03Z","t":"x"}'
check "a scan recording an open note's text as gone, then another as seen: still the same note" [ "$(fold_fixture '.o | keys | join(" ")' 2>/dev/null)" = n1 ]
fixture "$seen" '{"type":"note-departed","id":"d1","at":"2026-01-01T00:00:02Z","t":"x","o":"n1"}' '{"type":"note-disposition","id":"p1","at":"2026-01-01T00:00:03Z","o":"n1","d":"h"}' \
  '{"type":"note-seen","id":"n2","at":"2026-01-01T00:00:04Z","t":"x","prev":"n1"}'
check "  but once it was recorded while gone, a new one" [ "$(fold_fixture '.o | keys | join(" ")' 2>/dev/null)" = n2 ]
gone='{"type":"note-departed","id":"d1","at":"2026-01-01T00:00:02Z","t":"x","o":"n1"}'
handled='{"type":"note-disposition","id":"p1","at":"2026-01-01T00:00:03Z","o":"n1","d":"h"}'
fixture "$seen" "$handled" "$gone" '{"type":"note-seen","id":"n2","at":"2026-01-01T00:00:04Z","t":"x","prev":null}'
check "a scan's note-seen read before the note ended starts no new note" [ "$(fold_fixture '.o | keys | join(" ")' 2>/dev/null)" = "" ]
fixture "$seen" "$handled" "$gone" '{"type":"note-seen","id":"n2","at":"2026-01-01T00:00:04Z","t":"x","prev":"n1"}' \
  '{"type":"note-departed","id":"d2","at":"2026-01-01T00:00:05Z","t":"x","o":"n1"}'
check "  and one's note-departed read before it returned ends nothing" [ "$(fold_fixture '.o.n2.in' 2>/dev/null)" = true ]
fixture "$seen" '{"type":"note-seen","id":"n2","at":"2026-01-01T00:00:01Z","t":"x","prev":null}' \
  '{"type":"note-attributed","id":"s1","at":"2026-01-01T00:00:02Z","o":"n2","s":"src","rk":"rk1","ans":"lead","role":null}'
check "a source two scans recorded under the second's id belongs to the note" [ "$(fold_fixture '.o.n1.src.ans' 2>/dev/null)" = lead ]
fixture "$seen" '{"type":"note-seen","t":"y","at":"2026-01-01T00:00:01Z"}' '{"type":"note-departed","id":"z","at":"2026-01-01T00:00:02Z","t":"x","o":5}' \
  '{"type":"note-seen","id":"bad"}' '{"type":"note-woken","id":"w9","o":"n1"}' '{"type":"note-disposition","id":"p9"}' "$(woken 1 ra)"
check "events missing their fields are skipped, not fatal" eval '[ "$(fold_fixture '"'"'"\(.o.n1.owner) \(.o.n1.in) \(.o | length)"'"'"' 2>/dev/null)" = "ra true 1" ]'
fixture "$seen" "$handled" "$gone" '{"type":"note-seen","id":"n2","at":"2026-01-01T00:00:04Z","t":"x","prev":"n1"}' \
  '{"type":"note-seen","id":"n3","at":"2026-01-01T00:00:05Z","t":"x","prev":null}' \
  '{"type":"note-attributed","id":"s3","at":"2026-01-01T00:00:06Z","o":"n3","s":"old","rk":"rk1","ans":null,"role":null}'
check "a delayed scan's note-seen and source land on no later note" [ "$(fold_fixture '.o.n2.src' 2>/dev/null)" = null ]

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
