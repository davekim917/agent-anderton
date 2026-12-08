#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # check runs its eval strings later, so they must not expand here
# The append-only event log (events-lib.sh), as session-lib.sh loads it. Runs under macOS's bash 3.2 and BSD userland as
# well as Linux: bash test/events.test.sh
set -euo pipefail

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-events.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
export CLAUDE_CONFIG_DIR="$work/claude"
unset CLAUDE_PID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID ANDERTON_AGY_SESSION ANTIGRAVITY_CONVERSATION_ID
# shellcheck source=SCRIPTDIR/../skills/anderton/scripts/session-lib.sh
. "$scripts/session-lib.sh"

failures=0
check() { # check <description> <command...>
  local what=$1
  shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what"; failures=$((failures + 1)); fi
}
lines() { if [ -e "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }
log="$work/notes/events.jsonl"

id=$(event_append "$log" note-seen '{"t":"abc"}')
check "an appended event is one line: its type, id and time, then its fields" eval \
  'jq -e --arg id "$id" "keys_unsorted == [\"type\", \"id\", \"at\", \"t\"] and .type == \"note-seen\" and .id == \$id and .t == \"abc\"
    and (.at | test(\"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\$\"))" "$log" > /dev/null'
check "  and its id is printed, 16 hex digits" eval '[ "${#id}" -eq 16 ] && case $id in *[!0-9a-f]*) false ;; esac'
check "  and the next event gets another id" [ "$(event_append "$log" note-seen '{"t":"def"}')" != "$id" ]

# What event_append refuses, it writes nothing of.
pad=$(printf '%400s' '' | tr ' ' x)
for bad in 'Note_Seen|{}' '|{}' '-seen|{}' 'seen-|{}' 'note-seen|[1]' 'note-seen|not json' 'note-seen|{"id":"x"}' \
  'note-seen|{"type":"x"}' "note-seen|{\"t\":\"$pad\"}"; do
  before=$(lines "$log")
  set +e; out=$(event_append "$log" "${bad%%|*}" "${bad#*|}" 2>&1); status=$?; set -e
  check "event_append refuses $(printf '%s' "$bad" | cut -c1-40)" eval '[ "$status" -eq 2 ] && [ -n "$out" ] && [ "$(lines "$log")" = "$before" ]'
done
check "  saying why a line is too long" eval 'case $out in *"over $event_max_bytes"*) true ;; *) false ;; esac'

# Writers that take no lock, appending at once, each event near the size limit: every line is one whole event.
writers=8 each=60 pad=$(printf '%300s' '' | tr ' ' y)
: > "$work/race.jsonl"
for w in $(seq 1 "$writers"); do
  (for n in $(seq 1 "$each"); do event_append "$work/race.jsonl" race "{\"w\":$w,\"n\":$n,\"pad\":\"$pad\"}" > /dev/null; done) &
done
wait
check "$writers writers appending at once leave one line per event" [ "$(grep -c . "$work/race.jsonl")" -eq $((writers * each)) ]
check "  each one whole" eval '[ "$(jq -cR "fromjson? | select(.type == \"race\" and (.pad | length) == 300)" "$work/race.jsonl" | wc -l | tr -d " ")" -eq $((writers * each)) ]'
check "  with every writer's events all there, in the order it wrote them" [ "$(event_query "$work/race.jsonl" '
    [events] | group_by(.w) | length == $w and all(.[]; map(.n) == [range(1; $each + 1)])' --argjson w "$writers" --argjson each "$each")" = true ]
check "  and no id twice" [ "$(jq -r .id "$work/race.jsonl" | sort -u | wc -l | tr -d ' ')" -eq $((writers * each)) ]

# A reader streams the log: one far bigger than a single argument may be (128 KiB on Linux, 1 MiB in all on macOS) reads
# whole.
jq -cn 'range(8000) | {type: "bulk", id: "0000000000000000", at: "2026-01-01T00:00:00Z", n: ., pad: ("z" * 180)}' > "$work/big.jsonl"
check "a log of $(($(wc -c < "$work/big.jsonl") / 1024)) KiB reads whole" \
  [ "$(event_query "$work/big.jsonl" 'reduce events as $e (0; . + 1)')" = 8000 ]

# A line that is not an event is skipped: torn, not JSON, not an object, or with no type.
{
  printf 'not json\n[1]\n{"no":"type"}\n"text"\n'
  printf '{"type":"note-seen","id":"1","at":"x","t":"ghi"}\n'
  printf '{"type":"note-se'
} >> "$log"
check "a reader skips every line that is not an event" \
  [ "$(event_query "$log" '[events | .t] | join(" ")')" = '"abc def ghi"' ]
printf '{"type":"cut-sh' >> "$work/torn.jsonl"
event_append "$work/torn.jsonl" note-seen '{"t":"after"}' > /dev/null
check "an event appended after a line cut short is read whole" [ "$(event_query "$work/torn.jsonl" '[events | .t] | join(" ")')" = '"after"' ]
check "a log that is not there yet has no events" [ "$(event_query "$work/none.jsonl" '[events] | length')" = 0 ]
chmod 000 "$log"
if [ ! -r "$log" ]; then
  set +e; event_query "$log" '[events] | length' > /dev/null 2>&1; status=$?; set -e
  check "a log that cannot be read fails rather than reading as empty" [ "$status" -ne 0 ]
fi
chmod 600 "$log"

# Blobs hold free text of any length, once per text, byte for byte.
text=$(printf 'A note  with\ntwo lines, and %s.' "$pad")
h1=$(event_blob_put "$log" "$text")
h2=$(event_blob_put "$log" "$text")
check "the same text stored twice is one blob" eval '[ "$h1" = "$h2" ] && [ "$(find "$(event_blobs "$log")" -type f | wc -l | tr -d " ")" -eq 1 ]'
check "  that reads back byte for byte" [ "$(event_blob_get "$log" "$h1")" = "$text" ]
check "another text is another blob" [ "$(event_blob_put "$log" "Other.")" != "$h1" ]
set +e; event_blob_get "$log" 0123456789abcdef0123456789abcdef > /dev/null; status=$?; set -e
check "a hash with no blob fails" [ "$status" -ne 0 ]

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
