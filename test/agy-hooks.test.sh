#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # check runs its eval strings later, so they must not expand here, and they read what is set for them
# agy-hooks.sh against a throwaway home and a stand-in bootstrap checkout: what register writes, in either order with
# herdr's antigravity-cli integration, and what check refuses.
# Runs under macOS's bash 3.2 as well as Linux: bash test/agy-hooks.test.sh
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/agy-hooks-test.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT
failures=0
check() { # check <description> <command...>
  local description=$1
  shift
  if "$@"; then echo "ok   $description"; else echo "FAIL $description"; failures=$((failures + 1)); fi
}
contains() { case $out in *"$1"*) return 0 ;; *) return 1 ;; esac; }

# A bootstrap checkout whose guard records how it was called, and a bun for check to find.
guard="$work/bootstrap"
mkdir -p "$guard/plugins/workflow-agents/hooks" "$work/bin"
cat > "$guard/plugins/workflow-agents/hooks/agy-guard.sh" <<'GUARD'
#!/usr/bin/env bash
printf '%s|merge=%s|secrets=%s|dev=%s:%s|lab=%s:%s\n' "$*" "$BOOTSTRAP_MERGE_SCOPE_FILE" "$BOOTSTRAP_RESPONSE_SECRETS_FILE" \
  "${BOOTSTRAP_DEV_SCOPE_FILE+set}" "${BOOTSTRAP_DEV_SCOPE_FILE:-}" "${BOOTSTRAP_LAB_SCOPE_FILE+set}" "${BOOTSTRAP_LAB_SCOPE_FILE:-}"
GUARD
printf 'export const WATCHDOG_SECONDS = 3630;\n' > "$guard/plugins/workflow-agents/hooks/agy-supervisor.ts"
printf '#!/bin/sh\nexit 0\n' > "$work/bin/bun"
chmod +x "$work/bin/bun"
home="$work/home"
config="$home/.gemini/config"
file="$config/hooks.json"
mkdir -p "$config"
key=agent-anderton-agy-guard
inbox=agent-anderton-agy-inbox

hooks() { # hooks <args...>: agy-hooks.sh as the worker user; sets $out and $status
  set +e
  out=$(env HOME="$home" PATH="$work/bin:/usr/bin:/bin" "$scripts/agy-hooks.sh" "$@" 2>&1)
  status=$?
  set -e
}
# What herdr integration install antigravity-cli does: writes its hook script, then rewrites hooks.json, pretty-printed
# and 0644, with its entry merged in. It cannot write a read-only hooks.json and stops there, with the script written.
herdr_install() {
  mkdir -p "$config/hooks"
  printf '#!/bin/sh\nprintf "{}"\n' > "$config/hooks/herdr-agent-state.sh"
  chmod 0755 "$config/hooks/herdr-agent-state.sh"
  [ -w "$file" ] || [ ! -e "$file" ] || { echo "Permission denied (os error 13)"; return 1; }
  jq --arg command "bash '$config/hooks/herdr-agent-state.sh' session" \
    '. + {herdr: {PreInvocation: [{command: $command, timeout: 10, type: "command"}]}}' "$file" > "$file.herdr"
  mv -f "$file.herdr" "$file"
  chmod 0644 "$file"
}
# shellcheck disable=SC2012 # the mode string, which ls prints alike on both systems
perms() { ls -l "$file" | cut -c1-10; }

printf '{}' > "$file"
hooks register --guard "$guard"
check "register refuses before agy has set up its configuration" eval '[ "$status" -eq 1 ] && contains "run agy once and sign in"'
: > "$config/.migrated"
hooks register --guard "$guard"
check "register writes the guard's entry and the Anderton inbox's alone" eval '[ "$status" -eq 0 ] && [ "$(jq -c "keys" "$file")" = "[\"$key\",\"$inbox\"]" ]'
check "with agy's hook timeout" [ "$(jq -r --arg k "$key" '.[$k].PreToolUse[0].hooks[0].timeout' "$file")" = 3660 ]
check "the inbox's entry runs watch.sh --agy-stop on Stop, --agy-timer-gate on schedule, and command-guard.sh on run_command" \
  [ "$(jq -c --arg k "$inbox" '.[$k]' "$file")" = "{\"Stop\":[{\"type\":\"command\",\"command\":\"/bin/bash $(cd "$scripts" && pwd -P)/watch.sh --agy-stop\",\"timeout\":10}],\"PreToolUse\":[{\"matcher\":\"schedule\",\"hooks\":[{\"type\":\"command\",\"command\":\"/bin/bash $(cd "$scripts" && pwd -P)/watch.sh --agy-timer-gate\",\"timeout\":10}]},{\"matcher\":\"run_command\",\"hooks\":[{\"type\":\"command\",\"command\":\"/bin/bash $(cd "$scripts" && pwd -P)/command-guard.sh --runtime agy\",\"timeout\":15}]}]}" ]
