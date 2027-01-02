#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # check runs its eval strings later, so they must not expand here, and they read what is set for them
# Cloud workers: what spawn.sh --cloud refuses before any cloud CLI runs, how each provider is started, steered and
# retired, and how the watch reads their pull requests. herdr, gh and claude are stand-ins; origin is a repository here.
# Runs under macOS's bash 3.2 as well as Linux: bash test/cloud-workers.test.sh
set -euo pipefail
# shellcheck source=SCRIPTDIR/env.sh
. "$(dirname "$0")/env.sh"

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-cloud.XXXXXX")
work=$(cd "$work" && pwd -P)
lead="" proj_lead=""
cleanup() {
  [ -z "$lead" ] || kill "$lead" 2>/dev/null || true
  [ -z "$proj_lead" ] || kill "$proj_lead" 2>/dev/null || true
  # What a watch started can still be writing as it ends.
  rm -rf "$work" 2>/dev/null || { sleep 1; rm -rf "$work"; }
}
trap cleanup EXIT
export HOME="$work/home" CLAUDE_CONFIG_DIR="$work/claude" ANDERTON_HANDOFF_DIR="$work/handoff" ANDERTON_CODEX_ACCOUNTS="$work/none"
export GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1 FAKE="$work/fake" ANDERTON_START_WAIT=5 ANDERTON_AGY_READY_WAIT=6
unset CODEX_HOME
mkdir -p "$HOME" "$CLAUDE_CONFIG_DIR/sessions" "$work/bin" "$FAKE/pulls" "$work/codex-one" "$work/codex-two"

# herdr: each tab has one pane. An agent is $FAKE/agent.<pane>, its kind, status and arguments on a line each; a pane
# without one shows a shell, and a command run there writes to its screen.
cat > "$work/bin/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/herdr.log"
case "$1 $2" in
  "tab create")
    n=$(($(cat "$FAKE/panes" 2>/dev/null || echo 0) + 1)); echo "$n" > "$FAKE/panes"; : > "$FAKE/screen.p$n"
    printf '{"result":{"tab":{"tab_id":"t%s"},"root_pane":{"pane_id":"p%s"}}}\n' "$n" "$n" ;;
  "tab get") echo '{"error":{"code":"tab_not_found"}}'; exit 1 ;;
  "tab close") rm -f "$FAKE/agent.p${3#t}" "$FAKE/screen.p${3#t}" ;;
  "pane run") eval "$4" >> "$FAKE/screen.$3" 2>&1 ;;
  "pane read" | "agent read") cat "$FAKE/screen.$3" ;;
  "pane get")
    if [ -e "$FAKE/screen.$3" ]; then printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "$3"
    else echo '{"error":{"code":"pane_not_found"}}'; exit 1; fi ;;
  "pane close") rm -f "$FAKE/agent.$3" "$FAKE/screen.$3" ;;
  "pane process-info")
    jq -Rn '[inputs] | {result: {process_info: {foreground_processes: [{pid: (env.FAKE_PID | tonumber), name: .[0], argv: ([.[0]] + .[2:])}]}}}' "$FAKE/agent.$4" ;;
  "agent start")
    [ ! -e "$FAKE/start-fails" ] || { echo '{"error":{"code":"agent_not_ready"}}'; exit 1; }
    kind=$5 pane=$7
    while [ "$1" != -- ]; do shift; done
    shift
    { printf '%s\n' "$kind" idle; [ $# = 0 ] || printf '%s\n' "$@"; } > "$FAKE/agent.$pane"
    if [ "$kind" = agy ]; then cp "$FAKE/agy-screen" "$FAKE/screen.$pane"; fi ;;
  "agent prompt") printf '%s' "$4" > "$FAKE/prompt.$3" ;;
  "agent get")
    [ -e "$FAKE/agent.$3" ] || { echo '{"error":{"code":"agent_not_found"}}' >&2; exit 1; }
    jq -Rn --arg pane "$3" '[inputs] | {result: {agent: {agent: .[0], agent_status: .[1], pane_id: $pane, state_change_seq: 7}}}' "$FAKE/agent.$3" ;;
  *) exit 1 ;;
esac
STUB
# claude: as the real one, it makes a new cloud session only without --print, and messages an existing one only with it.
cat > "$work/bin/claude" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = agents ]; then
  # $FAKE/slow holds a spawn between its reservation and its launch.
  [ ! -e "$FAKE/slow" ] || sleep 2
  echo '[]'; exit 0
fi
for arg; do printf '<%s>\n' "$arg"; done > "$FAKE/claude.args"
pwd -P > "$FAKE/claude.cwd"
print=""
for arg; do [ "$arg" != -p ] || print=1; done
case "$print:$*" in
  "1:-p --cloud session_"*) cat > "$FAKE/claude.message"; echo '{"ok":true,"session_id":"session_01Example"}' ;;
  1:*) echo "Error: --cloud cannot be combined with --print." >&2; exit 1 ;;
  *) [ ! -e "$FAKE/claude-stuck" ] || { echo "Do you trust the files in this folder?"; exit 0; }
    printf '%s\n' "Created cloud session: example" "View: https://claude.ai/code/session_01Example?from=cli&m=0" \
      "Resume with: claude --teleport session_01Example" ;;
esac
STUB
# gh: the repository under its present name, and for each branch asked for the pull requests in $FAKE/pulls.
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$1 $2" >> "$FAKE/gh.log"
[ ! -e "$FAKE/gh-fails" ] || { echo "HTTP 502" >&2; exit 1; }
case "$1 $2" in
  "repo view") if [ -e "$FAKE/renamed" ]; then cat "$FAKE/renamed"; else echo "$3"; fi ;;
  "api graphql")
    out='{}' gh_owner="" gh_name=""
    for arg; do
      case $arg in
        owner=*) gh_owner=${arg#*=} ;;
        name=*) gh_name=${arg#*=} ;;
      esac
    done
    [ -z "$gh_owner$gh_name" ] || printf '%s/%s\n' "$gh_owner" "$gh_name" >> "$FAKE/gh.repos"
    for arg; do
      case $arg in b[0-9]*=*)
        branch_key=$(printf '%s' "${arg#*=}" | tr / _)
        if [ -d "$FAKE/pulls/${gh_owner}_${gh_name}" ]; then
          nodes=$(cat "$FAKE/pulls/${gh_owner}_${gh_name}/$branch_key" 2>/dev/null || echo '[]')
        else
          nodes=$(cat "$FAKE/pulls/$branch_key" 2>/dev/null || echo '[]')
        fi
        out=$(printf '%s' "$out" | jq -c --arg k "${arg%%=*}" --argjson n "$nodes" '.[$k] = {nodes: $n}') ;;
      esac
    done
    printf '{"data":{"repository":%s}}\n' "$out" ;;
  *) exit 1 ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' > "$work/bin/codex"
