#!/usr/bin/env bash
# Registers the agy guard as a PreToolUse hook in ~/.gemini/config/hooks.json, run in place from a bootstrap checkout as
# Claude Code runs that checkout's guard hooks, and checks the registration before spawn.sh starts an agy worker.
#
# usage: agy-hooks.sh register --guard <bootstrap checkout> [--replace]
#        agy-hooks.sh check [--require-timer-gate] [--require-command-guard] [--workspace <dir>]...
#        agy-hooks.sh skill [--remove]
#
# register also registers the Anderton inbox's Stop hook (watch.sh --agy-stop) and PreToolUse hooks
# (watch.sh --agy-timer-gate on schedule, command-guard.sh --runtime agy on run_command) from this checkout, keeps herdr's
# antigravity-cli entry as it is, and TermRover's agy notifications and the agent-memory or host-memory hooks when they
# are exactly what their installers write, refuses any other hook unless --replace drops it, and leaves the file
# read-only (0444): it writes a new file and renames it over the old one, so a read-only file is no obstacle.
# check passes only for exactly the guard's entry, plus herdr's, TermRover's, the memory hooks' and the inbox's when they
# are there, in a read-only regular file, with the guard, bun and any memory hooks' programs in place. With --workspace
# (repeatable) it also refuses a workspace hooks.json in <dir> that names any of those entries, since agy would let it
# override the global one.
# skill registers this checkout's Anderton skill as /anderton: a short skill in ~/.gemini/config/skills/anderton that
# points agy at this checkout, whose scripts run in place, since the guard refuses any command under ~/.gemini.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail

key=agent-anderton-agy-guard
# The Anderton inbox's Stop hook (watch.sh --agy-stop), from this checkout's scripts, run in place.
inbox_key=agent-anderton-agy-inbox
scripts_dir=$(cd "$(dirname "$0")" && pwd -P)
# agy ends a hook at this timeout with no decision; agy-supervisor.ts's deadline must fall after the guard's one-hour
# approval wait and early enough before it to print its own deny.
hook_timeout=3660
config="$HOME/.gemini/config"
file="$config/hooks.json"
herdr_script="$config/hooks/herdr-agent-state.sh"
# The memory hooks' two programs, where their installer puts them by default.
memory_bin="$HOME/.local/bin"
nl='
'
# Reads <file> through one descriptor, as agy's parser does, and prints "absent", or whether that open file is writable by
# this user, then the file compact. Type, links and mode come from the descriptor, sampled before and after the read: any
# change between them is a refusal. agy drops one leading byte-order mark, then refuses what jq would accept and
# normalize: anything but one object in valid UTF-8, a key twice in one object, a number that is not an integer literal or
# is beyond the int32 agy decodes a timeout into, NaN. An unpaired surrogate escape is refused too.
strict_json='
import errno, json, os, stat, sys
def pairs(items):
    names = [name for name, _ in items]
    if len(set(names)) != len(names):
        raise ValueError("a key appears twice in one object")
    return dict(items)
def integer(literal):
    value = int(literal)
    if not -2**31 <= value < 2**31:
        raise ValueError("the number %s is out of range" % literal)
    return value
def refuse(literal):
    raise ValueError("the number %s is not an integer literal" % literal)
def whole(text):
    if any(0xD800 <= ord(c) <= 0xDFFF for c in text):
        raise ValueError("a string holds an unpaired surrogate escape")
def walk(value):
    if isinstance(value, dict):
        for name, item in value.items():
            whole(name)
            walk(item)
    elif isinstance(value, list):
        for item in value:
            walk(item)
    elif isinstance(value, str):
        whole(value)
def fail(reason):
    print(reason)
    sys.exit(1)
