#!/usr/bin/env bash
# CLI wrapper for the role's structured SQLite handoff store (handoff.py).
# Reads (show, log, export) work read-only with --root/--project; writes (upsert, close, ack-legacy) require the live
# holder of the target Anderton role and hold the repository lock across claim verification and commit.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

require_tools handoff.sh

usage="usage: handoff.sh [--root <path>] [--project <name>] <show|upsert|close|log|export|ack-legacy> [args...]"
opt_root="" opt_project="" opt_root_set="" opt_project_set=""
cmd=""
raw=()

while [ $# -gt 0 ]; do
  case $1 in
    -h | --help)
      echo "$usage"
      exit 0
      ;;
    --root)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      opt_root=$2 opt_root_set=1
      shift
      ;;
    --root=*)
      opt_root=${1#--root=} opt_root_set=1
      ;;
    --project | --scope)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      opt_project=$2 opt_project_set=1
      shift
      ;;
    --project=* | --scope=*)
      opt_project=${1#*=} opt_project_set=1
      ;;
    --)
      shift
      while [ $# -gt 0 ]; do
        if [ -z "$cmd" ]; then cmd=$1; else raw+=("$1"); fi
        shift
      done
      break
      ;;
    --id | --kind | --title | --status | --waiting-on | --owner | --parent | --body | --expires-at | --note | --item | --limit | --max-bytes)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      raw+=("$1=$2")
      shift
      ;;
    --id=* | --kind=* | --title=* | --status=* | --waiting-on=* | --owner=* | --parent=* | --body=* | --expires-at=* | --note=* | --item=* | --limit=* | --max-bytes=* | --json)
      raw+=("$1")
      ;;
    -*)
      echo "handoff.sh: unsupported option $1" >&2
      echo "$usage" >&2
      exit 2
      ;;
    *)
      if [ -z "$cmd" ]; then cmd=$1; else raw+=("$1"); fi
      ;;
  esac
  shift
done

[ -n "$cmd" ] || { echo "$usage" >&2; exit 2; }

# Allowlist public arguments per subcommand so callers can never override --db, --claim-id, --role, --root, --scope, or --legacy-md.
forwarded=()
case $cmd in
  show)
    mode=reading
    for arg in ${raw[@]+"${raw[@]}"}; do
      case $arg in
        --json | --max-bytes=*) forwarded+=("$arg") ;;
        *) echo "handoff.sh show: unsupported argument $arg" >&2; exit 2 ;;
      esac
    done
    ;;
  log)
    mode=reading
    for arg in ${raw[@]+"${raw[@]}"}; do
      case $arg in
        --json | --item=* | --limit=*) forwarded+=("$arg") ;;
        *) echo "handoff.sh log: unsupported argument $arg" >&2; exit 2 ;;
      esac
    done
    ;;
  export | ack-legacy)
    if [ "$cmd" = export ]; then mode=reading; else mode=writing; fi
    if [ "${#raw[@]}" -gt 0 ]; then
      echo "handoff.sh $cmd: unsupported argument ${raw[0]}" >&2
      exit 2
    fi
    ;;
  upsert)
    mode=writing
    for arg in ${raw[@]+"${raw[@]}"}; do
      case $arg in
        --id=* | --kind=* | --title=* | --status=* | --waiting-on=* | --owner=* | --parent=* | --body=* | --expires-at=*)
          forwarded+=("$arg")
          ;;
        *) echo "handoff.sh upsert: unsupported argument $arg" >&2; exit 2 ;;
      esac
    done
    ;;
  close)
    mode=writing
    close_id=""
    for arg in ${raw[@]+"${raw[@]}"}; do
      case $arg in
        --status=* | --note=*) forwarded+=("$arg") ;;
        -*) echo "handoff.sh close: unsupported argument $arg" >&2; exit 2 ;;
        *)
          if [ -n "$close_id" ]; then
            echo "handoff.sh close: unexpected extra argument $arg" >&2
            exit 2
          fi
          close_id=$arg
          ;;
      esac
    done
    [ -n "$close_id" ] || { echo "$usage" >&2; exit 2; }
    forwarded=("$close_id" ${forwarded[@]+"${forwarded[@]}"})
    ;;
  *)
    echo "$usage" >&2
    exit 2
    ;;
esac

if [ -n "$opt_root_set" ]; then
  target_root=$(project_root "$opt_root")
else
  target_root=$(invoking_root)
fi

py="$anderton_scripts/handoff.py"

if [ "$mode" = reading ]; then
  if [ -n "$opt_root_set$opt_project_set" ]; then
    target_holder=$(holder_path "$target_root" "$opt_project")
  else
    mine=$(caller_claim "$target_root")
    target_holder=${mine:-$(holder_path "$target_root" "")}
  fi
  store_key=$(handoff_key "$target_holder" "$target_root" "$opt_project")
  db="${ANDERTON_HANDOFF_DIR:-$HOME/.local/state/anderton}/$store_key.db"
  legacy_md="${ANDERTON_HANDOFF_DIR:-$HOME/.local/state/anderton}/$store_key.md"
  case $cmd in
    log) exec python3 -B "$py" log --db="$db" ${forwarded[@]+"${forwarded[@]}"} ;;
    *) exec python3 -B "$py" "$cmd" --db="$db" --legacy-md="$legacy_md" ${forwarded[@]+"${forwarded[@]}"} ;;
  esac
fi

# Hold the repository lock from claim verification through SQLite commit (and do not exec, so macOS directory lock cleanup runs).
take_repository_lock "$target_root"
if [ -n "$opt_root_set$opt_project_set" ]; then
  claim=$(holder_record "$target_root" "$opt_project")
else
  claim=$(caller_claim "$target_root")
fi
if [ -z "$claim" ] || ! caller_matches_claim "$claim"; then
  echo "handoff.sh: only the live holder of this role may write its handoff DB. Reads work read-only with --root/--project." >&2
  exit 3
fi

claim_root=$(jq -r '.root // empty' "$claim")
claim_root=${claim_root:-$target_root}
claim_scope=$(jq -r '.scope // empty' "$claim")
claim_id=$(jq -r '.claimId // empty' "$claim")
role="Anderton for $claim_root"
if [ -n "$claim_scope" ]; then role="$role, project $claim_scope"; fi
store_key=$(handoff_key "$claim" "$claim_root" "$claim_scope")
db="${ANDERTON_HANDOFF_DIR:-$HOME/.local/state/anderton}/$store_key.db"
legacy_md="${ANDERTON_HANDOFF_DIR:-$HOME/.local/state/anderton}/$store_key.md"

umask 077
rc=0
case $cmd in
  upsert)
    python3 -B "$py" upsert --db="$db" --role="$role" --root="$claim_root" --scope="$claim_scope" \
      --legacy-md="$legacy_md" --claim-id="$claim_id" ${forwarded[@]+"${forwarded[@]}"} 9>&- || rc=$?
    ;;
  close | ack-legacy)
    python3 -B "$py" "$cmd" --db="$db" --claim-id="$claim_id" ${forwarded[@]+"${forwarded[@]}"} 9>&- || rc=$?
    ;;
esac
exit "$rc"
