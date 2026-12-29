#!/usr/bin/env bash
# Check whether the calling session holds a matching Anderton claim for a repository.
#
# usage: check-claim.sh [--scope repository|any] [--root <path>]
#                       [--claude-session <sid>] [--codex-session <sid>] [--agy-conversation <id>]
#
# Exits 0 when the caller holds a matching claim (repository Anderton for --scope repository, or repository
# or any project Anderton for --scope any); exits 1 otherwise with a one-line explanation on stderr naming
# who currently holds the role. Exit 2 on invalid arguments.
#
# Reuses session-lib.sh as the single canonical claim matcher across Claude Code, Codex and agy (including
# resumed agy sessions). Optional session hints from PreToolUse hooks never widen trust past session-lib.sh's
# process and environment verification.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail

# Peek for --agy-conversation before sourcing session-lib.sh, without shifting "$@", so session-lib.sh's
# installed_script re-exec keeps all arguments and agy_session_env walks the real process tree when an agy
# hook environment omits ANTIGRAVITY_CONVERSATION_ID. Never override an existing runtime env variable.
peek_agy_conv=""
peek_next=""
for peek_arg in "$@"; do
  if [ -n "$peek_next" ]; then
    peek_agy_conv=$peek_arg
    peek_next=""
    break
  fi
  case $peek_arg in
    --agy-conversation) peek_next=1 ;;
    --agy-conversation=*) peek_agy_conv=${peek_arg#--agy-conversation=}; break ;;
  esac
done
if [ -n "$peek_agy_conv" ] &&
  [ -z "${ANTIGRAVITY_CONVERSATION_ID:-}${ANDERTON_AGY_NAME:-}${ANDERTON_AGY_SESSION:-}${CODEX_THREAD_ID:-}${CLAUDE_PID:-}${CLAUDE_CODE_SESSION_ID:-}" ]; then
  ANTIGRAVITY_CONVERSATION_ID=$peek_agy_conv
fi

# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

require_tools check-claim.sh

usage="usage: check-claim.sh [--scope repository|any] [--root <path>] [--claude-session <sid>] [--codex-session <sid>] [--agy-conversation <id>]"
scope="repository"
opt_root=""
hint_claude=""
hint_codex=""
hint_agy=""
hint_count=0

while [ $# -gt 0 ]; do
  case $1 in
    -h | --help)
      echo "$usage"
      exit 0
      ;;
    --scope)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      scope=$2
      shift 2
      ;;
    --scope=*)
      scope=${1#--scope=}
      shift
      ;;
    --root)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      opt_root=$2
      shift 2
      ;;
    --root=*)
      opt_root=${1#--root=}
      shift
      ;;
    --claude-session)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      hint_claude=$2
      hint_count=$((hint_count + 1))
      shift 2
      ;;
    --claude-session=*)
      hint_claude=${1#--claude-session=}
      hint_count=$((hint_count + 1))
      shift
      ;;
    --codex-session)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      hint_codex=$2
      hint_count=$((hint_count + 1))
      shift 2
      ;;
    --codex-session=*)
      hint_codex=${1#--codex-session=}
      hint_count=$((hint_count + 1))
      shift
      ;;
    --agy-conversation)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      hint_agy=$2
      hint_count=$((hint_count + 1))
      shift 2
      ;;
    --agy-conversation=*)
      hint_agy=${1#--agy-conversation=}
      hint_count=$((hint_count + 1))
      shift
      ;;
    *)
      echo "$usage" >&2
      exit 2
      ;;
  esac
done

case $scope in
  repository | any) ;;
  *)
    echo "check-claim.sh: --scope must be 'repository' or 'any' (got '$scope')." >&2
    exit 2
    ;;
esac

if [ "$hint_count" -gt 1 ]; then
  echo "check-claim.sh: at most one session hint (--claude-session, --codex-session, or --agy-conversation) may be passed." >&2
  exit 2
fi

if [ -n "$opt_root" ]; then
  if [ -d "$opt_root" ]; then
    opt_root=$(cd "$opt_root" 2>/dev/null && pwd -P) || true
  fi
  root=$(project_root "$opt_root")
else
  root=$(invoking_root)
fi

# Format a single holder record as "<provider> session '<name>'" (or "<provider> session" if unnamed).
describe_holder() {
  local rec=$1 prov hname
  prov=$(record_provider "$rec" 2>/dev/null || printf 'unknown')
  hname=$(claim_name "$rec" 2>/dev/null || true)
  if [ -n "$hname" ]; then
    printf "%s session '%s'" "$prov" "$hname"
  else
    printf '%s session' "$prov"
  fi
}

