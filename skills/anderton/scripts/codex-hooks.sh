#!/usr/bin/env bash
# Registers or verifies the Anderton PreToolUse command-guard hook for Codex CLI.
#
# usage: codex-hooks.sh register
#        codex-hooks.sh check [--user-only]
#        codex-hooks.sh remove
#        codex-hooks.sh setup
#
# Codex loads plugin hooks natively from .codex-plugin/hooks.json when agent-anderton is installed via
# `codex plugin add`. For checkouts used without plugin install (or alongside an existing ~/.codex/hooks.json),
# `register` idempotently merges the command-guard PreToolUse entry into ${CODEX_HOME:-$HOME/.codex}/hooks.json
# without touching any other hook entries. `check` verifies either user hooks.json or an enabled plugin install.
# `setup` is for the operator to run: `register`, then in config.toml [features] hooks = true and the handoff directory
# (${ANDERTON_HANDOFF_DIR:-$HOME/.local/state/anderton}) in [sandbox_workspace_write] writable_roots. It changes nothing
# when config.toml is a symbolic link or cannot be edited without touching another setting.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd -P)
codex_home="${CODEX_HOME:-$HOME/.codex}"
# With a trailing "/" or "/.", -L would test the directory a link points to rather than the link.
while :; do
  case $codex_home in
    /) break ;;
    */) codex_home=${codex_home%/} ;;
    */.) codex_home=${codex_home%.} ;;
    *) break ;;
  esac
done
file="$codex_home/hooks.json"
config="$codex_home/config.toml"
guard_timeout=15

die() {
  echo "codex-hooks: $*" >&2
  exit 1
}

require_jq() {
  command -v jq >/dev/null 2>&1 || die "jq is required."
}

validate_checkout_guard() {
  local dir=$1
  [ -f "$dir/command-guard.sh" ] && [ -x "$dir/command-guard.sh" ] ||
    die "$dir/command-guard.sh is missing or not executable."
  [ -f "$dir/command_guard.py" ] ||
    die "$dir/command_guard.py is missing."
  [ "$(/bin/bash "$dir/command-guard.sh" --runtime codex < /dev/null 2>/dev/null)" = "{}" ] ||
    die "$dir/command-guard.sh --runtime codex did not answer {} on empty input."
}

guard_command() { # guard_command <scripts directory>
  case $1 in
    *"'"* | *"
"*) die "script path $1 may not contain a single quote or newline." ;;
  esac
  printf "bash '%s/command-guard.sh' --runtime codex" "$1"
}