try:
    descriptor = os.open(sys.argv[1], os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
except FileNotFoundError:
    print("absent")
    print("{}")
    sys.exit(0)
except OSError as error:
    if error.errno == errno.ELOOP:
        fail("is a symbolic link, whose target could stay writable.")
    fail("could not be read (%s)." % error.strerror)
with os.fdopen(descriptor, "rb") as source:
    before = os.fstat(descriptor)
    if not stat.S_ISREG(before.st_mode):
        fail("is not a regular file.")
    if before.st_nlink > 1:
        fail("has another hard link, which would keep it writable elsewhere.")
    data = source.read()
    after = os.fstat(descriptor)
fields = ("st_mode", "st_ino", "st_dev", "st_size", "st_nlink", "st_uid", "st_gid", "st_mtime_ns", "st_ctime_ns")
if any(getattr(before, name) != getattr(after, name) for name in fields):
    fail("changed while it was read; rerun.")
if after.st_uid == os.geteuid():
    writable = after.st_mode & stat.S_IWUSR
elif after.st_gid == os.getegid() or after.st_gid in os.getgroups():
    writable = after.st_mode & stat.S_IWGRP
else:
    writable = after.st_mode & stat.S_IWOTH
try:
    if data.startswith(b"\xef\xbb\xbf"):
        data = data[3:]
    text = data.decode("utf-8")
    if text.strip(" \t\n\r") == "":
        value = {}
    else:
        value = json.loads(text, object_pairs_hook=pairs, parse_int=integer, parse_float=refuse, parse_constant=refuse)
    if not isinstance(value, dict):
        raise ValueError("not an object")
    walk(value)
except (ValueError, UnicodeDecodeError) as error:
    fail("is not JSON agy would load (%s)." % str(error).splitlines()[0])
print("writable" if writable else "read-only")
print(json.dumps(value, separators=(",", ":")))
'

die() {
  echo "agy-hooks: $*" >&2
  exit 1
}

# The command agy runs, which it may run through a shell or split on spaces: no path in it may need quoting.
guard_command() { # guard_command <checkout>
  printf '/usr/bin/env BOOTSTRAP_MERGE_SCOPE_FILE=%s BOOTSTRAP_RESPONSE_SECRETS_FILE=%s BOOTSTRAP_DEV_SCOPE_FILE= BOOTSTRAP_LAB_SCOPE_FILE= /bin/bash %s PreToolUse' \
    "$1/merge-scope.local.json" "$1/response-secrets.local.json" "$1/plugins/workflow-agents/hooks/agy-guard.sh"
}
guard_entry() { # guard_entry <checkout>
  jq -nc --arg command "$(guard_command "$1")" --argjson timeout "$hook_timeout" \
    '{PreToolUse: [{matcher: "*", hooks: [{type: "command", command: $command, timeout: $timeout}]}]}'
}
inbox_entry() { # inbox_entry <scripts directory>
  jq -nc --arg stop "/bin/bash $1/watch.sh --agy-stop" \
    --arg timer "/bin/bash $1/watch.sh --agy-timer-gate" \
    --arg guard "/bin/bash $1/command-guard.sh --runtime agy" \
    '{Stop: [{type: "command", command: $stop, timeout: 10}],
      PreToolUse: [
        {matcher: "schedule", hooks: [{type: "command", command: $timer, timeout: 10}]},
        {matcher: "run_command", hooks: [{type: "command", command: $guard, timeout: 15}]}
      ]}'
}
legacy_timer_inbox_entry() { # legacy_timer_inbox_entry <scripts directory>
  jq -nc --arg stop "/bin/bash $1/watch.sh --agy-stop" \
    --arg timer "/bin/bash $1/watch.sh --agy-timer-gate" \
    '{Stop: [{type: "command", command: $stop, timeout: 10}],
      PreToolUse: [{matcher: "schedule", hooks: [{type: "command", command: $timer, timeout: 10}]}]}'
}
legacy_inbox_entry() { # legacy_inbox_entry <scripts directory>
  jq -nc --arg command "/bin/bash $1/watch.sh --agy-stop" '{Stop: [{type: "command", command: $command, timeout: 10}]}'
}

# What herdr integration install antigravity-cli writes for this home.
herdr_entry() {
  jq -nc --arg command "bash '$herdr_script' session" '{PreInvocation: [{command: $command, timeout: 10, type: "command"}]}'
}