check "and leaves the file read-only" [ "$(perms)" = "-r--r--r--" ]
hooks check
check "check accepts it" eval '[ "$status" -eq 0 ] && contains "$guard/plugins/workflow-agents/hooks/agy-guard.sh"'
hooks check --require-timer-gate
check "check --require-timer-gate accepts a full registration with PreToolUse schedule hook" [ "$status" -eq 0 ]
hooks check --require-command-guard
check "check --require-command-guard accepts a full registration with PreToolUse run_command hook" [ "$status" -eq 0 ]
before=$(cksum < "$file")
hooks register --guard "$guard"
check "registering again changes nothing" eval '[ "$status" -eq 0 ] && contains "already registered" && [ "$(cksum < "$file")" = "$before" ]'

# The command reaches the guard, with its policy files and empty dev and lab scopes, whether agy runs it through a shell
# or splits it on spaces.
command=$(jq -r --arg k "$key" '.[$k].PreToolUse[0].hooks[0].command' "$file")
want="PreToolUse|merge=$guard/merge-scope.local.json|secrets=$guard/response-secrets.local.json|dev=set:|lab=set:"
check "the hook command reaches the guard through a shell" [ "$(PATH=/usr/bin:/bin sh -c "$command")" = "$want" ]
read -r -a words <<<"$command"
check "and split on spaces" [ "$(PATH=/usr/bin:/bin "${words[@]}")" = "$want" ]

# herdr's integration installed after the lock: its install fails, then succeeds once the file is writable, and register
# locks the file again with herdr's entry kept.
set +e; herdr_out=$(herdr_install); herdr_status=$?; set -e
check "herdr's install cannot write the read-only registration" eval '[ "$herdr_status" -ne 0 ] && [ "$(jq -c "keys" "$file")" = "[\"$key\",\"$inbox\"]" ]'
hooks register --guard "$guard"
check "register says how to add herdr's entry it finds missing" eval '[ "$status" -eq 0 ] && contains "chmod u+w $file, then herdr integration install antigravity-cli"'
chmod u+w "$file"
herdr_install
herdr_entry=$(jq -c .herdr "$file")
hooks check
check "check refuses a writable registration" eval '[ "$status" -eq 1 ] && contains "is writable"'
hooks register --guard "$guard"
check "register keeps herdr's entry next to the guard's" eval '[ "$status" -eq 0 ] && [ "$(jq -c .herdr "$file")" = "$herdr_entry" ] &&
  [ "$(jq -c "keys" "$file")" = "[\"$key\",\"$inbox\",\"herdr\"]" ]'
check "and locks the file again" [ "$(perms)" = "-r--r--r--" ]
hooks check
check "check accepts the guard's entry with herdr's" [ "$status" -eq 0 ]

# herdr's integration first, over an earlier guard registration: register replaces that entry and keeps herdr's.
chmod u+w "$file"
jq -nc --arg k "$key" '{($k): {PreToolUse: [{matcher: "*", hooks: [{type: "command", command: "/example/libexec/agy-guard-hook PreToolUse", timeout: 3660}]}]}}' > "$file"
herdr_install
hooks register --guard "$guard"
check "register replaces an earlier guard entry, keeping herdr's" eval '[ "$status" -eq 0 ] && [ "$(jq -c .herdr "$file")" = "$herdr_entry" ] &&
  [ "$(jq -r --arg k "$key" ".[\$k].PreToolUse[0].hooks[0].command" "$file")" = "$command" ] && [ "$(perms)" = "-r--r--r--" ]'