# Print a one-line denial naming who currently holds the requested role (if any) and exit 1.
deny_not_holder() {
  local repo_rec detail="" rec rec_scope desc entry
  repo_rec=$(holder_record "$root")
  if [ "$scope" = repository ]; then
    if [ -n "$repo_rec" ] && [ -f "$repo_rec" ]; then
      detail="currently held by $(describe_holder "$repo_rec")"
    else
      detail="no session currently holds the repository Anderton role"
    fi
    echo "Not the repository Anderton for $root ($detail)." >&2
    exit 1
  fi

  if [ -n "$repo_rec" ] && [ -f "$repo_rec" ]; then
    detail="repository: $(describe_holder "$repo_rec")"
  fi
  while IFS= read -r rec; do
    [ -n "$rec" ] && [ -f "$rec" ] && [ "$rec" != "$repo_rec" ] || continue
    rec_scope=$(jq -r 'if (.scope | type) == "string" and (.scope | length) > 0 then .scope else empty end' "$rec" 2>/dev/null || true)
    [ -n "$rec_scope" ] || continue
    desc=$(describe_holder "$rec")
    entry="project $rec_scope: $desc"
    if [ -n "$detail" ]; then detail="$detail; $entry"; else detail="$entry"; fi
  done <<EOF
$(project_holders "$root")
EOF
  if [ -n "$detail" ]; then
    echo "Not an Anderton for $root (currently held by $detail)." >&2
  else
    echo "Not an Anderton for $root (no session currently holds an Anderton role for this repository)." >&2
  fi
  exit 1
}

# Apply an optional PreToolUse session hint without ever widening trust past session-lib.sh verification.
caller_verifiable=1
provider=$(invoking_provider)

if [ -n "$hint_agy" ]; then
  # agy_session_env already walked the process tree above this shell; without a live agy ancestor, fail.
  [ "$provider" = agy ] || caller_verifiable=0
elif [ -n "$hint_codex" ]; then
  # Follow session-lib.sh precedence: an established CODEX_THREAD_ID outranks inherited Claude env vars.
  if [ "$provider" = agy ]; then
    caller_verifiable=0
  elif [ "$provider" = codex ]; then
    [ "${CODEX_THREAD_ID:-}" = "$hint_codex" ] || caller_verifiable=0
  elif [ -n "${CLAUDE_PID:-}${CLAUDE_CODE_SESSION_ID:-}" ] || registered_ancestor >/dev/null 2>&1; then
    caller_verifiable=0
  else
    # Codex PreToolUse hooks pass session_id in stdin JSON and may not export CODEX_THREAD_ID.
    CODEX_THREAD_ID=$hint_codex
    provider=$(invoking_provider)
  fi
elif [ -n "$hint_claude" ]; then
  if [ "$provider" != claude ]; then
    caller_verifiable=0
  elif [ -n "${CLAUDE_PID:-}" ]; then
    # CLAUDE_PID is authoritative; caller_matches_claim verifies the live registry entry for this pid.
    :
  elif [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then
    [ "$CLAUDE_CODE_SESSION_ID" = "$hint_claude" ] || caller_verifiable=0
  else
    # Without CLAUDE_PID or CLAUDE_CODE_SESSION_ID, accept --claude-session only when corroborated by a live
    # registered Claude Code ancestor process whose registry entry carries that session id.
    anc_pid=$(registered_ancestor 2>/dev/null || true)
    if [ -n "$anc_pid" ] && [ "$(jq -r '.sessionId // empty' "$sessions/$anc_pid.json" 2>/dev/null || true)" = "$hint_claude" ]; then
      CLAUDE_PID=$anc_pid
    else
      caller_verifiable=0
    fi
  fi
elif [ "$provider" = claude ] && [ -z "${CLAUDE_PID:-}${CLAUDE_CODE_SESSION_ID:-}" ]; then
  # Direct invocation inside a Claude shell lacking env vars: accept only a verified live Claude ancestor.
  anc_pid=$(registered_ancestor 2>/dev/null || true)
  if [ -n "$anc_pid" ]; then
    CLAUDE_PID=$anc_pid
  fi
fi

if [ "$caller_verifiable" -ne 1 ]; then
  deny_not_holder
fi

repo_claim=$(holder_record "$root")
if [ -n "$repo_claim" ] && [ -f "$repo_claim" ] &&
  jq -e '.scope == null' "$repo_claim" >/dev/null 2>&1 &&
  caller_matches_claim "$repo_claim"; then
  exit 0
fi

if [ "$scope" = any ]; then
  while IFS= read -r rec; do
    [ -n "$rec" ] && [ -f "$rec" ] && [ "$rec" != "$repo_claim" ] || continue
    jq -e '(.scope | type) == "string" and (.scope | length) > 0' "$rec" >/dev/null 2>&1 || continue
    if caller_matches_claim "$rec"; then
      exit 0
    fi
  done <<EOF
$(project_holders "$root")
EOF
fi

deny_not_holder