# What TermRover writes for this home when it installs its agy notifications. Its hook script prints nothing, and the
# wrapper exits 0 whether the script is there or not, so the entry can neither decide nor fail a tool call. TermRover
# rewrites the script on update, so the entry is matched, not the script.
termrover_command() { # termrover_command <event>
  printf '/bin/sh -c '"'"'[ -x "%s" ] && "%s" agy %s; exit 0'"'" "$HOME/.termrover/termrover-hook" "$HOME/.termrover/termrover-hook" "$1"
}
termrover_entry() {
  jq -nc --arg tool "$(termrover_command tool)" --arg cancel "$(termrover_command cancel)" --arg stop "$(termrover_command stop)" '
    def handler($command): {type: "command", command: $command, timeout: 10};
    {PreToolUse: [{matcher: "*", hooks: [handler($tool)]}], PostToolUse: [{matcher: "*", hooks: [handler($cancel)]}],
      PreInvocation: [handler($cancel)], Stop: [handler($stop)]}'
}
# Whether <hooks> holds TermRover's entry exactly as termrover_entry gives it, for a home whose path cannot change what
# the sh -c string runs: no quote, backslash, dollar sign, backquote or newline, and valid UTF-8, which jq would otherwise
# change into another path.
termrover_exact() { # termrover_exact <hooks>
  case $HOME in /*) ;; *) return 1 ;; esac
  case $HOME in *[\"\'\\\$\`]* | *"
"*) return 1 ;; esac
  [ "$(jq -rn --arg home "$HOME" '$home')" = "$HOME" ] || return 1
  printf '%s' "$1" | jq -e --argjson entry "$(termrover_entry)" '.termrover == $entry' >/dev/null
}

# What the agent-memory hooks register for this home, under that key or host-memory: memory-context when a session starts,
# memory-write-guard before agy's file-editing tools.
memory_entry() {
  jq -nc --arg context "$memory_bin/memory-context --runtime agy" --arg guard "$memory_bin/memory-write-guard --runtime agy" \
    --arg tools "write_file|edit_file|write_to_file|replace_file_content|multi_replace_file_content|sed_file|notebook_edit" '
    def handler($command): {type: "command", command: $command, timeout: 10};
    {SessionStart: [handler($context)], PreToolUse: [{matcher: $tools, hooks: [handler($guard)]}]}'
}
# Whether <hooks> holds under <key> exactly memory_entry, for a home whose path needs no quoting in a command.
memory_exact() { # memory_exact <hooks> <key>
  case $HOME in /*) ;; *) return 1 ;; esac
  case $HOME in *[!A-Za-z0-9._/-]*) return 1 ;; esac
  printf '%s' "$1" | jq -e --arg key "$2" --argjson entry "$(memory_entry)" '.[$key] == $entry' >/dev/null
}
# The entries of other tools in <hooks> that are exactly what those tools write, as a JSON list of keys.
exact_keys() { # exact_keys <hooks>
  local name keys=""
  ! termrover_exact "$1" || keys=termrover
  for name in agent-memory host-memory; do
    ! memory_exact "$1" "$name" || keys="$keys $name"
  done
  jq -nc --arg keys "$keys" '$keys | split(" ") | map(select(. != ""))'
}

# Dies unless <checkout> is a bootstrap checkout whose agy guard can decide within the hook's timeout.
guard_ready() { # guard_ready <checkout>
  local hooks="$1/plugins/workflow-agents/hooks" deadline
  case $1 in /*) ;; *) die "the guard checkout $1 is not an absolute path." ;; esac
  case $1 in *[!A-Za-z0-9._/-]*) die "the guard checkout $1 may hold only letters, digits, '.', '_', '-' and '/', since agy may split the hook command on spaces." ;; esac
  for name in agy-guard.sh agy-supervisor.ts; do
    [ -f "$hooks/$name" ] || die "$hooks/$name is missing, so the guard cannot decide."
  done
  deadline=$(sed -n 's/^export const WATCHDOG_SECONDS = \([0-9][0-9]*\);$/\1/p' "$hooks/agy-supervisor.ts" | head -n 1)
  [ -n "$deadline" ] && [ "$deadline" -gt 3600 ] && [ "$deadline" -le $((hook_timeout - 10)) ] ||
    die "the guard supervisor's deadline (${deadline:-none} seconds) is not above the 3600-second approval wait and 10 seconds under the hook timeout ($hook_timeout)."
}

# Dies unless $file, if there, is a regular file of its own, whose content is one JSON object agy can read. Prints "absent",
# "writable" or "read-only", then that object compact, all from one open of the file, so what is checked is what is used.
current_hooks() {
  local out
  [ ! -L "$config" ] || die "$config is a symbolic link; agy-hooks will not write through it."
  # agy skips the whole file, guard included, on anything its parser refuses, where jq would accept and normalize it.
  command -v python3 >/dev/null 2>&1 || die "python3 is not on PATH, so $file cannot be read as strictly as agy reads it."
  out=$(python3 -I -c "$strict_json" "$file") || die "$file ${out:-could not be read.}"
  printf '%s\n' "${out%%"$nl"*}"
  printf '%s' "${out#*"$nl"}" | jq -c . 2>/dev/null || die "$file is not a JSON object."
}

register() {
  local guard="" replace="" snapshot hooks others updated tmp exact outcome
  while [ $# -gt 0 ]; do
    case $1 in
      --guard) [ $# -ge 2 ] || die "--guard needs a bootstrap checkout."; guard=$2; shift 2 ;;
      --replace) replace=1; shift ;;
      *) die "usage: agy-hooks.sh register --guard <bootstrap checkout> [--replace]" ;;
    esac
  done
  [ -n "$guard" ] || die "usage: agy-hooks.sh register --guard <bootstrap checkout> [--replace]"
  [ "$(id -u)" != 0 ] || die "run it as the user agy runs as, not root."
  [ -d "$guard" ] || die "no guard checkout at $guard."
  guard=$(cd "$guard" && pwd -P)
  guard_ready "$guard"
  # agy's first start migrates its configuration, moving its legacy hooks.json over this one, which would replace a
  # registration written before it.
  [ -d "$config" ] && [ -f "$config/.migrated" ] ||
    die "agy has not set up $config yet (no .migrated there), and its first start would replace a registration written now: run agy once and sign in, then rerun."
  snapshot=$(current_hooks)
  hooks=${snapshot#*"$nl"}
  case $scripts_dir in *[!A-Za-z0-9._/-]*) die "this checkout's scripts ($scripts_dir) may hold only letters, digits, '.', '_', '-' and '/', since agy may split the hook command on spaces." ;; esac
  exact=$(exact_keys "$hooks")
  # Counted, not joined: a key named "" joins to nothing.
  others=$(printf '%s' "$hooks" | jq -r --arg key "$key" --arg inbox "$inbox_key" --argjson exact "$exact" \
    '[keys[] | select(. != $key and . != $inbox and . != "herdr")] - $exact |
      if length == 0 then "" else map(if test("^[A-Za-z0-9._-]+$") then . else tojson end) | join(", ") end')
  if [ -n "$others" ] && [ -z "$replace" ]; then
    die "$file holds other hooks ($others); check refuses them. Review them, then rerun with --replace, which drops them."
  fi
  updated=$(printf '%s' "$hooks" | jq -c --arg key "$key" --argjson guard "$(guard_entry "$guard")" \
    --arg inbox_key "$inbox_key" --argjson inbox "$(inbox_entry "$scripts_dir")" \
    --argjson exact "$exact" \
    '. as $hooks | (if has("herdr") then {herdr: .herdr} else {} end) + ($exact | map({(.): $hooks[.]}) | add // {}) +
      {($key): $guard, ($inbox_key): $inbox}')
  if [ "${snapshot%%"$nl"*}" = read-only ] && [ "$hooks" = "$updated" ]; then
    outcome="The agy guard and the Anderton inbox's Stop hook are already registered in $file, read-only."
  else
    tmp=$(mktemp "$config/.hooks.json.XXXXXX") || die "could not write in $config."
    printf '%s' "$updated" > "$tmp"
    chmod 0444 "$tmp"
    mv -f "$tmp" "$file"
    outcome="Registered the agy guard ($guard/plugins/workflow-agents/hooks/agy-guard.sh) and the Anderton inbox's Stop hook ($scripts_dir/watch.sh) in $file, read-only. agy sessions started from now on load them."
  fi
  # Success is what is on disk now, read once more: another writer may have replaced the file since it was read.
  snapshot=$(current_hooks)
  [ "${snapshot%%"$nl"*}" != absent ] || die "$file vanished while register ran; rerun agy-hooks.sh register."
  if [ "${snapshot%%"$nl"*}" != read-only ] || ! printf '%s' "${snapshot#*"$nl"}" | jq -e --arg key "$key" --argjson guard "$(guard_entry "$guard")" \
    --arg inbox_key "$inbox_key" --argjson inbox "$(inbox_entry "$scripts_dir")" '.[$key] == $guard and .[$inbox_key] == $inbox' >/dev/null; then
    die "$file changed while register ran and no longer holds the guard's and the inbox's entries, read-only, as register writes them; rerun agy-hooks.sh register."
  fi
  echo "$outcome"
  if [ -f "$herdr_script" ] && ! printf '%s' "$updated" | jq -e 'has("herdr")' >/dev/null; then
    echo "herdr's antigravity-cli hook script is installed, but its entry is not in $file: herdr cannot write a read-only file. Run chmod u+w $file, then herdr integration install antigravity-cli, then this again."
  fi
}

check() {
  local workspaces=() workspace snapshot hooks command guard root path content require_timer_gate="" require_command_guard="" name
  while [ $# -gt 0 ]; do
    case $1 in
      --workspace) [ $# -ge 2 ] || die "--workspace needs a directory."; workspaces+=("$2"); shift 2 ;;
      --require-timer-gate) require_timer_gate=1; shift ;;
      --require-command-guard) require_command_guard=1; shift ;;
      *) die "usage: agy-hooks.sh check [--require-timer-gate] [--require-command-guard] [--workspace <dir>]..." ;;
    esac
  done
  snapshot=$(current_hooks)
  [ "${snapshot%%"$nl"*}" != absent ] || die "$file is missing: register the guard with agy-hooks.sh register --guard <bootstrap checkout>."
  hooks=${snapshot#*"$nl"}
  # Only the owner's read-only bit set means nothing running as this user rewrites it by accident.
  [ "$(id -u)" = 0 ] || [ "${snapshot%%"$nl"*}" = read-only ] || die "$file is writable; rerun agy-hooks.sh register to make it read-only."
  printf '%s' "$hooks" | jq -e --arg key "$key" --arg inbox "$inbox_key" \
    'keys - [$key, $inbox, "herdr", "termrover", "agent-memory", "host-memory"] | length == 0' >/dev/null ||
    die "$file holds hooks other than the guard's and herdr's (and TermRover's and the memory hooks'); review them, then rerun agy-hooks.sh register --replace."
  if printf '%s' "$hooks" | jq -e 'has("termrover")' >/dev/null && ! termrover_exact "$hooks"; then
    die "$file has a termrover entry other than TermRover writes for $HOME (its agy notifications, each event's command exiting 0); reinstall TermRover's agy notifications, or drop the entry with agy-hooks.sh register --replace."
  fi
  for name in agent-memory host-memory; do
    printf '%s' "$hooks" | jq -e --arg name "$name" 'has($name)' >/dev/null || continue
    memory_exact "$hooks" "$name" ||
      die "$file has a $name entry other than the memory hooks' for $HOME ($memory_bin/memory-context and memory-write-guard, each with --runtime agy); reinstall them there, or drop the entry with agy-hooks.sh register --replace."
    for path in "$memory_bin/memory-context" "$memory_bin/memory-write-guard"; do
      [ -f "$path" ] && [ -x "$path" ] || die "$file runs $path, which is missing or not executable."
    done
  done
  command=$(printf '%s' "$hooks" | jq -r --arg key "$key" '.[$key].PreToolUse[0].hooks[0].command // empty')
  guard=$(printf '%s' "$command" | sed -n 's|^/usr/bin/env BOOTSTRAP_MERGE_SCOPE_FILE=\([^ ]*\)/merge-scope\.local\.json .*|\1|p')
  if [ -z "$guard" ] ||
    ! printf '%s' "$hooks" | jq -e --arg key "$key" --argjson guard "$(guard_entry "$guard")" '.[$key] == $guard' >/dev/null; then
    die "$file does not register the agy guard as agy-hooks.sh register writes it; rerun that."
  fi
  guard_ready "$guard"
  if printf '%s' "$hooks" | jq -e 'has("herdr")' >/dev/null; then
    printf '%s' "$hooks" | jq -e --argjson herdr "$(herdr_entry)" '.herdr == $herdr' >/dev/null ||
      die "$file has a herdr entry other than herdr's antigravity-cli integration writes; reinstall it, then rerun agy-hooks.sh register."
    [ -f "$herdr_script" ] || die "$file runs $herdr_script, which is missing."
  fi
  # The inbox's Stop (and schedule / run_command PreToolUse) hooks, when registered, match what register writes, from a checkout whose scripts are there.
  if printf '%s' "$hooks" | jq -e --arg inbox "$inbox_key" 'has($inbox)' >/dev/null; then
    path=$(printf '%s' "$hooks" | jq -r --arg inbox "$inbox_key" '.[$inbox].Stop[0].command // empty' | sed -n 's|^/bin/bash \(/[A-Za-z0-9._/-]*\)/watch\.sh --agy-stop$|\1|p')
    if [ -z "$path" ] ||
      ! printf '%s' "$hooks" | jq -e --arg inbox "$inbox_key" --argjson entry "$(inbox_entry "$path")" \
        --argjson legacy_timer "$(legacy_timer_inbox_entry "$path")" \
        --argjson legacy "$(legacy_inbox_entry "$path")" \
        '.[$inbox] == $entry or .[$inbox] == $legacy_timer or .[$inbox] == $legacy' >/dev/null; then
      die "$file has an $inbox_key entry other than agy-hooks.sh register writes; rerun that."
    fi
    [ -f "$path/watch.sh" ] || die "$file runs $path/watch.sh, which is missing."
    # Run as agy would, with no payload: one that handles --agy-stop answers {}, an older watch.sh nothing.
    [ "$(/bin/bash "$path/watch.sh" --agy-stop < /dev/null 2>/dev/null)" = "{}" ] ||
      die "$file runs $path/watch.sh --agy-stop, which does not answer as agy's Stop hook (an older checkout?); rerun agy-hooks.sh register from a current one."
    if printf '%s' "$hooks" | jq -e --arg inbox "$inbox_key" '.[$inbox].PreToolUse[]? | select(.matcher == "schedule")' >/dev/null; then
      [ "$(/bin/bash "$path/watch.sh" --agy-timer-gate < /dev/null 2>/dev/null)" = "{}" ] ||
        die "$file runs $path/watch.sh --agy-timer-gate, which does not answer as agy's PreToolUse hook (an older checkout?); rerun agy-hooks.sh register from a current one."
    elif [ -n "$require_timer_gate" ]; then
      die "$file does not register the schedule timer-gate PreToolUse hook required for a probed agy role. Upgrade it with: $scripts_dir/agy-hooks.sh register --guard $guard, then restart agy."
    fi
    if printf '%s' "$hooks" | jq -e --arg inbox "$inbox_key" '.[$inbox].PreToolUse[]? | select(.matcher == "run_command")' >/dev/null; then
      [ -f "$path/command-guard.sh" ] && [ -f "$path/command_guard.py" ] ||
        die "$file runs $path/command-guard.sh, which is missing (or lacks command_guard.py)."
      [ "$(/bin/bash "$path/command-guard.sh" --runtime agy < /dev/null 2>/dev/null)" = "{}" ] ||
        die "$file runs $path/command-guard.sh --runtime agy, which does not answer as agy's PreToolUse hook; rerun agy-hooks.sh register from a current one."
    elif [ -n "$require_command_guard" ]; then
      die "$file does not register the run_command command-guard PreToolUse hook. Upgrade it with: $scripts_dir/agy-hooks.sh register --guard $guard, then restart agy."
    fi
  elif [ -n "$require_timer_gate" ]; then
    die "$file does not register the Anderton inbox and schedule timer-gate hooks required for a probed agy role. Upgrade it with: $scripts_dir/agy-hooks.sh register --guard $guard, then restart agy."
  elif [ -n "$require_command_guard" ]; then
    die "$file does not register the Anderton inbox and run_command command-guard hooks. Upgrade it with: $scripts_dir/agy-hooks.sh register --guard $guard, then restart agy."
  fi
  # agy-guard.sh runs bun from the hook's environment, which is agy's own.
  command -v bun >/dev/null 2>&1 || die "bun is not on PATH, so the guard would deny every agy tool call."
  # agy loads these two as well, and a same-named entry in either would replace the guard's.
  for path in "$HOME/.gemini/hooks.json" "$HOME/.gemini/antigravity-cli/hooks.json"; do
    [ ! -L "$path" ] || die "$path is a symbolic link; agy loads hooks from it."
    [ -e "$path" ] || continue
    content=$(tr -d '[:space:]' < "$path") || die "could not read $path."
    case $content in '' | '{}') ;; *) die "$path defines hooks; only $file may." ;; esac
  done
  for workspace in ${workspaces[@]+"${workspaces[@]}"}; do
    # A directory this user cannot search hides whether agy would find hooks in it, so it is not read as empty.
    [ -d "$workspace" ] && [ -x "$workspace" ] || die "cannot read $workspace, where agy would look for workspace hooks."
    for root in .agents .agent _agents _agent; do
      if [ -e "$workspace/$root" ] && ! { [ -r "$workspace/$root" ] && [ -x "$workspace/$root" ]; }; then
        die "cannot read $workspace/$root, where agy would look for workspace hooks."
      fi
      path="$workspace/$root/hooks.json"
      [ -e "$path" ] || [ -L "$path" ] || continue
      if [ -L "$path" ] || ! jq -es --arg key "$key" --arg inbox "$inbox_key" 'length == 1 and (.[0] | type == "object" and (has($key) or has($inbox) or has("herdr") or has("termrover") or has("agent-memory") or has("host-memory") | not))' "$path" >/dev/null 2>&1; then
        die "$path could override the guard's registration (a link, unreadable, or naming $key, $inbox_key, herdr, termrover, agent-memory or host-memory)."
      fi
    done
  done
  echo "The agy guard is registered in $file: $guard/plugins/workflow-agents/hooks/agy-guard.sh."
}

# The /anderton skill agy loads: a short one written here, since agy shows the model a skill's text but not where it
# lives, that names this checkout's SKILL.md and scripts by absolute path. Its marker line names the checkout that wrote
# it, which alone may replace or remove it.
skill_marker() { printf '<!-- written by agent-anderton agy-hooks.sh skill for %s -->' "$1"; }
skill_text() { # skill_text <this checkout's skill folder>
  printf -- '---\nname: anderton\ndescription: %s\n---\n\n%s\n\nRead %s/SKILL.md in full and follow it. Its scripts are in %s/scripts: run each one by that absolute path.\n' \
    '"Make this agy session the Anderton, the operator that owns the line to production and coordinates its workers. Use only when the user types /anderton."' \
    "$(skill_marker "$1")" "$1" "$1"
}

# One registration or removal at a time: the ownership check and the write it allows happen under one lock, a
# directory (so no flock is needed) naming the process that holds it.
skill_lock() {
  local lock="$config/skills/.anderton-skill.lock" owner tries=0
  until mkdir "$lock" 2>/dev/null; do
    # Not there: its holder let go of it since, unless it cannot be made at all.
    [ -d "$lock" ] || [ -w "${lock%/*}" ] || die "could not make $lock."
    owner=$(cat "$lock/pid" 2>/dev/null || true)
    if [ -n "$owner" ] && ! ps -p "$owner" >/dev/null 2>&1; then
      rm -rf "$lock"
      continue
    fi
    tries=$((tries + 1))
    [ "$tries" -lt 100 ] || die "another agy-hooks.sh skill holds $lock; rerun once it ends."
    sleep 0.1
  done
  echo $$ > "$lock/pid"
  # shellcheck disable=SC2064 # the lock's path is fixed now
  trap "rm -rf '$lock'" EXIT
}

skill() {
  local remove="" skill_dir dir="$config/skills/anderton" file_path existing owner tmp entry
  case ${1:-} in
    --remove) remove=1 ;;
    "") ;;
    *) die "usage: agy-hooks.sh skill [--remove]" ;;
  esac
  [ "$(id -u)" != 0 ] || die "run it as the user agy runs as, not root."
  skill_dir=$(cd "$(dirname "$0")/.." && pwd -P) || die "could not find this checkout's skill."
  [ -f "$skill_dir/SKILL.md" ] || die "$skill_dir/SKILL.md is missing."
  case $skill_dir/ in "$HOME/.gemini/"*) die "$skill_dir is under ~/.gemini, where the guard refuses every command, so the skill's scripts could not run: register it from a checkout elsewhere." ;; esac
  [ -d "$config" ] && [ -f "$config/.migrated" ] ||
    die "agy has not set up $config yet (no .migrated there), and its first start would replace a registration written now: run agy once and sign in, then rerun."
  for entry in "$config" "$config/skills" "$dir" "$dir/SKILL.md"; do
    [ ! -L "$entry" ] || die "$entry is a symbolic link; agy-hooks will not write through it."
  done
  mkdir -p "$config/skills" || die "could not make $config/skills."
  skill_lock
  file_path="$dir/SKILL.md"
  owner=""
  if [ -e "$dir" ]; then
    existing=$(cat "$file_path" 2>/dev/null) || existing=""
    owner=$(printf '%s\n' "$existing" | sed -n 's/^<!-- written by agent-anderton agy-hooks.sh skill for \(.*\) -->$/\1/p' | head -n 1)
    [ -n "$owner" ] || die "$dir holds an anderton skill agy-hooks.sh did not write; review it, and remove it yourself if it should go."
  fi
  if [ -n "$remove" ]; then
    if [ -z "$owner" ]; then echo "agy loads no /anderton skill from $dir; nothing to remove."; return 0; fi
    [ "$owner" = "$skill_dir" ] || die "$dir names another checkout ($owner); remove it with that checkout's agy-hooks.sh skill --remove."
    rm -f "$file_path"
    rmdir "$dir" 2>/dev/null || true
    echo "Removed the /anderton skill ($skill_dir) from $dir."
    return 0
  fi
  [ -z "$owner" ] || [ "$owner" = "$skill_dir" ] ||
    die "$dir already names another checkout ($owner); remove it with that checkout's agy-hooks.sh skill --remove first, so agy loads one."
  mkdir -p "$dir" || die "could not make $dir."
  tmp=$(mktemp "$dir/.SKILL.md.XXXXXX") || die "could not write in $dir."
  skill_text "$skill_dir" > "$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$file_path"
  echo "Registered the /anderton skill ($skill_dir) in $file_path. agy sessions started from now on list it."
  case $skill_dir in */plugins/cache/*) echo "$skill_dir is a versioned copy that a plugin update replaces: register it from a clone you keep, such as ~/.claude/plugins/marketplaces/agent-anderton." ;; esac
}

case ${1:-} in
  register) shift; register "$@" ;;
  check) shift; check "$@" ;;
  skill) shift; skill "$@" ;;
  *) echo "usage: agy-hooks.sh register --guard <bootstrap checkout> [--replace] | check [--require-timer-gate] [--require-command-guard] [--workspace <dir>]... | skill [--remove]" >&2; exit 2 ;;
esac