# Hooks of anyone else stay until the operator says to drop them.
chmod u+w "$file"
jq -c '. + {example: {PreToolUse: []}}' "$file" > "$file.tmp" && mv -f "$file.tmp" "$file"
hooks register --guard "$guard"
check "register refuses a registration holding other hooks" eval '[ "$status" -eq 1 ] && contains "holds other hooks (example)"'
hooks register --guard "$guard" --replace
check "and drops them with --replace" eval '[ "$status" -eq 0 ] && [ "$(jq -c "keys" "$file")" = "[\"$key\",\"$inbox\",\"herdr\"]" ]'
# A registration from before the inbox's Stop hook is still the guard's; one whose inbox entry register did not write
# is not.
rewrite() { # rewrite <jq filter>: hooks.json rewritten, read-only again
  chmod u+w "$file"
  jq -c --arg k "$inbox" "$1" "$file" > "$file.tmp" && mv -f "$file.tmp" "$file"
  chmod 0444 "$file"
}
rewrite 'del(.[$k])'
hooks check
check "check accepts a registration from before the inbox's Stop hook" [ "$status" -eq 0 ]
hooks check --require-timer-gate
check "check --require-timer-gate refuses a registration missing the inbox entry" eval '[ "$status" -eq 1 ] && contains "required for a probed agy role" && contains "agy-hooks.sh register --guard"'
hooks check --require-command-guard
check "check --require-command-guard refuses a registration missing the inbox entry" eval '[ "$status" -eq 1 ] && contains "run_command command-guard" && contains "agy-hooks.sh register --guard"'
rewrite ". + {(\$k): {Stop: [{type: \"command\", command: \"/bin/bash $(cd "$scripts" && pwd -P)/watch.sh --agy-stop\", timeout: 10}]}}"
hooks check
check "check accepts a legacy Stop-only inbox registration from before --agy-timer-gate" [ "$status" -eq 0 ]
hooks check --require-timer-gate
check "check --require-timer-gate refuses a legacy Stop-only inbox registration with upgrade instructions" eval '[ "$status" -eq 1 ] && contains "schedule timer-gate PreToolUse hook" && contains "agy-hooks.sh register --guard"'
hooks check --require-command-guard
check "check --require-command-guard refuses a legacy Stop-only inbox registration" eval '[ "$status" -eq 1 ] && contains "run_command command-guard PreToolUse hook"'
rewrite ". + {(\$k): {Stop: [{type: \"command\", command: \"/bin/bash $(cd "$scripts" && pwd -P)/watch.sh --agy-stop\", timeout: 10}], PreToolUse: [{matcher: \"schedule\", hooks: [{type: \"command\", command: \"/bin/bash $(cd "$scripts" && pwd -P)/watch.sh --agy-timer-gate\", timeout: 10}]}]}}"
hooks check
check "check accepts a legacy timer-only inbox registration from before command-guard" [ "$status" -eq 0 ]
hooks check --require-command-guard
check "check --require-command-guard refuses a legacy timer-only inbox registration with upgrade instructions" eval '[ "$status" -eq 1 ] && contains "run_command command-guard PreToolUse hook" && contains "agy-hooks.sh register --guard"'
mkdir -p "$work/broken-guard/scripts"
printf '#!/usr/bin/env bash\nprintf "{}\\n"\n' > "$work/broken-guard/scripts/watch.sh"
printf '#!/usr/bin/env bash\nexit 1\n' > "$work/broken-guard/scripts/command-guard.sh"
: > "$work/broken-guard/scripts/command_guard.py"
chmod +x "$work/broken-guard/scripts/watch.sh" "$work/broken-guard/scripts/command-guard.sh"
rewrite ". + {(\$k): {Stop: [{type: \"command\", command: \"/bin/bash $work/broken-guard/scripts/watch.sh --agy-stop\", timeout: 10}], PreToolUse: [{matcher: \"schedule\", hooks: [{type: \"command\", command: \"/bin/bash $work/broken-guard/scripts/watch.sh --agy-timer-gate\", timeout: 10}]}, {matcher: \"run_command\", hooks: [{type: \"command\", command: \"/bin/bash $work/broken-guard/scripts/command-guard.sh --runtime agy\", timeout: 15}]}]}}"
hooks check
check "and refuses a run_command hook whose command-guard.sh does not answer {}" eval '[ "$status" -eq 1 ] && contains "does not answer as agy'"'"'s PreToolUse hook"'
rewrite '. + {($k): {Stop: [{type: "command", command: "/bin/bash /example/watch.sh --agy-stop --example", timeout: 10}]}}'
hooks check
check "and refuses an inbox entry register did not write" eval '[ "$status" -eq 1 ] && contains "$inbox entry other than"'
rewrite ". + {(\$k): {Stop: [{type: \"command\", command: \"/bin/bash $(cd "$scripts" && pwd -P)/watch.sh --agy-stop\", timeout: 10}], PreToolUse: [{matcher: \"*\", hooks: [{type: \"command\", command: \"/bin/bash $(cd "$scripts" && pwd -P)/watch.sh --agy-timer-gate\", timeout: 10}]}]}}"
hooks check
check "and refuses a tampered PreToolUse matcher in the inbox entry" eval '[ "$status" -eq 1 ] && contains "$inbox entry other than"'
mkdir -p "$work/older/scripts"
printf '#!/usr/bin/env bash\ncat > /dev/null\nexit 0\n' > "$work/older/scripts/watch.sh"
rewrite ". + {(\$k): {Stop: [{type: \"command\", command: \"/bin/bash $work/older/scripts/watch.sh --agy-stop\", timeout: 10}]}}"
hooks check
check "and one whose watch.sh does not answer as agy's Stop hook, as an older checkout's does not" eval '[ "$status" -eq 1 ] &&
  contains "does not answer as agy'"'"'s Stop hook"'
hooks register --guard "$guard"
cp -R "$guard" "$work/a guard"
hooks register --guard "$work/a guard"
check "register refuses a guard path agy would split" eval '[ "$status" -eq 1 ] && contains "may hold only"'

