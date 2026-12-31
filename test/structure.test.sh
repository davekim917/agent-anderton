#!/usr/bin/env bash
# Both plugin manifests share one invoke-only skill. Claude hooks cannot approve anything.
# Runs under macOS's bash 3.2 as well as Linux: bash test/structure.test.sh
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

root="$(cd "$(dirname "$0")/.." && pwd)"
failures=0
fail() {
  echo "FAIL: $1"
  failures=$((failures + 1))
}

command -v jq >/dev/null 2>&1 || {
  echo "jq is required" >&2
  exit 2
}

manifest="$root/.claude-plugin/plugin.json"
[ "$(jq -r '.name' "$manifest")" = agent-anderton ] || fail "plugin.json name must be agent-anderton"
# The install id is <plugin>@<marketplace>, and the README gives it as agent-anderton@agent-anderton.
marketplace="$root/.claude-plugin/marketplace.json"
jq -e '.name == "agent-anderton" and ([.plugins[].name] == ["agent-anderton"])' "$marketplace" >/dev/null ||
  fail "marketplace.json and its one plugin must be named agent-anderton"
[ "$(jq -r 'has("hooks")' "$manifest")" = false ] || fail "plugin.json must not declare hooks"
[ "$(jq -r '.skills' "$manifest")" = ./skills/ ] || fail "plugin.json skills must be ./skills/"
# Without a version, each install and update takes the repository's latest commit.
[ "$(jq -r 'has("version")' "$manifest")" = false ] || fail "plugin.json must not pin a version"

codex_manifest="$root/.codex-plugin/plugin.json"
codex_marketplace="$root/.agents/plugins/marketplace.json"
jq -e '.name == "agent-anderton" and .skills == "./skills/" and .hooks == "./.codex-plugin/hooks.json"' "$codex_manifest" >/dev/null ||
  fail "Codex must load the shared skill and its own hooks manifest"
jq -e '(.hooks | keys) == ["PreToolUse"] and (.hooks.PreToolUse | length == 1) and
  (.hooks.PreToolUse[0] | (has("matcher") | not) and (.hooks | length == 1) and
  (.hooks[0] | .type == "command" and .timeout == 15 and
    .command == "bash \"${PLUGIN_ROOT}/skills/anderton/scripts/command-guard.sh\" --runtime codex"))' "$root/.codex-plugin/hooks.json" >/dev/null ||
  fail "Codex plugin hooks must register only the command-guard PreToolUse hook"
jq -e '.name == "agent-anderton" and .plugins == [.plugins[0]]
  and .plugins[0].name == "agent-anderton" and .plugins[0].source.path == "./"' "$codex_marketplace" >/dev/null ||
  fail "Codex marketplace must install the root plugin"
[ ! -e "$root/always-on.md" ] || fail "the role must stay invoke-only"
grep -qx '  allow_implicit_invocation: false' "$root/skills/anderton/agents/openai.yaml" ||
  fail "Codex must require explicit Anderton invocation"

# The plugin answers a permission prompt only through the request-bound PermissionRequest hook, and only with a decision
# whose fingerprint matches that exact request file. It never presses a key and never sends updatedPermissions. Every
# other hook only reports or blocks.
hooks="$root/hooks/hooks.json"
[ "$(jq -c '.hooks | keys' "$hooks")" = '["PermissionRequest","PostToolUse","PreToolUse","SessionStart","Stop","UserPromptSubmit"]' ] ||
  fail "hooks.json must hook only SessionStart, UserPromptSubmit, Stop, PreToolUse, PostToolUse and PermissionRequest"
[ "$(jq '[.hooks[][].hooks[]] | length' "$hooks")" = 11 ] || fail "hooks.json must have eleven handlers"
relay="$root/skills/anderton/scripts/permission-relay.sh"
request_wait=$(sed -n 's/.*ANDERTON_REQUEST_WAIT:-\([0-9]*\)}.*/\1/p' "$relay")
[ "$request_wait" = 86400 ] || fail "a permission request must be answerable for 24 hours"
jq -e --arg wait "$request_wait" '.hooks.PermissionRequest | length == 1 and (.[0].hooks | length == 1) and (.[0].hooks[0] | .type == "command"
  and (.asyncRewake | not) and (.async | not) and .timeout > ($wait | tonumber)
  and (.command | endswith("/skills/anderton/scripts/permission-relay.sh\"")))' "$hooks" >/dev/null ||
  fail "the PermissionRequest hook must run permission-relay.sh, synchronously, with a timeout above the script's own wait"
