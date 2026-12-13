#!/usr/bin/env bash
# Retires an Anderton role that has no live holder, on purpose, and records why: release.sh [--root <path>]
# (--project <name> | --repository) ['<reason>']. The role is the named project's in --root's repository (else this
# session's), or that repository's own. A role whose holder is live, or whose liveness cannot be told, is refused, and so
# is a Claude holder restarted in place.
# Its claim moves to released/ beside the other claims, with who released it, when and why; its mailbox stays, so whoever
# claims the role next still receives what was sent to it. Claiming it again is how it comes back.
# Exit 0: released. Exit 1: no such role, or the record could not be written. Exit 2: usage. Exit 3: it has a holder.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

require_tools release.sh

usage() {
  echo "usage: release.sh [--root <path>] (--project <name> | --repository) ['<reason>']" >&2
  exit 2
}
root="" scope="" which=""
while [ "$#" -gt 0 ]; do
  case $1 in
    --root) [ -n "${2:-}" ] || usage; root=$(project_root "$2"); shift 2 ;;
    --project) case ${2:-} in '' | -h | --help) usage ;; esac; [ -z "$which" ] || usage; scope=$2 which=project; shift 2 ;;
    --repository) [ -z "$which" ] || usage; which=repository; shift ;;
    -*) usage ;;
    *) break ;;
  esac
done
[ -n "$which" ] && [ "$#" -le 1 ] || usage
root=${root:-$(invoking_root)}
reason=${1:-}
state=$(holder_path "$root" "$scope")
if [ -n "$scope" ]; then label="project $scope's Anderton role in $root"; else label="the repository's Anderton role in $root"; fi
[ -f "$state" ] || { echo "There is no $label." >&2; exit 1; }

take_repository_lock "$root"
liveness=$(role_liveness "$state")
if [ "$liveness" != vacant ]; then
  echo "Not released: $label has a holder, or one that cannot be ruled out ($(claim_name "$state" || true), liveness: $liveness). Release only a role with no holder." >&2
  case $liveness in
    "unknown: "*) echo "Resolve what that names, then release again: a role is retired only once its holder is shown to have ended." >&2 ;;
  esac
  exit 3
fi
key=$(basename "$state" .json)
claim_id=$(jq -r '.claimId // "unknown"' "$state")
archived="$holders/released/$key.$claim_id.json"
mkdir -p "$holders/released" || { echo "Not released: $holders could not be written." >&2; exit 1; }
# A message an earlier version's sender left in the claim itself goes into the role's mailbox first, so whoever claims
# the role next still receives it.
slot=$(jq -c '.peerMessage // empty' "$state" 2>/dev/null) || slot=""
slot_id=$(printf '%s' "$slot" | jq -r '.id // empty' 2>/dev/null) || slot_id=""
case $slot_id in *[!A-Za-z0-9-]*) slot_id="" ;; esac
if [ -n "$slot_id" ]; then
  mailbox=$(mailbox_dir "$root" "$scope")
  kept=""
  for f in "$mailbox"/[0-9]*-"$slot_id".json; do
    if [ -f "$f" ]; then kept=1; fi
  done
  if [ -z "$kept" ] && ! { mkdir -p "$mailbox" && printf '%s\n' "$slot" > "$mailbox/.incoming-$slot_id" &&
    mv -f "$mailbox/.incoming-$slot_id" "$mailbox/$(printf '%019d' 0)-$slot_id.json"; }; then
    echo "Not released: the message waiting in the claim of $label could not be moved to its mailbox, $mailbox." >&2
    exit 1
  fi
fi
# Who released it, when and why go into the claim first, by a whole write; then one rename retires it. Interrupted
# between the two, the role is still claimed, and released again by the next run.
staged=""
if ! staged=$(mktemp "$state.XXXXXX") ||
  ! jq --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg reason "$reason" --arg by_provider "$(invoking_provider)" \
    --arg by_session "$(invoking_session)" '. + {released: {at: $at, reason: (if $reason == "" then null else $reason end),
      by: {provider: $by_provider, session: (if $by_session == "" then null else $by_session end)}}}' "$state" > "$staged" ||
  ! mv -f "$staged" "$state"; then
  rm -f "$staged"
  echo "Not released: the claim of $label could not be written." >&2
  exit 1
fi
if ! mv -f "$state" "$archived"; then
  echo "Not released: $holders could not be written." >&2
  exit 1
fi
waiting=0
for f in "$(mailbox_dir "$root" "$scope")"/[0-9]*.json; do
  if [ -f "$f" ]; then waiting=$((waiting + 1)); fi
done
echo "Released $label${reason:+: $reason}. The retired claim, with who released it and why, is $archived."
if [ "$waiting" -gt 0 ]; then echo "$waiting message(s) in its mailbox stay for whoever claims it next."; fi