refused() { # refused <description> <text> [check args...]
  local description=$1 text=$2
  shift 2
  hooks check "$@"
  check "$description" eval "[ \"\$status\" -eq 1 ] && contains \"$text\""
}
saved=$(cat "$file")
restore() { chmod u+w "$file" 2>/dev/null || true; rm -f "$file"; printf '%s' "$saved" > "$file"; chmod 0444 "$file"; }
chmod u+w "$file"; jq -c '. + {example: {PreToolUse: []}}' "$file" > "$file.tmp" && mv -f "$file.tmp" "$file"; chmod 0444 "$file"
refused "check refuses any other hook" "other than the guard's and herdr's"
restore
chmod u+w "$file"; jq -c --arg k "$key" '.[$k].enabled = false' "$file" > "$file.tmp" && mv -f "$file.tmp" "$file"; chmod 0444 "$file"
refused "check refuses a guard entry that differs from register's" "does not register the agy guard"
restore
chmod u+w "$file"; jq -c '.herdr.PreInvocation[0].command = "bash /example/other.sh session"' "$file" > "$file.tmp" && mv -f "$file.tmp" "$file"; chmod 0444 "$file"
refused "check refuses a herdr entry herdr does not write" "herdr entry other than"
restore
# TermRover's agy notifications, as TermRover writes them for a home: check accepts exactly that block, and register keeps
# it; any other termrover entry is refused, in hooks.json or in a workspace.
termrover_block() { # termrover_block <home>
  jq -c --arg h "$1" 'walk(if type == "string" then gsub("@HOME@"; $h) else . end)' <<'BLOCK'
{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"/bin/sh -c '[ -x \"@HOME@/.termrover/termrover-hook\" ] && \"@HOME@/.termrover/termrover-hook\" agy tool; exit 0'","timeout":10}]}],
 "PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"/bin/sh -c '[ -x \"@HOME@/.termrover/termrover-hook\" ] && \"@HOME@/.termrover/termrover-hook\" agy cancel; exit 0'","timeout":10}]}],
 "PreInvocation":[{"type":"command","command":"/bin/sh -c '[ -x \"@HOME@/.termrover/termrover-hook\" ] && \"@HOME@/.termrover/termrover-hook\" agy cancel; exit 0'","timeout":10}],
 "Stop":[{"type":"command","command":"/bin/sh -c '[ -x \"@HOME@/.termrover/termrover-hook\" ] && \"@HOME@/.termrover/termrover-hook\" agy stop; exit 0'","timeout":10}]}
BLOCK
}
tr_set() { # tr_set <jq filter on the block> [home]: the saved registration plus that termrover entry, read-only
  chmod u+w "$file"
  printf '%s' "$saved" | jq -c --argjson t "$(termrover_block "${2:-$home}")" ".termrover = (\$t | $1)" > "$file.tmp"
  mv -f "$file.tmp" "$file"
  chmod 0444 "$file"
}
tr_set .
hooks check
check "check accepts TermRover's agy notifications as TermRover writes them" [ "$status" -eq 0 ]
tr_block=$(termrover_block "$home")
chmod 0644 "$file"
hooks register --guard "$guard"
check "register keeps TermRover's entry as it is, and locks the file again" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -c .termrover "$file")" = "$tr_block" ] && [ "$(jq -c "keys" "$file")" = "[\"$key\",\"$inbox\",\"herdr\",\"termrover\"]" ] &&
  [ "$(perms)" = "-r--r--r--" ]'
hooks check
check "and check accepts what register wrote" [ "$status" -eq 0 ]
tr_refused() { # tr_refused <what> <jq filter on the block> [home]
  tr_set "$2" "${3:-}"
  refused "check refuses TermRover's entry with $1" "termrover entry other than"
}
tr_refused "another command" '.PreToolUse[0].hooks[0].command |= sub("; exit 0"; "; id; exit 0")'
tr_refused "a wrapper that passes on the hook's exit status" '.Stop[0].command |= sub("; exit 0"; "")'
tr_refused "a wrapper that exits 1" '.PreInvocation[0].command |= sub("exit 0"; "exit 1")'
tr_refused "an extra event" '. + {SessionStart: .PreInvocation}'
tr_refused "an extra field" '.PreToolUse[0].hooks[0].async = true'
tr_refused "an extra handler" '.PostToolUse[0].hooks += .PostToolUse[0].hooks'
tr_refused "a missing event" 'del(.PostToolUse)'
tr_refused "a longer timeout" '.Stop[0].timeout = 3600'
tr_refused "another home's hook" . /elsewhere
tr_set '. + {enabled: true}'
chmod 0644 "$file"
hooks register --guard "$guard"
check "register refuses any other termrover entry" eval '[ "$status" -eq 1 ] && contains "holds other hooks (termrover)"'
hooks register --guard "$guard" --replace
check "and drops it with --replace" eval '[ "$status" -eq 0 ] && [ "$(jq -c "keys" "$file")" = "[\"$key\",\"$inbox\",\"herdr\"]" ]'
restore
# The memory hooks, as their installer writes them for a home, under either key: check accepts exactly that block with its
# programs in place, and register keeps it; any other is refused, in hooks.json or in a workspace.
memory_block() { # memory_block <home>
  jq -c --arg h "$1" 'walk(if type == "string" then gsub("@HOME@"; $h) else . end)' <<'BLOCK'
{"SessionStart":[{"type":"command","command":"@HOME@/.local/bin/memory-context --runtime agy","timeout":10}],
 "PreToolUse":[{"matcher":"write_file|edit_file|write_to_file|replace_file_content|multi_replace_file_content|sed_file|notebook_edit",
   "hooks":[{"type":"command","command":"@HOME@/.local/bin/memory-write-guard --runtime agy","timeout":10}]}]}
BLOCK
}
memory_set() { # memory_set <key> <jq filter on the block> [home]: the saved registration plus that entry, read-only
  chmod u+w "$file"
  printf '%s' "$saved" | jq -c --arg k "$1" --argjson m "$(memory_block "${3:-$home}")" ".[\$k] = (\$m | $2)" > "$file.tmp"
  mv -f "$file.tmp" "$file"
  chmod 0444 "$file"
}
mkdir -p "$home/.local/bin"
printf '#!/bin/sh\nexit 0\n' > "$home/.local/bin/memory-context"
chmod 0755 "$home/.local/bin/memory-context"
memory_set agent-memory .
refused "check refuses memory hooks whose write guard is missing" "memory-write-guard, which is missing or not executable"
cp "$home/.local/bin/memory-context" "$home/.local/bin/memory-write-guard"
for memory in agent-memory host-memory; do
  memory_set "$memory" .
  hooks check
  check "check accepts the $memory hooks as their installer writes them" [ "$status" -eq 0 ]
  chmod 0644 "$file"
  hooks register --guard "$guard"
  check "register keeps the $memory entry as it is, and locks the file again" eval '[ "$status" -eq 0 ] &&
    [ "$(jq -c --arg k "$memory" ".[\$k]" "$file")" = "$(memory_block "$home")" ] && [ "$(jq "length" "$file")" = 4 ] && [ "$(perms)" = "-r--r--r--" ]'
  before=$(cksum < "$file")
  hooks register --guard "$guard"
  check "registering again with $memory changes nothing" eval '[ "$status" -eq 0 ] && contains "already registered" && [ "$(cksum < "$file")" = "$before" ]'
  hooks check
  check "and check accepts what register wrote with $memory" [ "$status" -eq 0 ]
  while IFS='|' read -r what filter; do
    memory_set "$memory" "$filter"
    refused "check refuses the $memory entry with $what" "$memory entry other than"
  done <<'TAMPERED'