cp "$work/bin/codex" "$work/bin/agy"
cp "$work/bin/codex" "$work/bin/bun"
chmod +x "$work/bin"/*
export PATH="$work/bin:$PATH"
printf '%s\n' ">" "? for shortcuts      remote · example-owner-project (example-host) · Gemini Example · low" > "$FAKE/agy-screen"
# agy's guard, which spawn.sh checks before it starts any agy.
guard="$work/guard/plugins/workflow-agents/hooks"
mkdir -p "$HOME/.gemini/config" "$HOME/.gemini/antigravity-cli" "$guard"
: > "$HOME/.gemini/config/.migrated"
printf '#!/bin/sh\nexit 0\n' > "$guard/agy-guard.sh"
printf 'export const WATCHDOG_SECONDS = 3630;\n' > "$guard/agy-supervisor.ts"
"$scripts/agy-hooks.sh" register --guard "$work/guard" >/dev/null

git config --global user.name t
git config --global user.email t@example.invalid
git config --global init.defaultBranch main
git config --global "url.$work/origin.git.insteadOf" https://github.com/example-org/example-app.git
git init -q --bare "$work/origin.git"
repo="$work/example-checkouts/example-app"
git init -q "$repo"
git -C "$repo" commit -q --allow-empty -m one
git -C "$repo" remote add origin https://github.com/example-org/example-app.git
git -C "$repo" push -q origin main

envs="$CLAUDE_CONFIG_DIR/anderton/cloud-envs.json"
workers="$CLAUDE_CONFIG_DIR/anderton/workers"
mkdir -p "$workers"
config() { # config [jq filter]: the usual config, changed by the filter
  jq -n --arg one "$work/codex-one" --arg two "$work/codex-two" '{schemaVersion: 1,
    deny: ["example-org/denied-repo", "*denied-client*", "other-org/*"],
    defaults: {claude: "universal-default", agyByOwner: {"Example-Org": "example-owner-project"}},
    codexAccounts: {primary: {email: "primary@example.test", codexHome: $one}, secondary: {email: "secondary@example.test", codexHome: $two}},
    repos: {"Example-Org/example-app": {codex: {primary: "asenvcfg_example1", secondary: "env-example2"}}}}' | jq "${1:-.}" > "$envs"
}
config

failures=0
check() { # check <description> <command...>
  local what=$1
  shift
  if "$@"; then echo "ok   $what"; return 0; fi
  echo "FAIL $what (status ${status:-})"
  printf '%.1500s\n' "${out:-}" | sed 's/^/     | /'
  failures=$((failures + 1))
}
contains() { case $out in *"$1"*) return 0 ;; *) return 1 ;; esac; }
run() { # run <command...>: as the Anderton, in its repository and herdr pane; sets $out and $status
  set +e
  out=$(cd "$repo" && env CLAUDE_PID="$lead" CLAUDE_CODE_SESSION_ID=lead-1 HERDR_ENV=1 HERDR_WORKSPACE_ID=w1 \
    HERDR_SOCKET_PATH="$work/herdr.sock" "$@" 2>&1)
  status=$?
  set -e
}
spawn() { # spawn <args...>: with a one-line brief
  run "$scripts/spawn.sh" "$@" <<'BRIEF'
--Tidy the example module.
BRIEF
}
refused() { # refused <description> <text>: and no tab, no cloud CLI and no record came of it
  local text=$2
  check "$1" eval '[ "$status" -eq 1 ] && contains "$text" && [ ! -e "$FAKE/herdr.log" ] && [ ! -e "$FAKE/claude.args" ] &&
    [ -z "$(ls "$workers")" ]'
}
field() { jq -r "$2" "$workers/$1.json"; }
pane_of() { field "$1" .pane; }

sleep 3600 >/dev/null 2>&1 &
lead=$!
export FAKE_PID=$lead
printf '{"pid":%s,"startedAt":%s000,"sessionId":"lead-1","cwd":"%s","name":"lead","status":"idle"}\n' "$lead" "$(date +%s)" "$repo" > "$CLAUDE_CONFIG_DIR/sessions/$lead.json"
run "$scripts/claim.sh"
check "the test's session holds the repository" [ "$status" -eq 0 ]
try() { spawn --cloud --provider "${1:-claude}" --model "${2:-opus}" --effort low "${@:3}" refused-one; } # try [provider] [model] [args...]

# The deny list comes first, whatever the URL looks like and whatever --env says.
origin_is() { git -C "$repo" config remote.origin.url "$1"; }
while read -r url rule; do
  origin_is "$url"
  try claude opus --env ccpool_example
  refused "$url is refused by the deny rule $rule" "deny rule '$rule'"
done <<'URLS'
https://github.com/example-org/denied-repo.git example-org/denied-repo
https://user:test@GitHub.com/Example-Org/Denied-Repo/ example-org/denied-repo
git@github.com:Example-Org/Denied-Repo.git example-org/denied-repo
ssh://git@github.com/example-org/denied-repo example-org/denied-repo
ssh://git@ssh.github.com:443/Other-Org/anything.git other-org/*
https://github.com/example-org/the-Denied-Client-app *denied-client*
URLS
check "and gh was not asked about any of them" [ ! -e "$FAKE/gh.log" ]
origin_is https://github.com/example-org/example-app.git
config '.deny = ["*/Example-CHECKOUTS/*"]'
try codex default
refused "a deny rule also matches the repository's folder, in any case" "deny rule '*/example-checkouts/*'"
config '.deny = ["example-org/new-name"]'
echo Example-Org/New-Name > "$FAKE/renamed"
try
refused "and the name GitHub now has for a renamed repository" "deny rule 'example-org/new-name'"
rm "$FAKE/renamed"

# A config that is missing or not of the documented shape denies everything.
rm "$envs"
try
refused "no cloud-envs.json refuses" "there is no $envs"
while IFS= read -r bad; do
  printf '%s\n' "$bad" > "$envs"
  try claude opus --env ccpool_example
  refused "cloud-envs.json holding $bad refuses" "is not one JSON object of the shape"
done <<'BAD'
{"schemaVersion": 1, "deny": [
{"schemaVersion": 1}
{"schemaVersion": 2, "deny": []}
{"schemaVersion": 1, "deny": "other-org/*"}
{"schemaVersion": 1, "deny": [""]}
{"schemaVersion": 1, "deny": ["example-org/example-app"], "deny": []}
{"schemaVersion": 01, "deny": []}
{"schemaVersion": 1, "deny": [], "note": NaN}
{"schemaVersion": 1, "deny": [], "note": -Infinity}
{"schemaVersion": 1, "deny": []} {"schemaVersion": 1, "deny": ["other-org/*"]}
{"schemaVersion": 1, "deny": [], "repos": {"example-org/example-app": "env-example"}}
{"schemaVersion": 1, "deny": [], "repos": {"example-org/example-app": {"codexAccount": 1}}}
{"schemaVersion": 1, "deny": [], "repos": {"example-org/example-app": {"codexAccount": null}}}
{"schemaVersion": 1, "deny": [], "repos": {"example-org/example-app": {"codexAccount": ""}}}
{"schemaVersion": 1, "deny": [], "repos": {"example-org/example-app": {"codexAccount": {"primary": "work"}}}}
{"schemaVersion": 1, "deny": [], "defaults": {"codexAccountByOwner": "work"}}
{"schemaVersion": 1, "deny": [], "defaults": {"codexAccountByOwner": ["work"]}}
{"schemaVersion": 1, "deny": [], "defaults": {"codexAccountByOwner": {"example-org": true}}}
{"schemaVersion": 1, "deny": [], "defaults": {"codexAccountByOwner": {"example-org": null}}}
{"schemaVersion": 1, "deny": [], "defaults": {"claude": "universal-default", "codexAccountByOwner": {"Example-Org": "secondary", "example-org": "primary"}}}
{"schemaVersion": 1, "deny": [], "defaults": {"claude": "universal-default", "agyByOwner": {"Example-Org": "example-project", "example-org": "another-project"}}}
{"schemaVersion": 1, "deny": [], "repos": {"Example-Org/example-app": {"agy": "example-project"}, "example-org/Example-App": {"codexAccount": "primary"}}}
BAD
ln -sf "$work/gone.json" "$envs"
try
refused "and so does a link whose target is gone" "is not one JSON object of the shape"
rm "$envs"
config

# What the plan cannot settle is refused, never guessed.
origin_is https://git.example.test/example-org/example-app.git
try
refused "an origin that is not on GitHub is refused" "is not a github.com repository"
origin_is https://github.com/example-org/example-app.git
touch "$FAKE/gh-fails"
try
refused "a repository gh cannot read is refused, since its reports could not be read" "gh could not read example-org/example-app"
rm "$FAKE/gh-fails"
try claude opus --env env_example1
refused "an environment claude --environment does not take is refused" "takes only a self-hosted environment"
try codex default --env asenvcfg_example1
refused "so is a Codex web settings id given by hand" "codex --env does not take"
config '.defaults = {}'
try
refused "no environment for the provider is refused, naming the file and --env" "no claude environment for example-org/example-app: add one to $envs (repos or defaults), or pass --env"
config '.repos["Example-Org/example-app"].codex = {secondary: "env-example2"}'
try codex default
refused "a repository mapped only for another Codex account is refused" "no Codex environment for account 'primary', only for: secondary"
config
try codex default --codex-account third
refused "and so is an account the config does not name" "no Codex account 'third'"

# The Codex account: --codex-account, then the repository's, its owner's, the one CODEX_HOME names, then primary.
mkdir -p "$work/codex-personal"
accounts() { # accounts [jq filter]: the usual config with a third account and no environments, changed by the filter
  config '.repos = {} | .codexAccounts.personal = {codexHome: "'"$work"'/codex-personal"} | '"${1:-.}"
}
planned() { # planned <description> <account> <home> [--codex-account]: what the plan settles on
  local want="$2 $3"
  run "$scripts/cloud-worker.sh" plan "$repo" codex "" "${4:-}" origin/main
  check "$1" eval '[ "$status" -eq 0 ] && [ "$(printf "%s" "$out" | jq -r "[.account, .codexHome] | join(\" \")")" = "$want" ]'
}
owner='.defaults.codexAccountByOwner = {"other-owner": "secondary", "EXAMPLE-Org": "personal"}'
own='.repos["EXAMPLE-Org/Example-App"] = {codexAccount: "secondary"}'
accounts
planned "with no default account and no CODEX_HOME, primary is used" primary "$work/codex-one"
CODEX_HOME="$work/codex-two" planned "and with CODEX_HOME, its account" secondary "$work/codex-two"
CODEX_HOME="$work/none" planned "but primary when CODEX_HOME is no account's" primary "$work/codex-one"
accounts '.defaults.codexAccountByOwner = {"other-owner": "personal"} | .repos["example-org/other-app"] = {codexAccount: "personal"}'
CODEX_HOME="$work/codex-two" planned "another owner's or repository's default account changes nothing" secondary "$work/codex-two"
accounts "$owner"
planned "the owner's default account is used, in any case" personal "$work/codex-personal"
CODEX_HOME="$work/codex-two" planned "even when CODEX_HOME names another" personal "$work/codex-personal"
accounts "$owner | $own"
CODEX_HOME="$work/codex-personal" planned "the repository's own comes before its owner's, in any case" secondary "$work/codex-two"
CODEX_HOME="$work/codex-two" planned "and --codex-account before both" primary "$work/codex-one" primary
accounts "$owner"' | .repos["example-org/example-app"] = {agy: "another-project"}'
planned "a repository's entry without an account leaves it to the owner's" personal "$work/codex-personal"
accounts "$own"' | .repos["EXAMPLE-Org/Example-App"].codex = {primary: "env-example1", secondary: "env-example2"}'
planned "the repository's account also decides its environment" secondary "$work/codex-two"
check "which the plan names" [ "$(printf '%s' "$out" | jq -r .env)" = env-example2 ]
# Renamed or moved on GitHub since it was cloned: its present name first, then origin's.
echo New-Owner/New-Name > "$FAKE/renamed"
accounts "$owner"
planned "a moved repository falls back to the owner origin names" personal "$work/codex-personal"
accounts "$owner"' | .defaults.codexAccountByOwner["new-owner"] = "secondary"'
planned "after its present owner" secondary "$work/codex-two"
accounts "$own"' | .defaults.codexAccountByOwner = {"new-owner": "personal"}'
planned "and to the repository origin names, before any owner" secondary "$work/codex-two"
accounts "$own"' | .repos["new-owner/new-name"] = {codexAccount: "personal"}'
planned "after its present name" personal "$work/codex-personal"
rm "$FAKE/renamed"
# A default account the config lacks is refused, not passed over for the next.
accounts '.defaults.codexAccountByOwner = {"example-org": "missing"}'
CODEX_HOME="$work/codex-two" try codex default
refused "an owner's default account the config does not name is refused" "$envs names no Codex account 'missing'"
accounts "$owner"' | .repos["example-org/example-app"] = {codexAccount: "missing"}'
CODEX_HOME="$work/codex-two" try codex default
refused "and so is a repository's" "$envs names no Codex account 'missing'"
planned "unless --codex-account names another" secondary "$work/codex-two" secondary
accounts "$owner"' | .codexAccounts.personal.codexHome = "'"$work"'/gone"'
try codex default
refused "a default account whose home is gone is refused" "the codexHome of Codex account 'personal' in $envs is not a directory"
for from in '.defaults.codexAccountByOwner = {"example-org": "primary"}' '.repos["example-org/example-app"] = {codexAccount: "primary"}'; do
  accounts "$from | del(.codexAccounts.primary)"
  CODEX_HOME="$work/codex-two" planned "primary needs no entry as a default account: $from" primary ""
  accounts "$from | del(.codexAccounts)"
  planned "nor any codexAccounts" primary ""
done
accounts 'del(.codexAccounts.primary)'
planned "nor when nothing names it" primary ""
try codex default --codex-account primary
refused "but --codex-account primary does" "no Codex account 'primary'"
config

git -C "$repo" branch -q only-here
try claude opus --base only-here
refused "a base that was never pushed is refused" "origin has no branch 'only-here'"
git -C "$repo" commit -q --allow-empty -m two
try claude opus --base main
refused "a base with local commits origin lacks is refused" "local branch 'main' has commits origin does not"
try
refused "the default one too" "local branch 'main' has commits origin does not"
rm -f "$FAKE/gh.log"
for bad_mode in bypassPermissions manual unknown ""; do
  spawn --cloud --provider claude --model opus --effort low --mode "$bad_mode" refused-one
  check "Claude cloud refuses --mode '$bad_mode'" eval '[ "$status" -eq 2 ] && [ ! -e "$FAKE/herdr.log" ] && [ ! -e "$FAKE/claude.args" ] && [ ! -e "$FAKE/gh.log" ] && [ -z "$(ls "$workers")" ]'
done
for other_provider in codex agy; do
  spawn --cloud --provider "$other_provider" --model default --effort low --mode auto refused-one
  check "$other_provider cloud refuses --mode" eval '[ "$status" -eq 2 ] && contains "Omit --mode." && [ ! -e "$FAKE/herdr.log" ] && [ ! -e "$FAKE/gh.log" ] && [ -z "$(ls "$workers")" ]'
done
for any_provider in claude codex agy; do
  speed_model=default
  [ "$any_provider" != claude ] || speed_model=opus
  spawn --cloud --provider "$any_provider" --model "$speed_model" --effort low --speed fast refused-one
  check "$any_provider cloud refuses --speed" eval '[ "$status" -eq 2 ] && contains "Omit --speed." && [ ! -e "$FAKE/herdr.log" ] && [ ! -e "$FAKE/gh.log" ] && [ -z "$(ls "$workers")" ]'
done
spawn --model opus --effort low --branch topic refused-one
check "and --branch without --cloud" eval '[ "$status" -eq 2 ] && contains "go with --cloud" && [ -z "$(ls "$workers")" ]'

# Claude: the session is made from the tab, then the tab attaches to it.
spawn --cloud --provider claude --model opus --effort high --base origin/main cloud-claude
check "a Claude cloud worker starts from what is pushed when --base names origin's branch" [ "$status" -eq 0 ]
check "with no worktree" eval '[ "$(git -C "$repo" worktree list | wc -l)" -eq 1 ] && [ "$(ls "$work/example-checkouts")" = example-app ]'
check "a new session from the brief, on that base, with its model, default auto mode and effort" eval '
  [ "$(tail -n 10 "$FAKE/claude.args" | tr "\n" " ")" = "<--model> <opus> <--permission-mode> <auto> <--effort> <high> <--ref> <main> <-n> <cloud-claude> " ] &&
  grep -qxF -- "--Tidy the example module." "$FAKE/claude.args" && grep -qF "open a pull request against main" "$FAKE/claude.args"'
check "its tab attached to that session" [ "$(tr '\n' ' ' < "$FAKE/agent.$(pane_of cloud-claude)")" = "claude idle --cloud session_01Example " ]
check "and its record says where it runs, with nothing that would be looked for on this machine" eval '
  [ "$(field cloud-claude "[.mode, .provider, .repo, .branch, .base, .cloudEnv, .cloudSessionId, .cloudUrl, .worktree, has(\"dir\"), has(\"claudeLaunchId\")] | map(tostring) | join(\" \")")" = \
    "cloud claude example-org/example-app anderton/cloud-claude main universal-default session_01Example https://claude.ai/code/session_01Example false false false" ]'
check "leaving neither its brief nor its launcher behind" eval '! ls "$workers" | grep -qv "[.]json$"'
for cloud_mode in auto acceptEdits default plan; do
  worker_name="cloud-mode-$(printf '%s' "$cloud_mode" | tr '[:upper:]' '[:lower:]')"
  spawn --cloud --provider claude --model opus --effort low --base origin/main --mode "$cloud_mode" "$worker_name"
  check "a Claude cloud worker with --mode $cloud_mode passes --permission-mode $cloud_mode" eval '[ "$status" -eq 0 ] &&
    [ "$(tail -n 10 "$FAKE/claude.args" | tr "\n" " ")" = "<--model> <opus> <--permission-mode> <$cloud_mode> <--effort> <low> <--ref> <main> <-n> <$worker_name> " ]'
  run "$scripts/retire.sh" "$worker_name"
  check "and retires cleanly ($worker_name)" eval '[ "$status" -eq 0 ] && [ ! -e "$workers/$worker_name.json" ]'
done
touch "$FAKE/start-fails"
spawn --cloud --provider claude --model opus --effort high --base origin/main --env ccpool_example --branch topic/two cloud-pool
check "a tab that does not attach leaves the worker running, with how to attach it" eval '[ "$status" -eq 0 ] && contains "claude --cloud session_01Example" &&
  [ "$(field cloud-pool .branch)" = topic/two ]'
check "and a self-hosted environment is passed on" eval '[ "$(tail -n 2 "$FAKE/claude.args" | tr "\n" " ")" = "<--environment> <ccpool_example> " ]'
rm "$FAKE/start-fails"
run "$scripts/retire.sh" cloud-pool
check "retiring it leaves a tab that does not show it open" eval '[ "$status" -eq 0 ] && contains "Left herdr pane" && [ ! -e "$workers/cloud-pool.json" ]'
touch "$FAKE/claude-stuck"
ANDERTON_START_WAIT=1 spawn --cloud --provider claude --model opus --effort high --base origin/main cloud-stuck
check "a Claude that waits at a prompt fails the spawn, its screen shown and its tab and record kept" eval '[ "$status" -eq 1 ] &&
  contains "Do you trust the files" && [ -e "$FAKE/screen.$(pane_of cloud-stuck)" ]'
rm "$FAKE/claude-stuck"
run "$scripts/retire.sh" cloud-stuck

# Codex: the account decides the home and the environment; a web settings id leaves the environment to Codex.
spawn --cloud --provider codex --model default --effort high --base origin/main cloud-codex
check "a Codex cloud worker starts on the primary account, with no --env for a web settings id" eval '[ "$status" -eq 0 ] &&
  [ "$(tr "\n" " " < "$FAKE/agent.$(pane_of cloud-codex)")" = "codex idle --cloud " ] && grep -q "^tab create .*--env CODEX_HOME=$work/codex-one" "$FAKE/herdr.log"'
check "gets its brief in its tab" grep -qF "push it to that repository, not to a fork" "$FAKE/prompt.$(pane_of cloud-codex)"
check "and no claim that --effort applied" eval 'contains "which --effort cannot set" && [ "$(field cloud-codex "[.effort, .cloudEnv, .cloudAccount] | map(tostring) | join(\" \")")" = "null null primary" ]'
spawn --cloud --provider codex --model default --effort high --base origin/main --codex-account secondary cloud-second
check "--codex-account picks the other account's home and environment" eval '[ "$status" -eq 0 ] &&
  [ "$(tr "\n" " " < "$FAKE/agent.$(pane_of cloud-second)")" = "codex idle --cloud --env env-example2 " ] && tail -n 20 "$FAKE/herdr.log" | grep -q "CODEX_HOME=$work/codex-two"'
spawn --cloud --provider codex --model default --effort high --base origin/main --branch anderton/cloud-second cloud-third
check "a branch another cloud worker reports on is refused" eval '[ "$status" -eq 1 ] && contains "works on branch anderton/cloud-second" && [ ! -e "$workers/cloud-third.json" ]'
touch "$FAKE/slow"
for name in race-one race-two; do
  (spawn --cloud --provider codex --model default --effort high --base origin/main --branch topic/race "$name"; printf '%s\n' "$status $out" > "$work/$name.out") &
  racers="${racers:-} $!"
done
# shellcheck disable=SC2086 # one pid per word
wait $racers
rm "$FAKE/slow"
out=$(cat "$work/race-one.out" "$work/race-two.out")
check "of two spawns at once on one branch, one starts and the other is refused" eval '[ "$(grep -c "^0 Started" <<< "$out")" -eq 1 ] &&
  [ "$(grep -c "^1 .*works on branch topic/race" <<< "$out")" -eq 1 ] && [ "$(ls "$workers" | grep -c "^race-.*[.]json$")" -eq 1 ]'
for name in race-one race-two; do
  [ ! -e "$workers/$name.json" ] || run "$scripts/retire.sh" "$name"
done
CODEX_HOME="$work/codex-two" spawn --cloud --provider codex --model default --effort high --base origin/main cloud-active
check "and without it, the account this session runs on is used" [ "$(field cloud-active .cloudAccount)" = secondary ]
run "$scripts/retire.sh" cloud-active
config '.defaults.codexAccountByOwner = {"example-org": "secondary"}'
CODEX_HOME="$work/codex-one" spawn --cloud --provider codex --model default --effort high --base origin/main cloud-owner
check "the owner's default account gives the tab its home, whatever CODEX_HOME is" eval '[ "$status" -eq 0 ] &&
  [ "$(field cloud-owner .cloudAccount)" = secondary ] &&
  grep -q "^tab create .*--label cloud-owner .*--env CODEX_HOME=$work/codex-two" "$FAKE/herdr.log"'
run "$scripts/retire.sh" cloud-owner
config

# agy: the project comes from the repository's owner.
spawn --cloud --provider agy --model default --effort low --base origin/main cloud-agy
check "an agy cloud worker runs as a remote agent in its owner's project" eval '[ "$status" -eq 0 ] && ! contains "warning: agy shows" &&
  [ "$(sed -n "3,7p" "$FAKE/agent.$(pane_of cloud-agy)" | tr "\n" " ")" = "--remote-agent --project example-owner-project --effort low " ]'
sed 's/example-owner-project/Another Project/' "$FAKE/agy-screen" > "$work/other" && mv "$work/other" "$FAKE/agy-screen"
spawn --cloud --provider agy --model default --effort low --base origin/main cloud-other
check "and says so when agy opened another project instead" contains "agy shows the remote project 'Another Project', not 'example-owner-project'"
run "$scripts/retire.sh" cloud-other

run "$scripts/waiting.sh" --workers
check "waiting.sh --workers lists each with its provider, repository and branch" contains \
  "$workers/cloud-codex.json	cloud, codex, example-org/example-app@anderton/cloud-codex, model default"
for list in codex agy transcript; do
  run "$scripts/waiting.sh" "--$list-workers"
  check "none is in the list of $list workers on this machine" [ "$status:$out" = "0:" ]
done
run "$scripts/waiting.sh"
check "and cloud-envs.json, which sits beside the claims, is not taken for one" eval '[ "$status" -eq 0 ] && ! contains cloud-envs'

# Pull requests. A comment counts when its author can write to the repository, and a fork's pull request never does.
pull() { # pull <number> [fork] [more]: its comments, one JSON object a line, on stdin
  jq -sc --argjson n "$1" --argjson fork "${2:-false}" --argjson more "${3:-false}" '[{number: $n, url: "https://github.com/example-org/example-app/pull/\($n)", state: "OPEN",
    isCrossRepository: $fork, headRefOid: "abc", author: {login: "example-dev"}, comments: {pageInfo: {hasPreviousPage: $more}, nodes: .}, commits: {nodes: [{commit: {statusCheckRollup: {state: "SUCCESS"}}}]}}]'
}
comment() { # comment <n> <body> [author] [association]: made <n> minutes into a later year
  jq -nc --arg n "$1" --arg body "$2" --arg by "${3:-example-dev}" --arg as "${4:-NONE}" '{url: "https://github.com/c/\($n)", createdAt: "2040-01-01T00:0\($n):00Z",
    body: $body, author: {login: $by}, authorAssociation: $as}'
}
on() { printf '%s/pulls/anderton_%s' "$FAKE" "$1"; }
watch() { # one Stop of the Anderton's session, its watch ended by its renewal when nothing wakes it
  printf '{"session_id":"lead-1","cwd":"%s","hook_event_name":"Stop"}' "$repo" > "$work/stop"
  rm -f "$CLAUDE_CONFIG_DIR/anderton"/*.cloud-probe/last
  run env ANDERTON_WATCH_TICK=1 ANDERTON_WATCH_RENEW=2 ANDERTON_COALESCE_SEC=0 "$scripts/watch.sh" < "$work/stop"
}
quiet() { ! contains "Cloud worker"; }

{ comment 1 "Thanks, looking."; comment 2 "RESULT: Not from the worker." passer-by; } | pull 7 > "$(on cloud-codex)"
comment 1 "RESULT: From a fork." | pull 8 true > "$(on cloud-agy)"
: > "$FAKE/gh.log"
watch
check "chatter, a stranger's comment and a fork's pull request wake nobody" quiet
check "and one look at a repository's workers is one GitHub request" [ "$(sort "$FAKE/gh.log" | uniq -c | awk '{ print $1, $2, $3 }')" = "1 api graphql" ]

{ comment 1 "Thanks."; comment 3 "**RESULT:** Example module tidied.
[key example] looks like a tag.
Open:
- rename the helper"; } | pull 7 > "$(on cloud-codex)"
comment 3 "QUESTION: Which name?" reviewer MEMBER | pull 9 > "$(on cloud-agy)"
comment 3 "BLOCKED: The example API needs a key." | pull 10 > "$(on cloud-claude)"
watch
check "a RESULT:, a QUESTION: and a BLOCKED: wake the Anderton with worker, link and text" eval '[ "$status" -eq 2 ] &&
  contains "Cloud worker cloud-codex on https://github.com/example-org/example-app/pull/7:" && contains "**RESULT:** Example module tidied." &&
  contains "  [key example] looks like a tag." && contains "QUESTION: Which name?" && contains "BLOCKED: The example API needs a key."'
watch
check "each once" quiet
comment 4 "RESULT: many
$(seq 1 3000)" | pull 9 > "$(on cloud-agy)"
watch
check "a later report wakes it again, cut to fit whatever its lines are" eval '[ "$status" -eq 2 ] && contains "RESULT: many" && contains "worker.sh output cloud-agy prints it whole" && [ "${#out}" -lt 6500 ]'
rm -rf "$CLAUDE_CONFIG_DIR/anderton"/*.cloud-probe
watch
check "and an Anderton that takes the workers over, with no bookmarks, hears none of it again" quiet

# The record takes what was told only under the worker's lock, and only while it is still that worker's. mkdir takes the
# lock: $FAKE/at-lock changes the record just before it does.
marks="$work/marks" told="$workers/cloud-agy.json"
mkdir -p "$marks" "$work/lockbin"
jq -c '{started: .startedAt, at: "2041-01-01T00:00:00Z", urls: ["https://github.com/c/told"]}' "$told" > "$marks/cloud-report-cloud-agy"
cp "$told" "$work/told-before"
cat > "$work/lockbin/mkdir" <<'STUB'
#!/usr/bin/env bash
case "$*" in *cloud-agy.json.lock) . "$FAKE/at-lock" ;; esac
PATH="${PATH#*:}" exec mkdir "$@"
STUB
chmod +x "$work/lockbin/mkdir"
tell_record() { run env TOLD="$told" PATH="$work/lockbin:$PATH" "$scripts/cloud-worker.sh" told "$marks"; }
: > "$FAKE/at-lock"
mkdir "$told.lock"
tell_record
check "a record whose lock another operation holds is left as it was, and so is the lock" eval 'cmp -s "$told" "$work/told-before" && [ -d "$told.lock" ]'
rmdir "$told.lock"
echo 'jq -c ".startedAt = \"2030-01-01T00:00:00Z\"" "$TOLD" > "$TOLD.new" && mv "$TOLD.new" "$TOLD"' > "$FAKE/at-lock"
tell_record
check "one replaced by a new worker of that name before the lock is not given the old one's place" eval '[ "$(field cloud-agy .startedAt)" = 2030-01-01T00:00:00Z ] &&
  [ "$(field cloud-agy .cloudLastCommentAt)" = "$(jq -r .cloudLastCommentAt "$work/told-before")" ]'
cp "$work/told-before" "$told"
echo 'rm -f "$TOLD"' > "$FAKE/at-lock"
tell_record
check "one retired before the lock is not made again" eval '[ ! -e "$told" ] && ! ls "$workers" | grep -q "^cloud-agy[.]json"'
cp "$work/told-before" "$told"
: > "$FAKE/at-lock"
tell_record
check "and undisturbed it takes the place and its comments" [ "$(field cloud-agy '[.cloudLastCommentAt, .cloudLastCommentUrls[]] | join(" ")')" = "2041-01-01T00:00:00Z https://github.com/c/told" ]
cp "$work/told-before" "$told"
# jq takes the record of a worker that is retired right then, listed before the other.
mkdir -p "$work/jqbin"
cat > "$work/jqbin/jq" <<'STUB'
#!/usr/bin/env bash
case "$*" in *cloud-aaa.json*) rm -f "$RETIRED" ;; esac
PATH="${PATH#*:}" exec jq "$@"
STUB
chmod +x "$work/jqbin/jq"
cp "$told" "$workers/cloud-aaa.json"
cp "$marks/cloud-report-cloud-agy" "$marks/cloud-report-cloud-aaa"
run env RETIRED="$workers/cloud-aaa.json" PATH="$work/jqbin:$PATH" "$scripts/cloud-worker.sh" told "$marks"
check "a worker retired as its place is read does not keep the next one's from its record" eval '[ "$status" -eq 0 ] && [ ! -e "$workers/cloud-aaa.json" ] &&
  [ "$(field cloud-agy .cloudLastCommentAt)" = 2041-01-01T00:00:00Z ]'
cp "$work/told-before" "$told"

# A report is marked as told only once it was: a sweep whose output went nowhere offers it again.
for name in cloud-codex cloud-agy cloud-claude; do
  jq -c '.cloudLastCommentAt = "2039-01-01T00:00:00Z" | .cloudLastCommentUrls = []' "$workers/$name.json" > "$work/earlier" && mv "$work/earlier" "$workers/$name.json"
done
mkdir -p "$work/state" "$work/stage"
sweep() { run env ANDERTON_PROBE_STATE="$work/state" ANDERTON_PROBE_STAGE="$work/stage" "$scripts/cloud-worker.sh" sweep; }
sweep
first=$out
sweep
check "a report whose bookmark was not committed is told again" eval '[ -n "$first" ] && [ "$out" = "$first" ]'
broken="$workers/cloud-second.json"
mv "$broken" "$work/kept" && printf '{"mode":"cloud","provider":"codex","repo":"example-org/example-app","branch":"b","root":"%s","spawnerScope":null,"name":"cloud-second"}' "$repo" > "$broken"
rm -f "$work/stage"/*
touch "$work/stage/cloud-tab-cloud-second" && chmod 400 "$work/stage/cloud-tab-cloud-second"
sweep
check "a report is printed even when a later worker of the sweep fails" contains "RESULT:"
mv "$work/kept" "$broken"
rm -f "$work/stage"/*
sweep
mv "$work/stage"/* "$work/state/"
sweep
check "and not once it was" [ "$status:$out" = "0:" ]
touch "$FAKE/gh-fails"
sweep
check "a GitHub that does not answer fails the probe, so the watch can say so" eval '[ "$status" -ne 0 ] && contains "could not read the pull requests of cloud workers in example-org/example-app"'
rm "$FAKE/gh-fails"

# A tab that ended under a worker with no RESULT: yet; a Claude session goes on without one.
rm "$FAKE/agent.$(pane_of cloud-second)" "$FAKE/agent.$(pane_of cloud-codex)" "$FAKE/agent.$(pane_of cloud-claude)"
watch
check "a tab that no longer shows a worker with no RESULT: wakes the Anderton, and no other ended tab does" eval '[ "$status" -eq 2 ] &&
  contains "Cloud worker cloud-second has no RESULT: yet" && ! contains "cloud-codex" && ! contains "cloud-claude"'
watch
check "once" quiet
agent() { # agent <name> <status> <args...>: what its tab shows
  local pane
  pane=$(pane_of "$1")
  shift
  printf '%s\n' "$@" > "$FAKE/agent.$pane"
}
agent cloud-second codex blocked --cloud
run "$scripts/waiting.sh" --blocked
check "a cloud worker that waits on a person in its tab is listed" contains "=== cloud-second (cloud codex, blocked on a person in herdr pane"

# worker.sh.
agent cloud-codex codex idle --cloud
run "$scripts/worker.sh" status cloud-codex
check "worker.sh status gives the tab, the pull request, its CI and its last report" [ "$(printf '%s' "$out" | jq -r '[.mode, .tab, .status, .pullRequest.number, .pullRequest.ci, .pullRequest.lastReport.kind] | join(" ")')" = "cloud running idle 7 SUCCESS RESULT" ]
run "$scripts/worker.sh" output cloud-agy
check "worker.sh output prints the last report whole" eval '[ "$status" -eq 0 ] && [ "${#out}" -gt 9000 ] && contains "3000" && contains "Screen read of herdr pane"'
run "$scripts/worker.sh" message cloud-claude -- "-n is the flag to keep."
check "a direction to Claude goes to its cloud session, without its tab" eval '[ "$status" -eq 0 ] && [ "$(cat "$FAKE/claude.message")" = "-n is the flag to keep." ] &&
  grep -qx "<session_01Example>" "$FAKE/claude.args"'
run "$scripts/worker.sh" message cloud-codex "Rebase it."
check "one to Codex goes through its tab" eval '[ "$status" -eq 0 ] && [ "$(cat "$FAKE/prompt.$(pane_of cloud-codex)")" = "Rebase it." ]'
agent cloud-codex codex working --cloud
run "$scripts/worker.sh" message cloud-codex "Too soon."
check "but not while it works" eval '[ "$status" -eq 1 ] && contains "is not idle" && [ "$(cat "$FAKE/prompt.$(pane_of cloud-codex)")" = "Rebase it." ]'
agent cloud-codex codex idle --cloud
run env FAKE_PID=$$ "$scripts/worker.sh" message cloud-codex "Wrong one."
check "nor to another Codex that took its place, in the cloud or not" eval '[ "$status" -eq 1 ] && contains "(replaced)" && [ "$(cat "$FAKE/prompt.$(pane_of cloud-codex)")" = "Rebase it." ]'

# retire.sh.
agent cloud-codex codex working --cloud
run "$scripts/retire.sh" cloud-codex
check "a last RESULT: with open items holds the retirement" eval '[ "$status" -eq 4 ] && contains "rename the helper" && [ -e "$workers/cloud-codex.json" ]'
run "$scripts/retire.sh" cloud-codex --ended "helper: dropped, not needed"
check "a worker mid-turn is not retired" eval '[ "$status" -eq 1 ] && contains "is not idle" && [ -e "$workers/cloud-codex.json" ]'
agent cloud-codex codex idle --cloud
closes=$(pane_of cloud-codex)
run "$scripts/retire.sh" cloud-codex --ended "helper: dropped, not needed"
check "an idle one whose items ended is: its tab closed, its record gone, the checkout untouched" eval '[ "$status" -eq 0 ] && [ ! -e "$FAKE/screen.$closes" ] &&
  [ ! -e "$workers/cloud-codex.json" ] && git -C "$repo" rev-parse -q --verify HEAD >/dev/null'
comment 5 "Chatter." | pull 11 false true > "$(on cloud-second)"
run "$scripts/retire.sh" cloud-second
check "one whose older comments were not read, with no RESULT: among the others, is held" eval '[ "$status" -eq 4 ] && contains "could not be read" && [ -e "$workers/cloud-second.json" ]'
touch "$FAKE/gh-fails"
run "$scripts/retire.sh" cloud-second
check "and one whose last report cannot be read is held" eval '[ "$status" -eq 4 ] && contains "could not be read" && [ -e "$workers/cloud-second.json" ]'
rm "$FAKE/gh-fails"
# Retire remaining workers from the single-repo section so cross-repo checks start clean.
run "$scripts/retire.sh" cloud-claude
run "$scripts/retire.sh" cloud-agy --ended "none"
agent cloud-second codex idle --cloud
run "$scripts/retire.sh" cloud-second --ended "none"

# Cross-repo cloud workers (--repo-dir): target another checkout while keeping the worker under the caller's claim.
git config --global "url.$work/other-origin.git.insteadOf" https://github.com/example-org/other-app.git
git init -q --bare "$work/other-origin.git"
other_repo="$work/example-checkouts/other-app"
git init -q "$other_repo"
git -C "$other_repo" commit -q --allow-empty -m one
git -C "$other_repo" remote add origin https://github.com/example-org/other-app.git
git -C "$other_repo" push -q origin main
non_git_dir="$work/not-a-git-repo"
mkdir -p "$non_git_dir"
plain_file="$work/not-a-dir"
: > "$plain_file"

rm -f "$FAKE/herdr.log" "$FAKE/claude.args" "$FAKE/gh.log" "$FAKE/gh.repos"
spawn --model opus --effort low --repo-dir "$other_repo" refused-one
check "--repo-dir without --cloud is refused" eval '[ "$status" -eq 2 ] && contains "go with --cloud" && [ -z "$(ls "$workers")" ]'
spawn --cloud --provider claude --model opus --effort low --repo-dir "" refused-one
check "empty --repo-dir is refused" eval '[ "$status" -eq 2 ] && contains "usage:" && [ -z "$(ls "$workers")" ]'
spawn --cloud --provider claude --model opus --effort low --repo-dir "$work/does-not-exist" refused-one
check "missing --repo-dir is refused" eval '[ "$status" -eq 2 ] && contains "is not a directory" && [ ! -e "$FAKE/herdr.log" ] && [ -z "$(ls "$workers")" ]'
spawn --cloud --provider claude --model opus --effort low --repo-dir "$plain_file" refused-one
check "non-directory --repo-dir is refused" eval '[ "$status" -eq 2 ] && contains "is not a directory" && [ ! -e "$FAKE/herdr.log" ] && [ -z "$(ls "$workers")" ]'
spawn --cloud --provider claude --model opus --effort low --repo-dir "$non_git_dir" refused-one
check "non-git --repo-dir is refused" eval '[ "$status" -eq 2 ] && contains "is not a Git checkout" && [ ! -e "$FAKE/herdr.log" ] && [ ! -e "$FAKE/gh.log" ] && [ -z "$(ls "$workers")" ]'
spawn --cloud --provider claude --model opus --effort low --repo-dir "$other_repo/.git" refused-one
check ".git directory --repo-dir is refused before gh runs" eval '[ "$status" -eq 2 ] && contains "is not a Git checkout" && [ ! -e "$FAKE/herdr.log" ] && [ ! -e "$FAKE/gh.log" ] && [ -z "$(ls "$workers")" ]'
spawn --cloud --provider claude --model opus --effort low --repo-dir "$work/other-origin.git" refused-one
check "bare repo --repo-dir is refused before gh runs" eval '[ "$status" -eq 2 ] && contains "is not a Git checkout" && [ ! -e "$FAKE/herdr.log" ] && [ ! -e "$FAKE/gh.log" ] && [ -z "$(ls "$workers")" ]'

config '.repos["example-org/other-app"] = {codex: {primary: "asenvcfg_other1", secondary: "env-other2"}, agy: "other-project"}'
printf '%s\n' ">" "? for shortcuts      remote · other-project (example-host) · Gemini Example · low" > "$FAKE/agy-screen"

spawn --cloud --provider claude --model opus --effort high --repo-dir "$other_repo" cross-claude
check "cross-repo Claude cloud worker spawns from the caller's repo against --repo-dir" eval '[ "$status" -eq 0 ] &&
  grep -q "^tab create .*--cwd $other_repo --label cross-claude " "$FAKE/herdr.log" &&
  [ "$(field cross-claude "[.root, .repo, .cloudDir, has(\"dir\")] | map(tostring) | join(\" \")")" = "$repo example-org/other-app $other_repo false" ]'

spawn --cloud --provider codex --model default --effort high --codex-account secondary --repo-dir "$other_repo" cross-codex
check "cross-repo Codex cloud worker opens its tab in --repo-dir with that account's home" eval '[ "$status" -eq 0 ] &&
  grep -q "^tab create .*--cwd $other_repo --label cross-codex .*--env CODEX_HOME=$work/codex-two" "$FAKE/herdr.log"'
check "and starts Codex with the target repo's environment" \
  [ "$(tr '\n' ' ' < "$FAKE/agent.$(pane_of cross-codex)")" = "codex idle --cloud --env env-other2 " ]
check "and records caller root, target repo, and cloudDir without dir" \
  [ "$(field cross-codex '[.root, .repo, .cloudDir, has("dir")] | map(tostring) | join(" ")')" = "$repo example-org/other-app $other_repo false" ]

spawn --cloud --provider agy --model default --effort low --repo-dir "$other_repo" cross-agy
agy_trusted=$(awk 'found { print; exit } $0 == "--settings" { found = 1 }' "$FAKE/agent.$(pane_of cross-agy)" | jq -r '.trustedWorkspaces[]' 2>/dev/null || true)
check "cross-repo agy cloud worker opens its tab in --repo-dir in its target project" eval '[ "$status" -eq 0 ] && ! contains "warning: agy shows" &&
  grep -q "^tab create .*--cwd $other_repo --label cross-agy " "$FAKE/herdr.log" &&
  grep -qxF -- "other-project" "$FAKE/agent.$(pane_of cross-agy)"'
check "and trusts --repo-dir in agy settings and records cloudDir" eval '[ "$agy_trusted" = "$other_repo" ] &&
  [ "$(field cross-agy "[.root, .repo, .cloudDir, has(\"dir\")] | map(tostring) | join(\" \")")" = "$repo example-org/other-app $other_repo false" ]'

run "$scripts/waiting.sh" --workers
check "waiting.sh --workers lists cross-repo workers under the caller's repo" eval '[ "$status" -eq 0 ] &&
  contains "cloud, claude, example-org/other-app@anderton/cross-claude" &&
  contains "cloud, codex, example-org/other-app@anderton/cross-codex" &&
  contains "cloud, agy, example-org/other-app@anderton/cross-agy"'
run "$scripts/waiting.sh" --cloud-workers
check "waiting.sh --cloud-workers lists cross-repo workers" eval '[ "$status" -eq 0 ] &&
  contains "$workers/cross-claude.json" && contains "$workers/cross-codex.json" && contains "$workers/cross-agy.json"'

mkdir -p "$FAKE/pulls/example-org_other-app"
comment 1 "RESULT: Cross-repo tidy.
Open: none" | jq -sc '[{number: 42, url: "https://github.com/example-org/other-app/pull/42", state: "OPEN",
  isCrossRepository: false, headRefOid: "def", author: {login: "example-dev"},
  comments: {pageInfo: {hasPreviousPage: false}, nodes: .},
  commits: {nodes: [{commit: {statusCheckRollup: {state: "SUCCESS"}}}]}}]' > "$FAKE/pulls/example-org_other-app/anderton_cross-claude"
rm -f "$FAKE/gh.repos" "$work/state"/* "$work/stage"/*
sweep
check "cloud-worker.sh sweep polls PRs on example-org/other-app for cross-repo workers" eval '[ "$status" -eq 0 ] &&
  grep -qx "example-org/other-app" "$FAKE/gh.repos" &&
  contains "Cloud worker cross-claude on https://github.com/example-org/other-app/pull/42:" &&
  contains "Cross-repo tidy."'

run "$scripts/worker.sh" status cross-claude
check "worker.sh status works for a cross-repo worker from the caller's repo" \
  [ "$(printf '%s' "$out" | jq -r '[.repo, .pullRequest.number, .pullRequest.lastReport.kind] | join(" ")')" = "example-org/other-app 42 RESULT" ]

rm -f "$FAKE/claude.cwd" "$FAKE/claude.message"
run "$scripts/worker.sh" message cross-claude "Follow up in other-app."
check "worker.sh message for cross-repo Claude runs in cloudDir" eval '[ "$status" -eq 0 ] &&
  [ "$(cat "$FAKE/claude.message")" = "Follow up in other-app." ] &&
  [ "$(cat "$FAKE/claude.cwd")" = "$other_repo" ]'

for name in cross-claude cross-codex cross-agy; do
  run "$scripts/retire.sh" "$name"
  check "retire.sh retires cross-repo worker $name from the caller's repo" eval '[ "$status" -eq 0 ] && [ ! -e "$workers/$name.json" ]'
done
check "retiring cross-repo workers leaves the target checkout untouched" eval 'git -C "$other_repo" rev-parse -q --verify HEAD >/dev/null'

# Linked worktree target: --repo-dir preserves the linked worktree toplevel instead of collapsing into the main checkout.
other_wt="$work/example-checkouts/wt-other-app"
git -C "$other_repo" worktree add -q --detach "$other_wt" main
mkdir -p "$other_wt/nested"
spawn --cloud --provider claude --model opus --effort high --repo-dir "$other_wt/nested" cross-wt
check "linked-worktree --repo-dir opens tab and records cloudDir at the worktree toplevel, not main checkout" eval '[ "$status" -eq 0 ] &&
  grep -q "^tab create .*--cwd $other_wt --label cross-wt " "$FAKE/herdr.log" &&
  [ "$(field cross-wt "[.root, .repo, .cloudDir, has(\"dir\")] | map(tostring) | join(\" \")")" = "$repo example-org/other-app $other_wt false" ]'
rm -f "$FAKE/claude.cwd" "$FAKE/claude.message"
run "$scripts/worker.sh" message cross-wt "Follow up in linked worktree."
check "worker.sh message for linked-worktree Claude runs in the worktree toplevel" eval '[ "$status" -eq 0 ] &&
  [ "$(cat "$FAKE/claude.message")" = "Follow up in linked worktree." ] &&
  [ "$(cat "$FAKE/claude.cwd")" = "$other_wt" ]'
run "$scripts/retire.sh" cross-wt
check "retire.sh retires linked-worktree worker cleanly" eval '[ "$status" -eq 0 ] && [ ! -e "$workers/cross-wt.json" ]'
git -C "$other_repo" worktree remove --force "$other_wt"

# deny_guard with --repo-dir: origin URL, folder name, symlink name, renamed repo, toplevel from subdir, and project scope.
denied_origin="$work/example-checkouts/denied-origin-app"
git init -q "$denied_origin"
git -C "$denied_origin" commit -q --allow-empty -m one
git -C "$denied_origin" remote add origin https://github.com/example-org/denied-repo.git

denied_folder="$work/example-checkouts/my-denied-client-checkout"
git init -q "$denied_folder"
git -C "$denied_folder" commit -q --allow-empty -m one
git -C "$denied_folder" remote add origin https://github.com/example-org/other-app.git
innocent_wt="$work/example-checkouts/innocent-wt"
git -C "$denied_folder" worktree add -q --detach "$innocent_wt" HEAD

denied_link="$work/example-checkouts/denied-client-link"
ln -s "$other_repo" "$denied_link"

denied_sub_repo="$work/example-checkouts/denied-sub-repo"
git init -q "$denied_sub_repo"
git -C "$denied_sub_repo" commit -q --allow-empty -m one
git -C "$denied_sub_repo" remote add origin https://github.com/example-org/other-app.git
mkdir -p "$denied_sub_repo/sub"

rm -f "$FAKE/herdr.log" "$FAKE/claude.args" "$FAKE/gh.log"
try claude opus --repo-dir "$denied_origin"
refused "--repo-dir to a denied origin URL is refused from an allowed repo" "deny rule 'example-org/denied-repo'"
try claude opus --repo-dir "$denied_folder"
refused "--repo-dir to a denied folder name is refused from an allowed repo" "deny rule '*denied-client*'"
try claude opus --repo-dir "$innocent_wt"
refused "--repo-dir to a linked worktree of a denied main checkout is refused even when the worktree folder is allowed" "deny rule '*denied-client*'"
try claude opus --repo-dir "$denied_link"
refused "--repo-dir through a symlink matching deny is refused even when its target is allowed" "deny rule '*denied-client*'"
config '.deny = ["*/example-checkouts/denied-client-link"]'
try claude opus --repo-dir "../denied-client-link"
refused "a relative --repo-dir symlink path resolves logically to match parent-anchored deny rule" "deny rule '*/example-checkouts/denied-client-link'"
check "and gh was not asked for any local --repo-dir denial" [ ! -e "$FAKE/gh.log" ]

