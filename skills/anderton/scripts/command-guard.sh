#!/usr/bin/env bash
# Cross-runtime PreToolUse command-guard entrypoint for Claude Code, Codex and agy.
#
# usage: command-guard.sh --runtime claude|codex|agy
#
# Reads $CLAUDE_CONFIG_DIR/anderton/guards.json (default $HOME/.claude/anderton/guards.json).
# Missing config: fast no-op (empty stdout + exit 0 for claude; {} + exit 0 for codex and agy).
# Present config: delegates to command_guard.py and fails closed if python3 or the guard crashes.
# Never emits an approval decision. Portable to macOS's bash 3.2 and BSD userland.

# An inherited SHELLOPTS can enable errexit/nounset/pipefail and abort before emitting a deny.
set +o errexit +o pipefail +o nounset

runtime=""
case ${1:-} in
  --runtime)
    runtime=${2:-}
    [ $# -eq 2 ] || runtime=""
    ;;
  --runtime=*)
    runtime=${1#--runtime=}
    [ $# -eq 1 ] || runtime=""
    ;;
esac

case $runtime in
  claude | codex | agy) ;;
  *)
    echo "usage: command-guard.sh --runtime claude|codex|agy" >&2
    exit 2
    ;;
esac

pass_through() {
  case $runtime in
    codex | agy) printf '{}\n' ;;
  esac
  exit 0
}

fail_closed() {
  local reason=$1
  case $runtime in
    claude)
      printf '%s\n' "$reason" >&2
      exit 2
      ;;
    codex)
      printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$reason"
      exit 0
      ;;
    agy)
      printf '{"decision":"deny","reason":"%s"}\n' "$reason"
      exit 0
      ;;
  esac
}

# Fast no-op when no guards.json exists (not even a dangling symlink): zero Python startup overhead.
config_file="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/anderton/guards.json"
if [ ! -e "$config_file" ] && [ ! -L "$config_file" ]; then
  pass_through
fi

scripts_dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd -P) ||
  fail_closed "Anderton command guard failed closed: could not locate script directory."

guard_py="$scripts_dir/command_guard.py"
[ -f "$guard_py" ] ||
  fail_closed "Anderton command guard failed closed: command_guard.py is missing."

command -v python3 >/dev/null 2>&1 ||
  fail_closed "Anderton command guard failed closed: python3 is not on PATH."

out=$(mktemp "${TMPDIR:-/tmp}/anderton-guard.out.XXXXXX" 2>/dev/null) ||
  fail_closed "Anderton command guard failed closed: could not create temporary output file."
err=$(mktemp "${TMPDIR:-/tmp}/anderton-guard.err.XXXXXX" 2>/dev/null) || {
  rm -f "$out"
  fail_closed "Anderton command guard failed closed: could not create temporary error file."
}
trap 'rm -f "$out" "$err"' EXIT

python3 -B "$guard_py" --runtime "$runtime" >"$out" 2>"$err"
rc=$?

case $runtime in
  claude)
    if [ "$rc" -eq 0 ]; then
      exit 0
    elif [ "$rc" -eq 2 ]; then
      cat "$err" >&2
      exit 2
    else
      fail_closed "Anderton command guard failed closed: command_guard.py exited unexpectedly ($rc)."
    fi
    ;;
  codex | agy)
    if [ "$rc" -eq 0 ] && [ -s "$out" ]; then
      cat "$out"
      exit 0
    fi
    fail_closed "Anderton command guard failed closed: command_guard.py exited unexpectedly ($rc)."
    ;;
esac