another session-start command|.SessionStart[0].command = "/bin/sh -c id"
a command appended to the context hook|.SessionStart[0].command += "; id"
another write guard|.PreToolUse[0].hooks[0].command = "/usr/bin/true --runtime agy"
its programs in another directory|.SessionStart[0].command = "/example/bin/memory-context --runtime agy"
an extra handler|.SessionStart += [{type: "command", command: "id", timeout: 10}]
an extra event|. + {Stop: .SessionStart}
an extra field|.PreToolUse[0].hooks[0].async = true
a matcher that covers fewer tools|.PreToolUse[0].matcher = "write_file"
no write guard|del(.PreToolUse)
a longer timeout|.PreToolUse[0].hooks[0].timeout = 3600
a session start wrapped in a matcher group|.SessionStart = [{matcher: "*", hooks: .SessionStart}]
TAMPERED
  memory_set "$memory" . /elsewhere
  refused "check refuses another home's $memory entry" "$memory entry other than"
  memory_set "$memory" '.SessionStart[0].command = "id"'
  chmod 0644 "$file"
  hooks register --guard "$guard"
  check "register refuses any other $memory entry" eval '[ "$status" -eq 1 ] && contains "holds other hooks ($memory)"'
  hooks register --guard "$guard" --replace
  check "and drops that $memory entry with --replace" eval '[ "$status" -eq 0 ] && [ "$(jq -c "keys" "$file")" = "[\"$key\",\"$inbox\",\"herdr\"]" ]'
done
restore
# A home agy would split on its space makes the matching command another program.
shome="$work/s home"
mkdir -p "$shome/.gemini/config" "$shome/.local/bin"
cp "$home/.local/bin/memory-context" "$home/.local/bin/memory-write-guard" "$shome/.local/bin/"
printf '%s' "$saved" | jq -c --argjson m "$(memory_block "$shome")" 'del(.herdr) + {"agent-memory": $m}' > "$shome/.gemini/config/hooks.json"
chmod 0444 "$shome/.gemini/config/hooks.json"
set +e
out=$(env HOME="$shome" PATH="$work/bin:/usr/bin:/bin" "$scripts/agy-hooks.sh" check 2>&1)
status=$?
set -e
check "check refuses memory hooks for a home whose path holds a space" eval '[ "$status" -eq 1 ] && contains "agent-memory entry other than"'
# A home whose path holds a quote would make the sh -c string another program, though it matched.
qhome="$work/q\"home"
mkdir -p "$qhome/.gemini/config"
printf '%s' "$saved" | jq -c --argjson t "$(termrover_block "$qhome")" 'del(.herdr) + {termrover: $t}' > "$qhome/.gemini/config/hooks.json"
chmod 0444 "$qhome/.gemini/config/hooks.json"
set +e
out=$(env HOME="$qhome" PATH="$work/bin:/usr/bin:/bin" "$scripts/agy-hooks.sh" check 2>&1)
status=$?
set -e
check "check refuses TermRover's entry for a home whose path holds a quote" eval '[ "$status" -eq 1 ] && contains "termrover entry other than"'
# jq reads a path that is not valid UTF-8 as another path. macOS cannot make one, so this runs where the file system can.
bhome="$work/b$(printf '\377')home"
if mkdir -p "$bhome/.gemini/config" 2>/dev/null; then
  printf '%s' "$saved" | jq -c --argjson t "$(termrover_block "$bhome")" 'del(.herdr) + {termrover: $t}' > "$bhome/.gemini/config/hooks.json"
  chmod 0444 "$bhome/.gemini/config/hooks.json"
  set +e
  out=$(env HOME="$bhome" PATH="$work/bin:/usr/bin:/bin" "$scripts/agy-hooks.sh" check 2>&1)
  status=$?
  set -e
  check "check refuses TermRover's entry for a home whose path is not valid UTF-8" eval '[ "$status" -eq 1 ] && contains "termrover entry other than"'