! grep -q 'updatedPermissions\|send-keys\|updatedInput' "$relay" || fail "permission-relay.sh must never widen a permission, rewrite input or press a key"
! grep -rq 'send-keys' "$root/skills/anderton/scripts/prompt.sh" || fail "prompt.sh must never press a key"
# What a UserPromptSubmit hook prints joins the prompt, so it runs only the turn-start branch, which prints nothing.
jq -e '.hooks.UserPromptSubmit | length == 1 and (.[0].hooks[0] | .type == "command" and (.asyncRewake | not)
  and (.command | endswith("/skills/anderton/scripts/watch.sh\" --turn-start")))' "$hooks" >/dev/null ||
  fail "the UserPromptSubmit hook must run watch.sh --turn-start"
jq -e '.hooks.SessionStart[0] | .matcher == "startup" and
  (.hooks[0].command | endswith("/skills/anderton/scripts/watch.sh\" --claude-start"))' "$hooks" >/dev/null ||
  fail "the startup hook must register the Claude launch"
# A resumed or restarted holder is idle until someone prompts it, so its watch starts with the session, as a Stop's does.
# One whose conversation was moved into the background starts as a fork, and its role follows it there.
# After context compaction, a synchronous SessionStart hook reminds the holder to re-read its SQLite handoff store.
jq -e '(.hooks.SessionStart | length) == 3 and (.hooks.Stop[0].hooks[0].timeout as $limit | .hooks.SessionStart[1] | .matcher == "resume|fork" and
  (.hooks | length == 1) and (.hooks[0] | .asyncRewake == true and .timeout == $limit and
  (.command | endswith("/skills/anderton/scripts/watch.sh\" --claude-resume"))))' "$hooks" >/dev/null ||
  fail "the resume hook must run watch.sh --claude-resume in the background with asyncRewake, for as long as the Stop hook"
jq -e '.hooks.SessionStart[2] | .matcher == "compact" and (.hooks | length == 1) and
  (.hooks[0] | .type == "command" and (.asyncRewake | not) and (.async | not) and
  (.command | endswith("/skills/anderton/scripts/watch.sh\" --claude-compact")))' "$hooks" >/dev/null ||
  fail "the compact hook must run watch.sh --claude-compact synchronously"
jq -e '.hooks.PostToolUse | length == 1 and .[0].matcher == "SendMessage"
  and (.[0].hooks | length == 1) and (.[0].hooks[0].command | endswith("/skills/anderton/scripts/report-gate.sh\""))' "$hooks" >/dev/null ||
  fail "the PostToolUse hook must run report-gate.sh on SendMessage only"
# PreToolUse: report-gate.sh on SendMessage, subagent-gate.sh on Agent, timer-gate.sh on CronCreate, and command-guard.sh on Bash.
jq -e '.hooks.PreToolUse | length == 4 and (map(.matcher) | sort) == ["Agent", "Bash", "CronCreate", "SendMessage"] and all(.hooks | length == 1)
  and (map(select(.matcher == "SendMessage"))[0].hooks[0].command | endswith("/skills/anderton/scripts/report-gate.sh\""))
  and (map(select(.matcher == "Agent"))[0].hooks[0].command | endswith("/skills/anderton/scripts/subagent-gate.sh\""))
  and (map(select(.matcher == "CronCreate"))[0].hooks[0].command | endswith("/skills/anderton/scripts/timer-gate.sh\""))
  and (map(select(.matcher == "Bash"))[0].hooks[0].command | endswith("/skills/anderton/scripts/command-guard.sh\" --runtime claude"))' \
  "$hooks" >/dev/null || fail "PreToolUse must run report-gate.sh on SendMessage, subagent-gate.sh on Agent, timer-gate.sh on CronCreate and command-guard.sh on Bash only"
# In a session that has run code, Claude Code refuses a call whose PreToolUse hook times out. onFailure "continue" would
# let a call the gate never judged through, so it stays unset, and the limit leaves room for a slow host.
jq -e 'all(.hooks.PreToolUse[]; all(.hooks[]; has("onFailure") | not) and
  (if .matcher == "Bash" then .hooks[0].timeout == 15 else .hooks[0].timeout == 30 end))' "$hooks" >/dev/null ||
  fail "PreToolUse hooks must omit onFailure and set timeout 30 (15 for Bash command-guard)"
# A PreToolUse hook that printed a decision could allow a call; Claude-only gates never print hook JSON, and the
# cross-runtime command guard never emits "allow".
for gate in report-gate.sh subagent-gate.sh timer-gate.sh; do
  ! grep -q 'permissionDecision\|"decision"\|"allow"' "$root/skills/anderton/scripts/$gate" ||
    fail "$gate must not print a hook decision"
done
for guard_file in command-guard.sh command_guard.py; do
  ! grep -q '"allow"' "$root/skills/anderton/scripts/$guard_file" ||
    fail "$guard_file must never emit an allow decision"
done
jq -e '.hooks.Stop[0].hooks[0] | .type == "command" and .asyncRewake == true and (.command | endswith("/skills/anderton/scripts/watch.sh\""))' "$hooks" >/dev/null ||
  fail "the Stop hook must run watch.sh in the background with asyncRewake"
