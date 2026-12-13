#!/usr/bin/env bash
# Queues a message for another Anderton on this host, of any provider: by its name or scope (--to), by scope
# (--project), or as the repository Anderton, in --root's repository or, without it, the repository of the sender's
# own claim only. The recipient's
# watch delivers it, oldest first, from the role's mailbox (mailbox_dir): into a Codex thread's queue, an agy Anderton's
# inbox listener, or a Claude session's Stop hook. A message is addressed to the role, so a successor holder receives what its predecessor
# had not yet been given.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

help() {
  echo "usage: role-message.sh [--to <name or scope> | --project <scope>] [--root <path>] [--] '<message>'"
  echo "With neither --to nor --project it goes to the repository Anderton of --root, or of this session's repository."
  echo "A message that starts with '-' goes after --, so it is never read as an option."
}
usage() {
  help >&2
  exit 2
}
# An option's value is never another option, so "--project --help" asks for help and names no project.
value() { case $1 in '' | -h | --help) usage ;; esac; }
to="" scope="" target_root=""
while [ "$#" -gt 0 ]; do
  case $1 in
    -h | --help) help; exit 0 ;;
    --to) value "${2:-}"; to=$2; shift 2 ;;
    --project) value "${2:-}"; scope=$2; shift 2 ;;
    --root) value "${2:-}"; target_root=$(project_root "$2"); shift 2 ;;
    --) shift; break ;;
    -*) usage ;;
    *) break ;;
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
# The sender's repository is its claim's, wherever the command runs from; a claim whose repository cannot be read sends
# nothing. Only the machine-wide claim of earlier versions names none, and is the repository it runs in.
if [ "$source" != "$legacy_holder" ]; then
  if ! claim_root=$(jq -er '.root | select(type == "string" and . != "")' "$source" 2>/dev/null); then
    echo "Not sent: the repository of this session's claim ($source) cannot be read. Send it again; if it persists, re-claim the role." >&2
    exit 1
  fi
  root=$claim_root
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
# resolve [root]: sets target to the one live match, found to the live matches, gone to the gone ones and gone_target to
# the last of those.
resolve() {
  local r
  target="" found=0 gone=0 gone_target=""
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    if [ "$(role_liveness_locked "$r")" = vacant ]; then
      gone=$((gone + 1)) gone_target=$r
      continue
    fi
    found=$((found + 1))
    target=$r
  done <<EOF
$(matches "${1:-}")
EOF
}
# A project's role in --root's repository, else the caller's own, is its claim there whenever one exists, held or not:
# never another repository's, and never a claim there that does not name that project, which is refused.
local_claim=""
if [ -n "$scope" ]; then
  local_claim=$(holder_path "${target_root:-$root}" "$scope")
  if [ -e "$local_claim" ] && [ "$local_claim" != "$source" ]; then
    if ! jq -e --arg root "${target_root:-$root}" --arg scope "$scope" '.root == $root and .scope == $scope' "$local_claim" >/dev/null 2>&1; then
      echo "Not sent: the claim of project $scope's role in ${target_root:-$root} cannot be read or does not name that project ($local_claim). Send nothing elsewhere; re-claim or release that role first." >&2
      exit 1
    fi
  else
    local_claim=""
  fi
fi
# Else a name or scope is looked up in --root's repository, or the caller's own: never on the whole machine, where the
# same name can be another repository's role.
if [ -n "$local_claim" ]; then
  target=$local_claim found=1 gone=0 gone_target=""
  if [ "$(role_liveness_locked "$local_claim")" = vacant ]; then found=0 gone=1 gone_target=$local_claim target=""; fi
else
  resolve "${target_root:-$root}"
fi
# A role whose holder is gone keeps what is sent to it, in its mailbox, for whoever holds it next.
orphaned=""
if [ "$found" -eq 0 ] && [ "$gone" -eq 1 ]; then
  target=$gone_target found=1 orphaned=1
fi
if [ "$found" -ne 1 ]; then
  if [ "$found" -eq 0 ] && [ "$gone" -gt 1 ]; then
    echo "More than one Anderton role that matches that address has no live holder; narrow it with --root or --project:" >&2
    while IFS= read -r r; do
      if [ -n "$r" ] && [ "$(role_liveness_locked "$r")" = vacant ]; then describe "$r" >&2; fi
    done <<EOF
$(matches "${target_root:-$root}")
EOF
  elif [ "$found" -eq 0 ]; then
    echo "No such role here (${target_root:-$root}); pass --root <path> to reach another repository. The Anderton claims on this host:" >&2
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

# The address's claim, read once: one released or replaced since it was resolved must not send its message to another
# role's mailbox.
if ! tfields=$(jq -ec '{root: (.root // ""), scope: (.scope // "")}' "$target" 2>/dev/null); then
  echo "Not sent: the claim of the role addressed changed while this ran (released or replaced). Send it again." >&2
  exit 1
fi
troot=$(printf '%s' "$tfields" | jq -r '.root')
tscope=$(printf '%s' "$tfields" | jq -r '.scope')
troot=${troot:-${target_root:-$root}}
# Only the mailbox of the role this claim is: a claim whose fields do not name its own path sends nothing, so a project's
# message can never fall through to the repository's mailbox.
if [ "$target" != "$legacy_holder" ] && [ "$(holder_path "$troot" "$tscope")" != "$target" ]; then
  echo "Not sent: the claim of the role addressed does not name its own role (root '$troot', project '$tscope'). Send it again." >&2
  exit 1
fi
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
if [ -z "$orphaned" ] && ! jq -e '.inbox == "mailbox-1"' "$target" >/dev/null 2>&1; then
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
mailbox=$(mailbox_dir "$troot" "$tscope")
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
if [ -n "$orphaned" ]; then
  echo "Queued peer message $token for the $(jq -r '.scope // "repository"' "$target") role in $troot, $ahead ahead of it. That role has no live holder (${tname:-its last holder} is gone): whoever claims it next receives it, and waiting.sh lists the role until then."
else
  echo "Queued peer message $token for Anderton $tname ($(jq -r '.scope // "repository"' "$target") in $troot), $ahead ahead of it. Its watch delivers it when $tname is idle."
fi