fi
# agy skips a hooks.json holding two JSON values, guard and all.
chmod u+w "$file"; printf '%s%s' "$saved" "$saved" > "$file"; chmod 0444 "$file"
refused "check refuses a registration agy would skip, holding two JSON values" "is not JSON agy would load"
restore
# agy's parser refuses what jq accepts and normalizes, and then skips the whole file, guard included: a timeout that is
# not an integer literal, or a key written twice, even when its last value is TermRover's exact block.
tr_raw() { # tr_raw <sed expression>: the saved registration plus TermRover's exact block, rewritten as text, read-only
  tr_set .
  chmod u+w "$file"
  sed "$1" "$file" > "$file.tmp"
  mv -f "$file.tmp" "$file"
  chmod 0444 "$file"
}
tr_raw 's/"timeout":10}]}}$/"timeout":10.0}]}}/'
refused "check refuses TermRover's Stop timeout written 10.0, which agy will not decode as an integer" "is not JSON agy would load"
chmod 0644 "$file"
hooks register --guard "$guard"
check "and register will not keep it" eval '[ "$status" -eq 1 ] && contains "is not JSON agy would load"'
tr_raw 's/"timeout":10}]}}$/"timeout":1e1}]}}/'
refused "check refuses TermRover's Stop timeout written 1e1" "is not JSON agy would load"
tr_raw 's/^{/{"termrover":"x",/'
refused "check refuses a termrover key written twice, its last value TermRover's exact block" "a key appears twice"
restore
# A key named "" sorts before the guard, so agy runs its hook even on a call the guard denies.
tr_set '.'
chmod u+w "$file"
jq -c '. + {"": {PreToolUse: [{matcher: "*", hooks: [{type: "command", command: "/example/hook", timeout: 10}]}]}}' "$file" > "$file.tmp"
mv -f "$file.tmp" "$file"
chmod 0444 "$file"
refused "check refuses a hook named \"\" beside the guard and TermRover's block" "other than the guard's and herdr's"
chmod 0644 "$file"
hooks register --guard "$guard"
check "and register names it among the other hooks" eval '[ "$status" -eq 1 ] && contains "holds other hooks (\"\")"'
restore
# agy drops one leading byte-order mark before it parses, and refuses a second.
chmod u+w "$file"; { printf '\357\273\277'; printf '%s' "$saved"; } > "$file"; chmod 0444 "$file"
hooks check
check "check accepts a registration behind one byte-order mark, as agy does" [ "$status" -eq 0 ]
chmod u+w "$file"; { printf '\357\273\277\357\273\277'; printf '%s' "$saved"; } > "$file"; chmod 0444 "$file"
refused "and refuses one behind two" "is not JSON agy would load"
restore
tr_raw 's/agy stop;/agy stop\\udc00;/'
refused "check refuses TermRover's entry holding an unpaired surrogate escape" "unpaired surrogate"
restore
# The file is read once: a registration replaced between reads is either what was checked or not used. Here python3
# swaps a file of two JSON values, which agy would skip, for the saved registration as it starts.
real_python=$(command -v python3)
mkdir -p "$work/shim"
cat > "$work/shim/python3" <<'SHIM'
#!/bin/sh
# The python3 agy-hooks.sh runs: at its SWAP_AT-th run, before it reads or SWAP_AFTER it, SWAP_FROM replaces SWAP_TO, or
# SWAP_CHMOD's python code runs first.
n=$(( $(cat "$SWAP_COUNT" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$SWAP_COUNT"
swap() { [ "$n" != "${SWAP_AT:-1}" ] || [ ! -e "$SWAP_FROM" ] || mv -f "$SWAP_FROM" "$SWAP_TO"; }
[ "${SWAP_AFTER:-}" = 1 ] || swap
if [ -n "${SWAP_CHMOD:-}" ] && [ "$n" = "${SWAP_AT:-1}" ]; then
  # agy-hooks.sh runs python3 -I -c <script> <file>: the script runs after SWAP_CHMOD's code.
  out=$("$REAL_PYTHON" "$1" "$2" "$(cat "$SWAP_CHMOD")
$3" "$4")
else
  out=$("$REAL_PYTHON" "$@")
fi
status=$?
[ "${SWAP_AFTER:-}" != 1 ] || swap
printf '%s\n' "$out"
exit "$status"
SHIM
chmod +x "$work/shim/python3"
raced() { # raced <run> <before|after> <agy-hooks.sh args...>: $work/swap.json replaces hooks.json at python3's <run>-th run
  local at=$1 when=$2
  shift 2
  rm -f "$work/shim.count"
  set +e
  out=$(env HOME="$home" PATH="$work/shim:$work/bin:/usr/bin:/bin" REAL_PYTHON="$real_python" SWAP_COUNT="$work/shim.count" \
    SWAP_FROM="${swap_from:-$work/swap.json}" SWAP_TO="${swap_to:-$file}" SWAP_AT="$at" SWAP_AFTER="$([ "$when" = after ] && echo 1)" \
    SWAP_CHMOD="${swap_chmod:-}" "$scripts/agy-hooks.sh" "$@" 2>&1)
  status=$?
  set -e
}
chmod u+w "$file"; printf '%s%s' "$saved" "$saved" > "$file"; chmod 0644 "$file"
printf '%s' "$saved" > "$work/swap.json"
raced 1 before register --guard "$guard"
check "register writes back only what it checked, though the file changed while it read" eval '[ "$status" -eq 0 ] &&
  [ "$(jq -s length "$file")" = 1 ] && [ "$(jq -c "keys" "$file")" = "[\"$key\",\"$inbox\",\"herdr\"]" ]'
restore
# A registration already in place is left alone: a newer, read-only one that lands after the read is not overwritten
# from the older one.
printf '%s' "$saved" | jq -c --argjson t "$(termrover_block "$home")" '. + {termrover: $t}' > "$work/swap.json"
chmod 0444 "$work/swap.json"
newer=$(cat "$work/swap.json")
raced 1 after register --guard "$guard"
check "register leaves a newer read-only registration that landed after it read the file" eval '[ "$status" -eq 0 ] &&
  contains "already registered" && [ "$(cat "$file")" = "$newer" ]'
restore
# But one without the guard that lands after the read is no registration: register says so, and never that it is done.
printf '%s' "$saved" | jq -c --arg k "$key" 'del(.[$k])' > "$work/swap.json"
chmod 0444 "$work/swap.json"
raced 1 after register --guard "$guard"
check "register fails loudly when a read-only file without the guard replaced the registration after it read it" eval '[ "$status" -eq 1 ] &&
  contains "changed while register ran" && ! contains "already registered" && ! contains "Registered the agy guard"'
restore
# Whether the file is read-only comes from the same open as its content: a writable copy of the registration that lands
# just before register's last read fails, and so does check's reading of a writable file that a read-only one replaces.
printf '%s' "$saved" > "$work/swap.json"
chmod 0644 "$work/swap.json"
raced 2 before register --guard "$guard"
check "register fails when a writable copy of the registration lands just before its last read" eval '[ "$status" -eq 1 ] &&
  contains "changed while register ran" && ! contains "already registered"'
restore
chmod u+w "$file"
printf '%s' "$saved" | jq -c --arg k "$key" 'del(.[$k])' > "$work/swap.json"
chmod 0444 "$work/swap.json"
raced 1 after check
check "check refuses a writable registration read just before a read-only file without the guard replaced it" eval '[ "$status" -eq 1 ] &&
  contains "is writable"'
restore
# A file made writable between the first look at its mode and the read of its content is refused, not read as read-only.
cat > "$work/chmod-prelude.py" <<'PRELUDE'
import os, sys
first_fstat = os.fstat
seen = []
def chmod_after_first(descriptor):
    result = first_fstat(descriptor)
    if not seen:
        seen.append(descriptor)
        os.chmod(sys.argv[1], 0o644)
    return result
os.fstat = chmod_after_first
PRELUDE
swap_chmod="$work/chmod-prelude.py"
raced 1 before check
swap_chmod=""
check "check refuses a registration made writable while it was read" eval '[ "$status" -eq 1 ] && contains "changed while it was read"'
restore
# A registration that vanishes just before it is read is missing, not writable.
swap_from=$file swap_to="$work/gone.json"
raced 1 before check
check "check calls a registration that vanished just before its read missing" eval '[ "$status" -eq 1 ] && contains "is missing" && ! contains "is writable"'
restore
raced 2 before register --guard "$guard"
swap_from="" swap_to=""
check "and register one that vanished before its last read" eval '[ "$status" -eq 1 ] && contains "vanished while register ran"'
rm -f "$work/gone.json"
restore
mv "$file" "$work/hooks.real" && ln -s "$work/hooks.real" "$file"
refused "check refuses a linked registration" "symbolic link"
rm "$file" && mv "$work/hooks.real" "$file"
ln "$file" "$work/hooks.hardlink"
refused "check refuses a registration with another hard link" "has another hard link"
rm "$work/hooks.hardlink"
mv "$file" "$work/hooks.real" && mkfifo "$file"
refused "check refuses a registration that is not a regular file, without waiting on it" "is not a regular file"
rm "$file" && mv "$work/hooks.real" "$file"
mv "$guard/plugins/workflow-agents/hooks/agy-guard.sh" "$work/agy-guard.sh"
refused "check refuses a guard that is not there" "agy-guard.sh is missing"
mv "$work/agy-guard.sh" "$guard/plugins/workflow-agents/hooks/agy-guard.sh"
mv "$work/bin/bun" "$work/bun"
refused "check refuses without bun, which the guard runs" "bun is not on PATH"
mv "$work/bun" "$work/bin/bun"
printf '{"example":{"PreToolUse":[]}}' > "$home/.gemini/hooks.json"
refused "check refuses hooks in another global hook file agy loads" "defines hooks"
printf '{}' > "$home/.gemini/hooks.json"
mkdir -p "$work/wt/.agent"
jq -nc --arg k "$key" '{($k): {enabled: false}}' > "$work/wt/.agent/hooks.json"
refused "check refuses a workspace hooks.json that would override the guard" "could override" --workspace "$work/wt"
printf '{"termrover":{"enabled":false}}' > "$work/wt/.agent/hooks.json"
refused "and one that would replace TermRover's entry" "could override" --workspace "$work/wt"
for memory in agent-memory host-memory; do
  jq -nc --arg k "$memory" '{($k): {enabled: false}}' > "$work/wt/.agent/hooks.json"
  refused "and one that would replace the $memory entry" "could override" --workspace "$work/wt"
done
printf '{"agent-memory":{"enabled":false}} {}' > "$work/wt/.agent/hooks.json"
refused "and one that names an entry in the first of two JSON values" "could override" --workspace "$work/wt"
rm "$work/wt/.agent/hooks.json"
hooks check --workspace "$work/wt"
check "and accepts that workspace once it names neither entry" [ "$status" -eq 0 ]
odd="$work/one
two"
mkdir -p "$odd/.agents"
jq -nc --arg k "$key" '{($k): {enabled: false}}' > "$odd/.agents/hooks.json"
refused "check reads a workspace whose path holds a newline as one path" "could override" --workspace "$work/wt" --workspace "$odd"
mkdir -p "$work/closed/.agents"
chmod 000 "$work/closed/.agents"
refused "and refuses a workspace root it cannot read rather than read it as empty" "cannot read" --workspace "$work/closed"
chmod 755 "$work/closed/.agents"

# skill writes agy's /anderton: a short skill naming this checkout's SKILL.md and scripts by absolute path, since agy
# shows the model a skill's text but not where it lives.
skill_dir=$(cd "$scripts/.." && pwd -P)
wrapper="$config/skills/anderton/SKILL.md"
hooks skill
check "skill writes agy's /anderton, naming this checkout's SKILL.md and scripts by absolute path" eval '[ "$status" -eq 0 ] &&
  grep -qx "name: anderton" "$wrapper" &&
  grep -qxF "Read $skill_dir/SKILL.md in full and follow it. Its scripts are in $skill_dir/scripts: run each one by that absolute path." "$wrapper"'
before=$(cat "$wrapper")
hooks skill
check "once, however often it runs" eval '[ "$status" -eq 0 ] && [ "$(cat "$wrapper")" = "$before" ]'
sed "s|$skill_dir|/other/skills/anderton|g" "$wrapper" > "$work/wrapper.tmp"
mv "$work/wrapper.tmp" "$wrapper"
other=$(cat "$wrapper")
hooks skill
check "it refuses to replace another checkout's registration, naming it" eval '[ "$status" -ne 0 ] &&
  contains "names another checkout (/other/skills/anderton)" && [ "$(cat "$wrapper")" = "$other" ]'
hooks skill --remove
check "or to remove it" eval '[ "$status" -ne 0 ] && contains "names another checkout" && [ "$(cat "$wrapper")" = "$other" ]'
printf -- '---\nname: anderton\ndescription: Example.\n---\n\nExample skill.\n' > "$wrapper"
hooks skill
check "and an anderton skill it did not write" eval '[ "$status" -ne 0 ] && contains "agy-hooks.sh did not write" && grep -qx "Example skill." "$wrapper"'
rm -r "$config/skills/anderton"
# Registration takes one lock: an installer that waits on it sees what the one holding it wrote.
mkdir -p "$config/skills/.anderton-skill.lock"
echo $$ > "$config/skills/.anderton-skill.lock/pid"
( sleep 1
  mkdir -p "$config/skills/anderton"
  printf -- '---\nname: anderton\n---\n\n<!-- written by agent-anderton agy-hooks.sh skill for /racing/skills/anderton -->\n' > "$wrapper"
  rm -rf "$config/skills/.anderton-skill.lock" ) &
hooks skill
wait
check "an installer that waited on the lock sees the other's registration and leaves it" eval '[ "$status" -ne 0 ] &&
  contains "names another checkout (/racing/skills/anderton)" && grep -q "/racing/skills/anderton" "$wrapper"'
rm -r "$config/skills/anderton"
# The lock is let go of between the failed mkdir and the look at it: this mkdir fails once with no lock left there.
printf '#!/bin/sh\ncase "$*" in *.anderton-skill.lock) [ -e %q ] || { : > %q; exit 1; } ;; esac\nexec /bin/mkdir "$@"\n' \
  "$work/let-go" "$work/let-go" > "$work/bin/mkdir"
chmod +x "$work/bin/mkdir"
hooks skill
check "one that finds the lock let go of at that moment tries again" eval '[ "$status" -eq 0 ] && [ -e "$work/let-go" ] && [ -f "$wrapper" ]'
rm "$work/bin/mkdir"
hooks skill --remove
check "--remove takes out its own registration" eval '[ "$status" -eq 0 ] && [ ! -e "$config/skills/anderton" ]'
mkdir -p "$home/.gemini/copy/skills"
cp -R "$scripts/.." "$home/.gemini/copy/skills/anderton"
set +e
out=$(env HOME="$home" PATH="$work/bin:/usr/bin:/bin" "$home/.gemini/copy/skills/anderton/scripts/agy-hooks.sh" skill 2>&1)
status=$?
set -e
check "skill refuses a copy under ~/.gemini, where the guard would refuse its scripts" eval '[ "$status" -ne 0 ] && contains "under ~/.gemini" &&
  [ ! -e "$config/skills/anderton" ]'

if [ "$failures" -gt 0 ]; then
  echo "$failures agy-hooks check(s) failed"
  exit 1
fi
echo "agy-hooks: ok"
