#!/usr/bin/env bash
# note.sh <id> handled|routed|operator|obsolete [--to <whom>] '<reason>': records what was done with a You Should Know
# note that waiting.sh listed, in this plugin's ledger ($notes_ledger), under its lock. The note then leaves every
# Anderton's list. The You Should Know store is that plugin's private format and is never written. The id may be
# shortened to any prefix that names one note.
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

notes_lock 50 || { echo "note.sh: the You Should Know ledger stayed locked for five seconds; nothing was recorded. Try again." >&2; exit 1; }
trap notes_unlock EXIT
ledger=$(notes_get)
matches=$(printf '%s' "$ledger" | jq -r --arg p "$id" '[.notes[] | select((.id // "") | startswith($p))] | sort_by(.departed // false) | .[].id')
count=$(printf '%s' "$matches" | grep -c . || true)
if [ "$count" -eq 0 ]; then
  echo "note.sh: no note $id in the ledger; run waiting.sh, which lists each open note with its id." >&2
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
earlier=$(printf '%s' "$ledger" | jq -r --arg id "$full" 'first(.notes[] | select(.id == $id)) | .disposition // empty
  | "\(.kind) by \(.by // "a session holding no role") at \(.at): \(.reason)"')
ledger=$(printf '%s' "$ledger" | jq --arg id "$full" --arg kind "$kind" --arg to "$to" --arg reason "$reason" --arg by "$by" \
  --arg root "$(invoking_root)" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
  .notes |= map(if .id == $id then .disposition = {kind: $kind, to: (if $to == "" then null else $to end), reason: $reason,
    by: (if $by == "" then null else $by end), from: $root, at: $at} | del(.claim) else . end)')
notes_put "$ledger" || { echo "note.sh: could not write $notes_ledger; nothing was recorded." >&2; exit 1; }
if [ -n "$earlier" ]; then printf 'This replaces its earlier disposition, %s\n' "$earlier"; fi
printf 'Recorded note %s as %s%s: %s\nIt leaves the You Should Know list for every Anderton.\n' "$full" "$kind" \
  "$(if [ -n "$to" ]; then printf ' to %s' "$to"; fi)" "$reason"
