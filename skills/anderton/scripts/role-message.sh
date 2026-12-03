#!/usr/bin/env bash
# Queues a message for another live Anderton on this host, of any provider, in any repository: by its name or scope
# (--to), by scope (--project), or the repository Anderton of --root or of the caller's own repository. The recipient's
# watch delivers it, oldest first, from the role's mailbox (mailbox_dir): into a Codex thread's queue, an agy Anderton's
# inbox listener, or a Claude session's Stop hook. A message is addressed to the role, so a successor holder receives what its predecessor
# had not yet been given.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

usage() {
  echo "usage: role-message.sh [--to <name or scope> | --project <scope>] [--root <path>] '<message>'" >&2
  echo "With neither --to nor --project it goes to the repository Anderton of --root, or of this session's repository." >&2
  exit 2
}
to="" scope="" target_root=""
while [ "$#" -gt 1 ]; do
  case $1 in
    --to) [ -n "${2:-}" ] || usage; to=$2; shift 2 ;;
    --project) [ -n "${2:-}" ] || usage; scope=$2; shift 2 ;;
    --root) [ -n "${2:-}" ] || usage; target_root=$(project_root "$2"); shift 2 ;;
    *) usage ;;
  esac
done
[ "$#" -eq 1 ] || usage
if [ -n "$to" ] && [ -n "$scope" ]; then usage; fi
body=$1
case $body in *[![:space:]]*) ;; *) usage ;; esac
status=0
kind=$(printf '%s' "$body" | "$anderton_scripts/claude-worker.py" report-kind "RESULT|QUESTION|BLOCKED|ANSWER|DIRECTION|DEPLOY|LOOKUP" 2>/dev/null) ||
  status=$?
if [ "$status" = 4 ]; then
  echo "A kind with nothing after it says nothing. Say after it what you need." >&2
  exit 2
fi