# Claude Code enforces timeout on asyncRewake, and its default of 600 seconds would end an idle holder's watch.
[ "$(jq '.hooks.Stop[0].hooks[0].timeout' "$hooks")" -ge 86400 ] || fail "the Stop hook's timeout must outlast an idle day"

awk 'NR == 1 { if ($0 != "---") exit; next }
  $0 == "---" { closed = 1; exit }
  $0 == "disable-model-invocation: true" { found = 1 }
  END { exit (closed && found) ? 0 : 1 }' "$root/skills/anderton/SKILL.md" ||
  fail "SKILL.md frontmatter must set disable-model-invocation: true"

for script in claim.sh check-claim.sh command-guard.sh command_guard.py codex-hooks.sh codex_config.py waiting.sh spawn.sh retire.sh adopt.sh watch.sh prompt.sh permission-relay.sh report-gate.sh subagent-gate.sh timer-gate.sh codex-anderton.sh worker.sh agy-worker.sh role-message.sh release.sh agy-hooks.sh agy-anderton.sh owner.sh handoff.sh handoff.py; do
  [ -x "$root/skills/anderton/scripts/$script" ] || fail "scripts/$script must exist and be executable"
done
[ -f "$root/skills/anderton/scripts/session-lib.sh" ] || fail "scripts/session-lib.sh must exist"
[ -f "$root/skills/anderton/scripts/system_path.py" ] || fail "scripts/system_path.py must exist"

# Wake pacing, post-compaction handoff re-read, wave batching, and cross-runtime self-polling timer ban in SKILL.md.
skill_md="$root/skills/anderton/SKILL.md"
grep -qF -- '--digest-every' "$skill_md" || fail "SKILL.md must document --digest-every"
grep -qF -- '[urgent]' "$skill_md" || fail "SKILL.md must document the [urgent] probe tag"
{ grep -qF 'context compaction' "$skill_md" && grep -qF 'handoff.sh show' "$skill_md"; } ||
  fail "SKILL.md must instruct running handoff.sh show after context compaction"
{ grep -qF 'CronCreate' "$skill_md" && grep -qF 'schedule' "$skill_md" &&
  grep -qF 'DurationSeconds' "$skill_md" && grep -qF 'CronExpression' "$skill_md"; } ||
  fail "SKILL.md must forbid both CronCreate and agy schedule (DurationSeconds and CronExpression) on probed roles"
grep -qF 'Batch coordination into waves' "$skill_md" || fail "SKILL.md must document wave-batching guidance"

# pstack/LICENSE at the commit NOTICE.md pins; the copy must be verbatim.
expected=bc957ca6bee02792566a1a028d105e02e247c6e77cf057061674273da77b200e
if command -v sha256sum >/dev/null 2>&1; then
  actual=$(sha256sum "$root/LICENSE-PSTACK" | cut -d' ' -f1)
else
  actual=$(shasum -a 256 "$root/LICENSE-PSTACK" | cut -d' ' -f1)
fi
[ "$actual" = "$expected" ] || fail "LICENSE-PSTACK must be pstack/LICENSE verbatim"

# A suite run from a git hook or an Anderton's session must not act on that repository or that session.
# shellcheck disable=SC2016 # the shell started here expands it
if left=$(env GIT_DIR=/x GIT_WORK_TREE=/x GIT_INDEX_FILE=/x ANDERTON_EVENT_COMMAND=x ANDERTON_HANDOFF_DIR=/x HERDR_SOCKET_PATH=/x TMUX=x \
  TMUX_PANE=x ANTIGRAVITY_CONVERSATION_ID=x CLAUDE_PID=1 CLAUDE_CODE_SESSION_ID=x CODEX_THREAD_ID=x "$BASH" -euc '. "$1"; env' _ "$root/test/env.sh"); then
  left=$(printf '%s\n' "$left" | grep -E '^(GIT_(DIR|WORK_TREE|INDEX_FILE)|ANDERTON_|HERDR_|TMUX|ANTIGRAVITY_|CLAUDE_PID=|CLAUDE_CODE_SESSION_ID=|CODEX_THREAD_ID=)') || true
  [ -z "$left" ] || fail "test/env.sh leaves the caller's variables set: $left"
else
  fail "test/env.sh does not run"
fi
for suite in "$root"/test/*.test.sh; do
  # Before the suite's first command on anything of its own, which mktemp or git starts.
  awk '/^\. "\$\(dirname "\$0"\)\/env\.sh"$/ { found = 1; exit } /mktemp|git / && !/^ *#/ { exit } END { exit !found }' "$suite" ||
    fail "${suite##*/} must source env.sh before it makes or runs anything"
done

if [ "$failures" -gt 0 ]; then
  echo "$failures structure check(s) failed"
  exit 1
fi
echo "structure: ok"