config '.deny = ["example-org/renamed-other"]'
echo Example-Org/Renamed-Other > "$FAKE/renamed"
try claude opus --repo-dir "$other_repo"
refused "--repo-dir to a renamed GitHub repo matching deny is refused" "deny rule 'example-org/renamed-other'"
rm "$FAKE/renamed"

# Regression: cloud-worker.sh plan checks git -C "$root" rev-parse --show-toplevel, not caller's $PWD.
config '.deny = ["*/denied-sub-repo"]'
rm -f "$FAKE/gh.log"
run "$scripts/cloud-worker.sh" plan "$denied_sub_repo/sub" claude "" "" main
check "cloud-worker.sh plan checks target toplevel (not caller PWD) against deny" eval '[ "$status" -eq 1 ] &&
  contains "deny rule '\''*/denied-sub-repo'\''" && [ ! -e "$FAKE/gh.log" ]'

# Project Anderton whose scope matches deny is refused from spawning any cloud worker, even against an allowed repo.
config '.repos["example-org/other-app"] = {codex: {primary: "asenvcfg_other1"}}'
sleep 3600 >/dev/null 2>&1 &
proj_lead=$!
printf '{"pid":%s,"startedAt":%s000,"sessionId":"proj-1","cwd":"%s","name":"proj-lead","status":"idle"}\n' \
  "$proj_lead" "$(date +%s)" "$repo" > "$CLAUDE_CONFIG_DIR/sessions/$proj_lead.json"
