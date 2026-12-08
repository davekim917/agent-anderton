#!/usr/bin/env bash
# note.sh <id> handled|routed|operator|obsolete [--to <whom>] '<reason>': records what was done with a You Should Know
# note that waiting.sh listed, as a note-disposition in this plugin's notes log ($notes_log, an append-only log that
# takes no lock). The note then leaves every Anderton's list. The You Should Know store is that plugin's private format
# and is never written. The id may be shortened to any prefix that names one note.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

usage() {
  echo "usage: note.sh <id> handled|routed|operator|obsolete [--to <whom>] '<reason>'" >&2
  echo "  handled: resolved; routed --to <whom>: passed to the session or Anderton that owns it;" >&2
  echo "  operator: brought to the operator for a decision; obsolete: no longer true or no longer matters." >&2
  exit 2
}
[ "$#" -ge 3 ] || usage
id=$1 kind=$2
shift 2
to=""
if [ "$1" = --to ]; then
  [ "$#" -ge 3 ] || usage
  to=$2
  shift 2
fi
reason=$(printf '%s' "$*" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')
case $kind in
  handled | operator | obsolete) [ -z "$to" ] || { echo "note.sh: --to goes only with routed." >&2; exit 2; } ;;
  routed) [ -n "$to" ] || { echo "note.sh: routed needs --to <whom>." >&2; exit 2; } ;;
  *) usage ;;
esac
[ -n "$reason" ] || { echo "note.sh: give a short reason." >&2; exit 2; }
case $id in '' | *[!0-9a-f]*) echo "note.sh: $id is not a note id; waiting.sh prints each note's." >&2; exit 2 ;; esac

# The notes still current, open ones first: an id names one of them.
# shellcheck disable=SC2016 # jq expands these variables
matches=$(notes_query "" false '[notes_fold | .o[] | select(.id | startswith($p))] | sort_by(.closed != null) | .[].id' -r --arg p "$id") || {
  echo "note.sh: cannot read $notes_log; nothing was recorded." >&2
  exit 1
}
count=$(printf '%s' "$matches" | grep -c . || true)
if [ "$count" -eq 0 ]; then
  echo "note.sh: no note $id; run waiting.sh, which lists each open note with its id." >&2
  exit 1
fi
full=$(printf '%s\n' "$matches" | head -n 1)
if [ "$count" -gt 1 ] && [ "$full" != "$id" ]; then
  echo "note.sh: $id names more than one note; give more of its id." >&2
  exit 2
fi

mine=$(caller_claim "$(invoking_root)")
by=""
if [ -n "$mine" ]; then by=$(role_label "$mine"); fi
detail=$(jq -nc --arg kind "$kind" --arg to "$to" --arg reason "$reason" --arg by "$by" --arg root "$(invoking_root)" '
  def blank: if . == "" then null else . end;
  {kind: $kind, to: ($to | blank), reason: $reason, by: ($by | blank), from: $root}')
if ! d=$(event_blob_put "$notes_log" "$detail") ||
  ! event=$(event_append "$notes_log" note-disposition "$(jq -nc --arg o "$full" --arg d "$d" '{o: $o, d: $d}')"); then
  echo "note.sh: could not write $notes_log; nothing was recorded." >&2
  exit 1
fi
# Another disposition of this note may have been recorded first, at the same time or earlier: both stand, and the
# first is the one that closed it.
# shellcheck disable=SC2016 # jq expands these variables
earlier=$(event_query "$notes_log" '[events | select(.type == "note-disposition" and .o == $o)] | (map(.id) | index($mine)) as $i
  | if $i == null then empty else .[:$i][] | "\(.d) \(.at)" end' -r --arg o "$full" --arg mine "$event")
while read -r ed eat; do
  [ -n "$ed" ] || continue
  printf 'It follows an earlier disposition, %s\n' "$(event_blob_get "$notes_log" "$ed" |
    jq -r --arg at "$eat" '"\(.kind) by \(.by // "a session holding no role") at \($at): \(.reason)"' 2>/dev/null || echo "recorded at $eat")"
done <<EOF
$earlier
EOF
printf 'Recorded note %s as %s%s: %s\nIt leaves the You Should Know list for every Anderton.\n' "$full" "$kind" \
  "$(if [ -n "$to" ]; then printf ' to %s' "$to"; fi)" "$reason"