root=$(invoking_root)
source=$(caller_claim "$root")
if [ -z "$source" ]; then
  for r in "$holders"/*.json; do
    if [ -f "$r" ] && caller_matches_claim "$r"; then
      source=$r
      break
    fi
  done
fi
if [ -z "$source" ]; then
  echo "This session holds no Anderton role, so there is no claim to send from." >&2
  exit 1
fi

# The claims that match the address, the sender's own excepted: name, scope, root and provider, one per line.
describe() {
  printf '  %s\t%s\t%s\t%s\n' "$(claim_name "$1")" "$(jq -r '.scope // "repository"' "$1")" "$(jq -r '.root // empty' "$1")" \
    "$(record_provider "$1")"
}
# matches [root]: the claims the address names, in that repository when one is given.
matches() {
  local r
  if [ -z "$to$scope" ]; then
    r=$(holder_record "${target_root:-$root}")
    if [ -n "$r" ] && [ "$r" != "$source" ]; then printf '%s\n' "$r"; fi
    return 0
  fi
  for r in "$holders"/*.json; do
    [ -f "$r" ] && [ "$r" != "$source" ] || continue
    if [ -n "${1:-}" ] && [ "$(jq -r '.root // empty' "$r")" != "$1" ]; then continue; fi
    if [ -n "$scope" ]; then
      [ "$(jq -r '.scope // empty' "$r")" = "$scope" ] || continue
    elif [ "$(claim_name "$r")" != "$to" ] && [ "$(jq -r '.scope // empty' "$r")" != "$to" ]; then
      continue
    fi
    printf '%s\n' "$r"
  done
}
# resolve [root]: sets target to the one live match, found to the live matches and gone to the gone ones.
resolve() {
  local r
  target="" found=0 gone=0
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    if [ "$(claim_state "$r")" = gone ]; then
      gone=$((gone + 1))
      continue
    fi
    found=$((found + 1))
    target=$r
  done <<EOF
$(matches "${1:-}")
EOF
}
# A name or scope is looked up in --root, else in the caller's own repository first and, when no live Anderton there
# matches, on the whole machine.
resolve "${target_root:-$root}"
if [ -z "$target_root" ] && [ -n "$to$scope" ] && [ "$found" -eq 0 ]; then resolve; fi
if [ "$found" -ne 1 ]; then
  if [ "$found" -eq 0 ] && [ "$gone" -gt 0 ]; then
    echo "The destination Anderton no longer holds this role." >&2
  elif [ "$found" -eq 0 ]; then
    echo "No live Anderton matches that address. The Anderton claims on this host:" >&2
  else
    echo "More than one live Anderton matches that address; narrow it with --root or --to <name>. The matches and the rest:" >&2
  fi
  if [ "$found" -ne 0 ] || [ "$gone" -eq 0 ]; then
    for r in "$holders"/*.json; do
      if [ -f "$r" ] && [ "$r" != "$source" ] && [ "$(claim_state "$r")" != gone ]; then describe "$r" >&2; fi
    done
  fi
  exit 1
fi

troot=$(jq -r '.root // empty' "$target")
troot=${troot:-${target_root:-$root}}
tname=$(claim_name "$target")
tsid=$(jq -r '.sessionId // empty' "$target")
ssid=$(jq -r '.sessionId // empty' "$source")
# Two answers can be the same short word to different questions; anything else one session sends another twice in the
# window says nothing new. The repository's Anderton is held nowhere.
window=${ANDERTON_REPEAT_WINDOW:-1800}
case $window in '' | *[!0-9]*) window=1800 ;; esac
mkdir -p "$holders/reports"
hash=$(printf '%s' "$body" | cksum | tr -s ' ' '-')
state="$holders/reports/$(printf 'role-message\n%s\n%s' "${ssid:-$source}" "${tsid:-$target}" | cksum | cut -d' ' -f1)"
if [ "$kind" != ANSWER ] && [ "$(jq -r '.scope // empty' "$source")" != "" ] && [ -f "$state" ] &&
  read -r at sum < "$state" && [ "$sum" = "$hash" ] && [ $(($(date +%s) - at)) -lt "$window" ]; then
  echo "Not queued: it repeats, word for word, your last message to \"$tname\". Send again only when something changed, and say what." >&2
  exit 1
fi
read -r ns token <<EOF
$(python3 -c 'import time, uuid; print("%019d" % time.time_ns(), uuid.uuid4())')
EOF
message=$(jq -nc --arg id "$token" --arg from "$(claim_name "$source")" --arg scope "$(jq -r '.scope // empty' "$source")" \
  --arg root "$(jq -r '.root // empty' "$source")" --arg body "$body" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
  {id: $id, from: $from, fromScope: (if $scope == "" then null else $scope end), fromRoot: $root, text: $body, sentAt: $at}')
# A claim made by this version or later names its inbox. One without it is held by an earlier version, whose watch reads
# only the claim's single peerMessage, so the message goes there, under the repository lock, or not at all.
if ! jq -e '.inbox == "mailbox-1"' "$target" >/dev/null 2>&1; then
  take_repository_lock "$troot"
  if ! jq -e '.peerMessage == null' "$target" >/dev/null 2>&1; then
    echo "Not sent: $tname runs an older agent-anderton with a message already pending; it needs /reload-plugins." >&2
    exit 1
  fi
  updated=$(mktemp "$target.XXXXXX") || updated=""
  if [ -z "$updated" ] || ! jq --argjson m "$message" '.peerMessage = ($m | {id, from, text})' "$target" > "$updated" ||
    ! mv -f "$updated" "$target"; then
    rm -f "$updated"
    echo "Not sent: the message could not be written to $tname's claim." >&2
    exit 1
  fi
  printf '%s %s\n' "$(date +%s)" "$hash" >| "$state"
  echo "Sent peer message $token to Anderton $tname, which runs an older agent-anderton. Its watch delivers it when $tname is idle."
  exit 0
fi
mailbox=$(mailbox_dir "$troot" "$(jq -r '.scope // empty' "$target")")
staged=""
if ! mkdir -p "$mailbox" || ! staged=$(mktemp "$mailbox/.incoming.XXXXXX") || ! printf '%s\n' "$message" > "$staged" ||
  ! mv -f "$staged" "$mailbox/$ns-$token.json"; then
  [ -z "$staged" ] || rm -f "$staged"
  echo "Not sent: the message could not be written to $tname's mailbox, $mailbox." >&2
  exit 1
fi
printf '%s %s\n' "$(date +%s)" "$hash" >| "$state"
ahead=0
for f in "$mailbox"/[0-9]*.json; do
  if [ -f "$f" ] && [ "$f" != "$mailbox/$ns-$token.json" ]; then ahead=$((ahead + 1)); fi
done
echo "Queued peer message $token for Anderton $tname ($(jq -r '.scope // "repository"' "$target") in $troot), $ahead ahead of it. Its watch delivers it when $tname is idle."