# Read [features] hooks setting from config.toml: "true", "false", or "unset".
features_hooks_setting() {
  local cfg=$1
  [ -f "$cfg" ] || { echo unset; return 0; }
  awk '
    /^[[:space:]]*\[/ { in_feat = ($0 ~ /^[[:space:]]*\[features\][[:space:]]*(#.*)?$/); next }
    in_feat && /^[[:space:]]*hooks[[:space:]]*=/ {
      sub(/^[^=]*=[[:space:]]*/, "")
      sub(/[[:space:]]*(#.*)?$/, "")
      val = $0
    }
    END { if (val == "true" || val == "false") print val; else print "unset" }
  ' "$cfg" 2>/dev/null || echo unset
}

# True when plugin id $2 is explicitly enabled in config.toml.
plugin_enabled_in_config() {
  local cfg=$1 plugin_id=$2
  [ -f "$cfg" ] || return 1
  awk -v id="$plugin_id" '
    /^[[:space:]]*\[/ {
      target = ("[plugins.\"" id "\"]")
      s = $0
      sub(/^[[:space:]]*/, "", s)
      sub(/[[:space:]]*(#.*)?$/, "", s)
      in_p = (s == target)
      next
    }
    in_p && /^[[:space:]]*enabled[[:space:]]*=[[:space:]]*true([[:space:]]*(#.*)?)$/ { found = 1 }
    in_p && /^[[:space:]]*enabled[[:space:]]*=[[:space:]]*false([[:space:]]*(#.*)?)$/ { found = 0 }
    END { exit !found }
  ' "$cfg" 2>/dev/null
}

# Extract the command-guard.sh path from a command string if it runs Anderton's command-guard.sh --runtime codex.
extract_guard_path() {
  local cmd=$1 path=""
  case $cmd in
    "bash '"*"/skills/anderton/scripts/command-guard.sh' --runtime codex")
      path=${cmd%\' --runtime codex}
      path=${path#bash \'}
      ;;
    'bash "'*'/skills/anderton/scripts/command-guard.sh" --runtime codex')
      path=${cmd%\" --runtime codex}
      path=${path#bash \"}
      ;;
    "bash "*"/skills/anderton/scripts/command-guard.sh --runtime codex")
      path=${cmd% --runtime codex}
      path=${path#bash }
      ;;
    *) return 1 ;;
  esac
  case $path in
    */skills/anderton/scripts/command-guard.sh) printf '%s\n' "$path"; return 0 ;;
    *) return 1 ;;
  esac
}

# jq filter matching only Anderton's command-guard.sh under skills/anderton/scripts/, never similarly named hooks.
is_guard_handler_jq='(.type == "command") and ((.command | type) == "string") and
  (.command | test("^bash (?:(\u0027[^\u0027\\n]*/skills/anderton/scripts/command-guard\\.sh\u0027)|(\"[^\"\\n]*/skills/anderton/scripts/command-guard\\.sh\")|([^ \\t\u0027\"\\n]*/skills/anderton/scripts/command-guard\\.sh)) --runtime codex$"))'

# jq filter for a PreToolUse group whose matcher permits shell tool calls (absent/empty, wildcard "*", or matches Bash).
# shellcheck disable=SC2016 # jq expands $m.
compatible_matcher_jq='((has("matcher") | not) or .matcher == null or .matcher == "" or .matcher == "*" or
  ((.matcher | type) == "string" and (.matcher as $m | try ("Bash" | test($m)) catch false)))'

read_existing_hooks() {
  [ ! -L "$codex_home" ] || die "$codex_home is a symbolic link; codex-hooks will not write through it."
  [ ! -L "$file" ] || die "$file is a symbolic link; codex-hooks will not write through it."
  if [ ! -e "$file" ]; then
    printf '{"hooks":{}}\n'
    return 0
  fi
  [ -f "$file" ] || die "$file is not a regular file."
  jq -cse '
    if length != 1 then error("there must be one JSON value") else .[0] end |
    if type != "object" then error("top-level value must be an object")
    elif has("hooks") and (.hooks | type) != "object" then error("hooks must be an object")
    elif (.hooks // {}) | has("PreToolUse") and (.PreToolUse | type) != "array" then error("hooks.PreToolUse must be an array")
    elif any(.hooks.PreToolUse[]?; type != "object" or
      (has("hooks") and ((.hooks | type) != "array" or any(.hooks[]; type != "object"))))
      then error("hooks.PreToolUse must hold objects whose hooks are arrays of objects")
    else . end
  ' "$file" 2>/dev/null || die "$file is not valid Codex hooks.json."
}

register() {
  [ $# -eq 0 ] || die "usage: codex-hooks.sh register"
  require_jq
  validate_checkout_guard "$scripts_dir"

  local cmd current exact_count total_count updated tmp feat
  cmd=$(guard_command "$scripts_dir")
  mkdir -p "$codex_home" || die "could not create $codex_home."
  current=$(read_existing_hooks)

  total_count=$(printf '%s' "$current" | jq -r "[.hooks.PreToolUse[]?.hooks[]? | select($is_guard_handler_jq)] | length")
  exact_count=$(printf '%s' "$current" | jq -r --arg cmd "$cmd" --argjson t "$guard_timeout" \
    "[.hooks.PreToolUse[]? | select($compatible_matcher_jq) | .hooks[]? | select(.type == \"command\" and .command == \$cmd and .timeout == \$t)] | length")

  if [ -f "$file" ] && [ "$total_count" = 1 ] && [ "$exact_count" = 1 ]; then
    echo "The Anderton Codex command guard is already registered in $file."
  else
    updated=$(printf '%s' "$current" | jq --arg cmd "$cmd" --argjson t "$guard_timeout" "
      .hooks = (.hooks // {})
      | .hooks.PreToolUse = (
          [(.hooks.PreToolUse // [])[] |
            if (.hooks | type) == \"array\" then
              .hooks |= map(select(($is_guard_handler_jq) | not))
              | if (.hooks | length) > 0 then . else empty end
            else . end
          ]
          + [{hooks: [{type: \"command\", command: \$cmd, timeout: \$t}]}]
        )
    ")
    tmp=$(mktemp "$codex_home/.hooks.json.XXXXXX") || die "could not write in $codex_home."
    printf '%s\n' "$updated" > "$tmp"
    mv -f "$tmp" "$file"
    echo "Registered the Anderton Codex command guard ($scripts_dir/command-guard.sh) in $file."
  fi

  feat=$(features_hooks_setting "$config")
  if [ "$feat" != true ]; then
    echo "Note: enable hooks in $config ([features] hooks = true) and approve hook trust when Codex prompts."
  fi
}

setup() {
  [ $# -eq 0 ] || die "usage: codex-hooks.sh setup"
  local handoff_dir=${ANDERTON_HANDOFF_DIR:-$HOME/.local/state/anderton}
  # What register would refuse is refused before config.toml changes; codex_config.py makes the handoff directory before
  # it writes.
  require_jq
  validate_checkout_guard "$scripts_dir"
  guard_command "$scripts_dir" >/dev/null
  read_existing_hooks >/dev/null
  mkdir -p "$codex_home" || die "could not create $codex_home."
  python3 -B "$scripts_dir/codex_config.py" setup "$config" "$handoff_dir" || exit 1
  register
  echo "Restart Codex to load these, and approve hook trust when it prompts."
}

remove_hook() {
  [ $# -eq 0 ] || die "usage: codex-hooks.sh remove"
  require_jq
  [ ! -L "$file" ] || die "$file is a symbolic link; codex-hooks will not modify it."
  if [ ! -e "$file" ]; then
    echo "No $file present; nothing to remove."
    return 0
  fi
  local current total_count updated tmp
  current=$(read_existing_hooks)
  total_count=$(printf '%s' "$current" | jq -r "[.hooks.PreToolUse[]?.hooks[]? | select($is_guard_handler_jq)] | length")
  if [ "$total_count" = 0 ]; then
    echo "No Anderton command-guard entry found in $file; nothing to remove."
    return 0
  fi
  updated=$(printf '%s' "$current" | jq "
    .hooks.PreToolUse = [(.hooks.PreToolUse // [])[] |
      if (.hooks | type) == \"array\" then
        .hooks |= map(select(($is_guard_handler_jq) | not))
        | if (.hooks | length) > 0 then . else empty end
      else . end
    ]
    | if (.hooks.PreToolUse | length) == 0 then del(.hooks.PreToolUse) else . end
  ")
  tmp=$(mktemp "$codex_home/.hooks.json.XXXXXX") || die "could not write in $codex_home."
  printf '%s\n' "$updated" > "$tmp"
  mv -f "$tmp" "$file"
  echo "Removed the Anderton Codex command guard from $file."
}

check() {
  local user_only=""
  while [ $# -gt 0 ]; do
    case $1 in
      --user-only) user_only=1; shift ;;
      *) die "usage: codex-hooks.sh check [--user-only]" ;;
    esac
  done
  require_jq

  local feat current cmd script_path dir manifest plugin_root found_user=""
  feat=$(features_hooks_setting "$config")
  if [ "$feat" = false ]; then
    die "$config sets [features] hooks = false; enable hooks = true so Codex runs PreToolUse hooks."
  fi

  if [ -e "$file" ] || [ -L "$file" ]; then
    current=$(read_existing_hooks)
    cmd=$(printf '%s' "$current" | jq -r "[.hooks.PreToolUse[]? | select($compatible_matcher_jq) | .hooks[]? | select($is_guard_handler_jq) | .command] | first // empty")
    if [ -n "$cmd" ]; then
      script_path=$(extract_guard_path "$cmd") || die "$file has an unrecognized command-guard entry: $cmd"
      dir=$(dirname "$script_path")
      validate_checkout_guard "$dir"
      found_user=1
      echo "The Anderton Codex command guard is configured in $file: $script_path (runtime dispatch also requires hook trust in Codex)."
    elif printf '%s' "$current" | jq -e "[.hooks.PreToolUse[]?.hooks[]? | select($is_guard_handler_jq)] | length > 0" >/dev/null 2>&1; then
      die "$file registers command-guard.sh under a PreToolUse matcher that does not cover shell tools; repair it with: $scripts_dir/codex-hooks.sh register"
    fi
  fi

  if [ -n "$found_user" ]; then
    return 0
  fi

  if [ -z "$user_only" ] && [ -d "$codex_home/plugins/cache" ]; then
    for manifest in "$codex_home"/plugins/cache/*/agent-anderton/*/.codex-plugin/hooks.json; do
      [ -f "$manifest" ] || continue
      plugin_root=$(cd "$(dirname "$manifest")/.." && pwd -P)
      # Derive marketplace name from cache/<marketplace>/<plugin>/<version>.
      local mkt_name
      mkt_name=$(basename "$(dirname "$(dirname "$plugin_root")")")
      if ! plugin_enabled_in_config "$config" "agent-anderton@$mkt_name"; then
        continue
      fi
      if jq -e "[.hooks.PreToolUse[]? | select($compatible_matcher_jq) | .hooks[]? | select($is_guard_handler_jq)] | length > 0" "$manifest" >/dev/null 2>&1; then
        validate_checkout_guard "$plugin_root/skills/anderton/scripts"
        echo "The Anderton Codex command guard is configured via enabled Codex plugin agent-anderton@$mkt_name: $manifest (runtime dispatch also requires hook trust in Codex)."
        return 0
      fi
    done
  fi

  die "Anderton Codex command guard is not registered in $file${user_only:+ (checked user hooks only)} or an enabled Codex plugin. Run: $scripts_dir/codex-hooks.sh register (or install the Codex plugin via codex plugin add agent-anderton@agent-anderton)."
}

case ${1:-} in
  register) shift; register "$@" ;;
  check) shift; check "$@" ;;
  remove) shift; remove_hook "$@" ;;
  setup) shift; setup "$@" ;;
  *) echo "usage: codex-hooks.sh register | check [--user-only] | remove | setup" >&2; exit 2 ;;
esac