run_proj() {
  set +e
  out=$(cd "$repo" && env CLAUDE_PID="$proj_lead" CLAUDE_CODE_SESSION_ID=proj-1 HERDR_ENV=1 HERDR_WORKSPACE_ID=w1 \
    HERDR_SOCKET_PATH="$work/herdr.sock" "$@" 2>&1)
  status=$?
  set -e
}
run_proj "$scripts/claim.sh" --project "workgroup:denied-client/app"
check "project Anderton with denied-client scope claims its project" [ "$status" -eq 0 ]
rm -f "$FAKE/herdr.log" "$FAKE/claude.args" "$FAKE/gh.log"
run_proj "$scripts/spawn.sh" --cloud --provider claude --model opus --effort low --base origin/main denied-scope-one <<'BRIEF'
Tidy the example module.
BRIEF
refused "a project Anderton whose scope matches deny cannot spawn a cloud worker" "deny rule '*denied-client*'"
run_proj "$scripts/spawn.sh" --cloud --provider claude --model opus --effort low --repo-dir "$other_repo" denied-scope-two <<'BRIEF'
Tidy the other module.
BRIEF
refused "nor with --repo-dir pointing at an allowed repo" "deny rule '*denied-client*'"
check "and gh was not asked when scope matched deny" [ ! -e "$FAKE/gh.log" ]

if [ "$failures" -gt 0 ]; then
  echo "$failures cloud worker check(s) failed"
  exit 1
fi
echo "cloud workers: ok"
