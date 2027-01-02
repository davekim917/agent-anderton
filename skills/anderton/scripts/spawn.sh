#!/usr/bin/env bash
# Start a full worker in its own worktree of the caller's repository, in a herdr tab or tmux window.
# $ANDERTON_START_WAIT (seconds) bounds the wait for a tmux worker to register (default 30) and for a Claude worker in
# herdr to begin its brief (default 90); $ANDERTON_AGY_READY_WAIT (half-seconds, default 60) the wait for an agy worker's
# prompt before its brief is sent.
# --model (for this release, a warning and the earlier default when omitted) must be on the allowlist for the worker's runtime: $CLAUDE_CONFIG_DIR/anderton/models.json (default
# ~/.claude/anderton/models.json), or, for a runtime the file does not name, the built-in list (worker_models). The id
# "default" runs the runtime's own configured model and passes it no model flag.
# agy workers start only inside herdr, run the agy on PATH, and only while agy-hooks.sh check passes.
# Worktrees go under $ANDERTON_WORKTREES, default the folder that holds the repository, as wt-<name>.
# --cloud runs the agent in its provider's cloud instead, in a herdr tab and no worktree (cloud-worker.sh).
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

require_tools spawn.sh
usage="usage: spawn.sh --model M --effort low|medium|high|xhigh|max [--provider claude|codex|agy] [--mode MODE] [--speed standard|fast|ultrafast] [--base REF] [--cloud [--env ID] [--branch NAME] [--codex-account NAME] [--repo-dir PATH]] <name: a-z 0-9 -> [brief-file]"
cloud="" cloud_env="" branch="" codex_account="" repo_dir=""
model="" effort="" mode="" speed="" base="" provider="" codex_home="" launched_at="" launch_token="" claude_launch=""
while [ $# -gt 0 ]; do
  case $1 in
    --bg) echo "spawn.sh: --bg is unsupported: workers open in a tab or window beside this session's herdr or tmux pane." >&2; exit 2 ;;
    --cloud) cloud=1; shift ;;
    --model | --effort | --mode | --speed | --base | --provider | --env | --branch | --codex-account | --repo-dir)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      case $1 in
        --model)
          # Only an omitted --model gets this release's fallback; an empty one is a caller's mistake.
          [ -n "$2" ] || { echo "$usage" >&2; exit 2; }
          model=$2
          ;;
        --effort) effort=$2 ;;
        --mode)
          [ -n "$2" ] || { echo "$usage" >&2; exit 2; }
          mode=$2
          ;;
        --speed)
          case $2 in
            standard | fast | ultrafast) speed=$2 ;;
            *) echo "$usage" >&2; exit 2 ;;
          esac
          ;;
        --base) base=$2 ;;
        --env | --branch | --codex-account | --repo-dir)
          [ -n "$2" ] || { echo "$usage" >&2; exit 2; }
          case $1 in
            --env) cloud_env=$2 ;;
            --branch) branch=$2 ;;
            --codex-account) codex_account=$2 ;;
            *) repo_dir=$2 ;;
          esac
          ;;
        --provider)
          case $2 in
            claude | codex | agy) provider=$2 ;;
            *) echo "$usage" >&2; exit 2 ;;
          esac
          ;;
      esac
      shift 2
      ;;
    -*) echo "$usage" >&2; exit 2 ;;
    *) break ;;
  esac
done
name="${1:-}"
case $name in
  '' | -* | *[!a-z0-9-]*) echo "$usage" >&2; exit 2 ;;
esac
# Required so a worker never runs at the default just because nobody chose: the user's level, else the caller's
# judgment of the work.
case $effort in
  low | medium | high | xhigh | max) ;;
  *) echo "$usage" >&2; exit 2 ;;
esac
if [ -z "$cloud" ] && [ -n "$cloud_env$branch$codex_account$repo_dir" ]; then
  echo "spawn.sh: --env, --branch, --codex-account and --repo-dir go with --cloud." >&2
  exit 2
fi
if [ -n "$cloud" ] && [ -n "$speed" ]; then
  echo "spawn.sh: a cloud worker runs under its provider's cloud settings. Omit --speed." >&2
  exit 2
fi
root=$(invoking_root)
caller_provider=$(invoking_provider)
role=$(caller_claim "$root")
role_scope="" role_claim=""
if [ -n "$role" ]; then
  role_scope=$(jq -r '.scope // empty' "$role")
  role_claim=$(jq -r '.claimId // empty' "$role")
fi
main=$(holder_record "$root")
# Workers open beside the pane that hosts this session, found from that pane rather than from this shell's variables,
# which a Codex session's tool shells may lack or inherit from another pane (mux_context).
thread_name="" thread_dir=""
if [ "$caller_provider" = codex ] && [ -n "$role" ]; then
  # The thread's name as it is now, which the user may have changed since the claim: only for saying which pane
  # likely is this session's when none is bound to it.
  if identity=$("$anderton_scripts/codex-worker.py" identity "$(jq -r '.codexHome // empty' "$role")" "$(invoking_session)" 2>/dev/null); then
    thread_name=$(printf '%s' "$identity" | jq -r '.name // empty') thread_dir=$(printf '%s' "$identity" | jq -r '.dir // empty')
  fi
fi
if ! mux_context "$(invoking_session)" "$caller_provider" "$thread_name" "$thread_dir"; then
  fix="Stop and tell the user."
  if [ "$caller_provider" = codex ]; then
    fix="Stop and tell the user to reopen this Codex Anderton in its pane with $anderton_scripts/codex-anderton.sh resume $(invoking_session), which titles the pane with its thread id, then retry."
  fi
  echo "spawn.sh: could not find the herdr or tmux pane this session runs in ($mux_why), so no worker was started. $fix Never create a tmux server, tmux session or herdr workspace to host workers." >&2
  exit 2
fi
launcher=$mux_launcher
if [ "$launcher" = herdr ]; then
  # herdr refuses an agent name that does not start with a letter or is over 32 characters.
  case $name in
    [a-z]*) [ ${#name} -le 32 ] || { echo "spawn.sh: inside herdr a worker name is at most 32 characters." >&2; exit 2; } ;;
    *) echo "spawn.sh: inside herdr a worker name starts with a letter." >&2; exit 2 ;;
  esac
fi
# An Anderton's workers run on its own runtime unless --provider names another. A Codex caller's claim names the
# caller's own home (caller_matches_claim), which the Codex setup below resolves.
if [ -z "$provider" ]; then
  if [ -n "$role" ]; then
    provider=$caller_provider
  elif [ -n "$main" ]; then
    provider=$(record_provider "$main")
    if [ "$provider" = codex ]; then
      codex_home=$(jq -er '.codexHome | select(type == "string" and length > 0)' "$main") || {
        echo "The repository's Codex Anderton has no registered daemon home." >&2
        exit 1
      }
    fi
  else
    provider=claude
  fi
fi
case $provider in
  claude | codex | agy) ;;
  *) echo "$usage" >&2; exit 2 ;;
esac
target_dir=""
cloud_mode=""
if [ -n "$cloud" ]; then
  if [ "$provider" = claude ]; then
    cloud_mode=${mode:-auto}
    case $cloud_mode in
      auto | acceptEdits | default | plan) ;;
      *)
        echo "spawn.sh: Claude cloud workers support --mode auto, acceptEdits, default or plan (not '$cloud_mode')." >&2
        exit 2
        ;;
    esac
  elif [ -n "$mode" ]; then
    echo "spawn.sh: $provider cloud workers run under their provider's cloud settings. Omit --mode." >&2
    exit 2
  fi
  if [ "$provider" != codex ] && [ -n "$codex_account" ]; then
    echo "spawn.sh: --codex-account goes with --provider codex." >&2
    exit 2
  fi
  if [ -z "$role" ]; then
    echo "Only the Anderton holding this repository or project can start a cloud worker." >&2
    exit 1
  fi
  if [ "$launcher" != herdr ]; then
    echo "Cloud workers start only inside herdr, whose tab carries their status and directions." >&2
    exit 2
  fi
  if [ -n "$repo_dir" ]; then
    if [ ! -d "$repo_dir" ]; then
      echo "spawn.sh: --repo-dir '$repo_dir' is not a directory." >&2
      exit 2
    fi
    if ! target_dir=$(git -C "$repo_dir" rev-parse --show-toplevel 2>/dev/null) || [ -z "$target_dir" ]; then
      echo "spawn.sh: --repo-dir '$repo_dir' is not a Git checkout." >&2
      exit 2
    fi
  fi
  # Before anything else of this spawn: no cloud CLI runs for a repository the plan refuses.
  plan=$("$anderton_scripts/cloud-worker.sh" plan "${target_dir:-$root}" "$provider" "$cloud_env" "$codex_account" "$base" "$role_scope" "$repo_dir")
  base=$(printf '%s' "$plan" | jq -r .base)
  cloud_env=$(printf '%s' "$plan" | jq -r .env)
  codex_home=$(printf '%s' "$plan" | jq -r .codexHome)
  cloud_repo=$(printf '%s' "$plan" | jq -r .repo)
  branch=${branch:-anderton/$name}
  if ! git check-ref-format --branch "$branch" >/dev/null 2>&1 || [ "$branch" = "$base" ]; then
    echo "spawn.sh: '$branch' can't be this worker's branch." >&2
    exit 2
  fi
fi
if [ "$provider" != codex ] && [ -n "$speed" ]; then
  echo "Only Codex workers support --speed. Omit --speed for $provider workers." >&2
  exit 2
fi
models_file="$holders/models.json"
allowed_models() { # allowed_models <runtime>: a JSON array of the model ids a worker on that runtime may start on
  local defaults='["default"]'
  # Family aliases, never versioned ids, so the defaults follow each CLI's own current model.
  [ "$1" != claude ] || defaults='["opus","sonnet"]'
  # A link whose target is gone is a file that cannot be read, not a missing one.
  if [ ! -e "$models_file" ] && [ ! -L "$models_file" ]; then
    printf '%s' "$defaults"
    return
  fi
  # Slurped, so a file holding a second JSON value after the first is refused rather than read as two lists.
  jq -cs --arg r "$1" --argjson d "$defaults" '
    if length == 1 and (.[0] | type == "object" and (keys - ["claude", "codex", "agy"] | length) == 0
      and all(.[]; type == "array" and all(.[]; type == "string" and test("\\A[^-\\s\\p{Cc}][^\\s\\p{Cc}]*\\z"))))
    then .[0] | if has($r) then .[$r] else $d end else error("bad shape") end' "$models_file" 2>/dev/null
}
if ! allowed=$(allowed_models "$provider"); then
  echo "spawn.sh: $models_file is not one JSON object of claude, codex and agy lists of model ids, so no worker was started. Fix or remove it." >&2
  exit 2
fi
# A spawn with no --model, as every caller wrote one before it was required, starts on the model spawn.sh then
# chose, for this release only, and only while the allowlist still has it.
if [ -z "$model" ]; then
  legacy=default
  [ "$provider" != claude ] || legacy=opus
  if ! printf '%s' "$allowed" | jq -e --arg m "$legacy" 'any(.[]; . == $m)' >/dev/null; then
    echo "spawn.sh: no --model given, and '$legacy', the model spawn.sh chose before --model was required, is not on the allowlist for $provider workers, so no worker was started. Pass --model.
$usage" >&2
    exit 2
  fi
  model=$legacy
  echo "spawn.sh: warning: no --model given, so this $provider worker starts on '$legacy', as before --model was required. Pass --model: the next release refuses a spawn without it." >&2
fi
if ! printf '%s' "$allowed" | jq -e --arg m "$model" 'any(.[]; . == $m)' >/dev/null; then
  listed=$(printf '%s' "$allowed" | jq -r 'join(", ")')
  echo "spawn.sh: model '$model' is not on the allowlist for $provider workers (${listed:-none}), so no worker was started. Pick one of those, or add it to the \"$provider\" list in $models_file." >&2
  exit 2
fi
# "default" passes no model flag, so the runtime runs the model its own configuration names.
model_flag=$model
[ "$model" != default ] || model_flag=""
# An agy model id names its effort, and agy rejects --effort beside one, so the level given is not applied then.
effort_applied=$effort effort_said="at $effort effort"
if [ "$provider" = agy ] && [ -n "$model_flag" ]; then effort_applied="" effort_said="with the effort its id names"; fi
# codex --cloud has no effort option outside codex exec.
if [ "$provider" = codex ] && [ -n "$cloud" ]; then effort_applied="" effort_said="at Codex Cloud's own effort, which --effort cannot set"; fi
if [ "$provider" = agy ]; then
  if [ "$launcher" != herdr ]; then
    echo "agy workers start only inside herdr, whose pane carries their status and directions." >&2
    exit 2
  fi
  # herdr's agy kind runs agy by name, from the same PATH.
  if ! command -v agy >/dev/null 2>&1; then
    echo "spawn.sh needs the agy CLI on PATH for an agy worker." >&2
    exit 1
  fi
  if ! out=$("$anderton_scripts/agy-hooks.sh" check 2>&1); then
    echo "$out
agy would run unguarded, so no agy worker was started." >&2
    exit 1
  fi
fi
if [ "$provider" = claude ] && ! command -v claude >/dev/null 2>&1; then
  echo "spawn.sh needs the claude CLI on PATH for a Claude worker." >&2
  exit 1
fi
if [ "$provider" = codex ] && [ -n "$mode" ]; then
  echo "Codex workers use their own approval policy. Omit --mode." >&2
  exit 2
fi
if [ -n "${2:-}" ]; then brief=$(cat "$2"); else brief=$(cat); fi
if [ "$provider" = codex ] && [ -n "$cloud" ]; then
  if ! command -v codex >/dev/null 2>&1; then
    echo "spawn.sh needs the codex CLI on PATH for a Codex worker." >&2
    exit 1
  fi
elif [ "$provider" = codex ]; then
  if ! git -C "$root" rev-parse --git-dir >/dev/null 2>&1; then
    echo "Codex workers need a Git worktree." >&2
    exit 2
  fi
  if ! command -v codex >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
    echo "Codex workers need the codex CLI, its running local daemon, and python3." >&2
    exit 2
  fi
  base_home=$(cd "${codex_home:-${CODEX_HOME:-$HOME/.codex}}" && pwd -P)
fi
# Linux takes no single argument of 128 KB or more, which is how every runtime is handed its brief.
brief_size=$(printf '%s' "$brief" | wc -c | tr -d ' ')
if [ "$brief_size" -gt 120000 ]; then
  echo "spawn.sh: the brief is $brief_size bytes, and at most 120000 can reach a worker, so none was started. Put the detail in a file and name it in the brief." >&2
  exit 2
fi
if [ -z "$(printf '%s' "$brief" | tr -d '[:space:]')" ]; then
  echo "spawn.sh: the brief is empty." >&2
  exit 2
fi
if [ "$provider" = claude ]; then
  if command -v uuidgen >/dev/null 2>&1; then
    claude_launch=$(uuidgen | tr '[:upper:]' '[:lower:]')
  elif command -v python3 >/dev/null 2>&1; then
    claude_launch=$(python3 -c 'import uuid; print(uuid.uuid4())')
  else
    echo "spawn.sh needs uuidgen or python3 to assign a Claude session ID." >&2
    exit 2
  fi
fi

sid=$(invoking_session)
pid=$(invoking_pid)
if [ "$caller_provider" != claude ]; then
  me=$(claim_name "${role:-/dev/null}")
else
  me=$(jq -r '.name // empty' "$sessions/$pid.json" 2>/dev/null || true)
fi
if [ -z "$me" ]; then
  echo "This session has no name for the worker to report to. Name it with /rename, then rerun." >&2
  exit 1
fi

if [ -z "$role" ] && { [ "$provider" != claude ] || [ "$caller_provider" != claude ]; }; then
  echo "Only the Anderton holding this repository or project can start this worker." >&2
  exit 1
fi

# A peer in another permission mode holds this session's messages for its user's approval, so a Claude Anderton's
# worker runs in that session's mode, which its transcript records on each prompt. A Codex or agy Anderton directs
# its Claude workers through their Stop hook and pane, not those messages: they start in the mode --mode names, else
# the one Claude picks from its settings, and Claude itself keeps them out of bypassPermissions mode.
if [ -n "$cloud" ]; then
  :
elif [ "$provider" = claude ] && [ "$caller_provider" != claude ]; then
  case $mode in
    '' | auto | default | manual | acceptEdits | plan) ;;
    *) echo "Claude workers under a $caller_provider Anderton use auto, default, acceptEdits or plan permission mode." >&2; exit 2 ;;
  esac
elif [ "$provider" = claude ] && [ -z "$mode" ]; then
  for t in "$home"/projects/*/"$sid".jsonl; do
    [ -e "$t" ] || continue
    mode=$(tail -n 2000 "$t" | jq -r 'select(.permissionMode != null) | .permissionMode' 2>/dev/null | tail -n 1)
    break
  done
fi
if [ "$provider" = claude ] && [ -z "$cloud$mode" ] && [ "$caller_provider" = claude ]; then
  echo "Cannot read this session's permission mode from its transcript; pass --mode." >&2
  exit 1
fi

mkdir -p "$holders/workers"
record="$holders/workers/$name.json"
# Reserves the name by creating the record exclusively, and for a cloud worker its branch with it, by which reports are
# told apart: looked up and written under one lock, named by the GitHub repository since clones of it share its branches.
reserve() {
  if [ -z "$cloud" ]; then (set -C && : > "$record") 2>/dev/null || return 3; return 0; fi
  (
    take_repository_lock "$cloud_repo"
    # shellcheck disable=SC2016 # jq expands the filter variables.
    taken=$(jq_files -r --arg repo "$cloud_repo" --arg branch "$branch" 'select(.repo == $repo and .branch == $branch) | .name' -- "$holders"/workers/*.json)
    if [ -n "$taken" ]; then
      echo "spawn.sh: cloud worker '$taken' works on branch $branch of $cloud_repo. Pass another --branch, or retire it first." >&2
      exit 1
    fi
    reservation=$(jq -nc --arg name "$name" --arg repo "$cloud_repo" --arg branch "$branch" '{name: $name, repo: $repo, branch: $branch}') || exit 1
    (set -C && printf '%s\n' "$reservation" > "$record") 2>/dev/null || exit 3
  )
}
reserved_status=0
reserve || reserved_status=$?
if [ "$reserved_status" != 0 ]; then
  [ "$reserved_status" != 3 ] || echo "A worker named '$name' was started before and not retired: run retire.sh $name first." >&2
  exit 1
fi
reserved=1
trap '[ -z "$reserved" ] || rm -f "$record"' EXIT
agy_instance="" agy_launch_pid="" agy_launch_start="" agy_config="${record%.json}.agy-config"
brief_file="${record%.json}.brief"
launch_file="${record%.json}.launch" cloud_fields=null
if command -v claude >/dev/null 2>&1 &&
  claude agents --json 2>/dev/null | jq -e --arg n "$name" 'any(.[]; .name == $n)' >/dev/null; then
  echo "A live session is already named '$name'; pick another name." >&2
  exit 1
fi

dir=$root
worktree=false
if [ -n "$cloud" ]; then
  dir=${target_dir:-$root}
  cloud_fields=$(jq -nc --arg repo "$cloud_repo" --arg branch "$branch" --arg env "$cloud_env" --arg account "$(printf '%s' "$plan" | jq -r .account)" \
    --arg cloud_dir "$dir" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{mode: "cloud", repo: $repo, branch: $branch, cloudDir: $cloud_dir,
      cloudEnv: (if $env == "" then null else $env end), cloudSessionId: null, cloudUrl: null, cloudLastCommentAt: $at}
      + if $account == "" then {} else {cloudAccount: $account} end')
elif git -C "$root" rev-parse --git-dir >/dev/null 2>&1; then
  if [ -z "$base" ]; then
    for ref in "$(git -C "$root" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || true)" origin/main origin/master HEAD; do
      if [ -n "$ref" ] && git -C "$root" rev-parse -q --verify "$ref^{commit}" >/dev/null; then
        base=$ref
        break
      fi
    done
  fi
  case $base in origin/*) git -C "$root" fetch -q origin 2>/dev/null || echo "spawn.sh: could not fetch origin; starting from the cached $base." >&2 ;; esac
  parent="${ANDERTON_WORKTREES:-$(dirname "$root")}"
  mkdir -p "$parent"
  parent=$(cd "$parent" && pwd -P)
  dir="$parent/wt-$name"
  if [ -e "$dir" ]; then
    echo "$dir already exists; pick another name." >&2
    exit 1
  fi
  git -C "$root" worktree add -q --detach "$dir" "$base"
  worktree=true
  base=$(git -C "$dir" rev-parse HEAD)
fi

report_instructions="- Message \"$me\" by SendMessage"
report_footer="  Never send acknowledgements, \"still waiting\" or \"holding\", restated instructions, or FYIs that change nothing: each message wakes \"$me\" and re-reads its whole context. A hook holds any message to \"$me\" without one of those four kinds, or one that repeats your last. Nobody reads this session, so a question left only in your reply is never answered."
if [ "$provider" != claude ] || [ "$caller_provider" != claude ]; then
  report_instructions="- Put each milestone in your final reply. Anderton reads those replies"
  report_footer="  Skip acknowledgements, \"still waiting\" or \"holding\", restated instructions, and repeated reports. Each report wakes \"$me\"."
fi
subagent_rule="- Give every sub-agent you start an explicit effort that fits its task (low for lookups and mechanical edits). Prefer a one-shot sub-agent that returns its result over a named one you keep alive and message for days. /orchestrate, if installed, does both."
if [ -n "$cloud" ]; then
  # Led by a line of its own: the Claude CLI would read a brief that starts with a dash as an option.
  brief="Anderton cloud worker $name: $cloud_repo, branch $branch

$brief

---
You are a cloud worker the Anderton session \"$me\" started for the task above. You run in your provider's cloud, so nothing on that Anderton's machine is in reach, and nobody reads this session.
- Work in $cloud_repo. If your workspace is not a checkout of it, clone https://github.com/$cloud_repo first. Create branch $branch from origin/$base, push it to that repository, not to a fork, and open a pull request against $base.
- Wait for the pull request's CI, and fix what fails.
- Report each milestone as a new top-level comment on that pull request, and nowhere else. The comment starts with its kind:
  RESULT: a milestone done (PR ready, task finished), with what you verified. Its last lines
    list what you found and leave open, under \"Open:\", or say \"Open: none\".
  QUESTION: a decision you need, with your recommendation. The answer arrives as a message in this session.
  BLOCKED: what stops you and what would unblock it.
  For a question or a block before there is work to show, open the pull request as a draft first; an empty commit will do.
  Skip acknowledgements, restated instructions and repeated reports. Each report wakes \"$me\".
$subagent_rule
- Do not merge, deploy, or message anyone outside that pull request unless the task says to; \"$me\" owns those."
else
  brief="$brief

---
You are a worker the Anderton session \"$me\" started for the task above, in $dir.
$report_instructions only when it changes what they do, one message per milestone, the kind as its first word:
  RESULT: a milestone done (PR ready, task finished), with its link and what you verified. Its last lines
    list what you found and leave open, under \"Open:\", or say \"Open: none\".
  QUESTION: a decision you need, with your recommendation.
  BLOCKED: what stops you and what would unblock it.
  ANSWER: a reply to something \"$me\" asked you.
$report_footer
$subagent_rule
- Do not merge, deploy, restart a service, or message anyone off this machine unless the task says to; \"$me\" owns those."
fi

agy_pid_in() { # agy_pid_in <pane>: the agy process herdr shows there, or nothing
  herdr pane process-info --pane "$1" 2>/dev/null |
    jq -r 'first(.result.process_info.foreground_processes[]? | select(.name == "agy") | .pid) // empty' 2>/dev/null || true
}

# True once the brief sent to the Claude worker in $pane is in its transcript. herdr writes the brief and Enter without
# knowing whether a turn began, and on a loaded host the Enter can be lost, so it is pressed again every five seconds:
# only while herdr names this session and shows it idle, since Enter in one waiting on a person would answer its prompt.
brief_begun() {
  local end=$((SECONDS + ${ANDERTON_START_WAIT:-90})) press=$((SECONDS + 5))
  until "$anderton_scripts/claude-worker.py" brief-taken "$record" --home "$home" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || return 1
    if [ "$SECONDS" -ge "$press" ]; then
      if herdr agent get "$pane" 2>/dev/null | jq -e --arg id "$claude_launch" '.result.agent
        | .agent_status == "idle" and .agent_session.value == $id' >/dev/null 2>&1; then
        herdr agent send-keys "$pane" enter >/dev/null 2>&1 || true
      fi
      press=$((SECONDS + 5))
    fi
    sleep 1
  done
}

# Starts the Claude cloud session from the worker's tab and records it, then attaches the tab to it. Claude Code creates
# one only from a terminal, prints its id and exits. The brief goes by file, since a typed command line cannot hold it.
start_claude_cloud() {
  local arg command end screen session=""
  command="exec claude --cloud \"\$brief\""
  for arg; do command="$command $(printf '%q' "$arg")"; done
  # shellcheck disable=SC2016 # the tab's shell expands it
  (umask 077 && printf '%s' "$brief" > "$brief_file" &&
    printf 'brief=$(cat %q) && rm -f %q %q && %s\n' "$brief_file" "$brief_file" "$launch_file" "$command" > "$launch_file") ||
    failed "Could not write the brief to $brief_file."
  end=$((SECONDS + ${ANDERTON_START_WAIT:-90}))
  herdr pane run "$pane" "bash $(printf '%q' "$launch_file")" >/dev/null 2>&1 || true
  until [ -n "$session" ]; do
    screen=$(herdr pane read "$pane" --source recent-unwrapped --lines 200 2>/dev/null) || screen=""
    session=$(printf '%s\n' "$screen" | sed -nE 's/^.*claude --teleport ((session|cse)_[A-Za-z0-9]+)[[:space:]]*$/\1/p' | tail -n 1)
    [ -z "$session" ] || break
    if [ "$SECONDS" -ge "$end" ]; then
      echo "Claude Code has not said it created the cloud session of '$name':
$(printf '%s\n' "$screen" | tail -n 20)
Its tab '$label' ($tab) and record are kept, since it may still start one. Look there, then run retire.sh $name and start it again." >&2
      exit 1
    fi
    sleep 1
  done
  cloud_fields=$(printf '%s' "$cloud_fields" | jq -c --arg id "$session" '. + {cloudSessionId: $id, cloudUrl: "https://claude.ai/code/\($id)"}')
  write_record
  herdr agent start "$name" --kind claude --pane "$pane" --timeout 120000 -- --cloud "$session" >/dev/null 2>&1 ||
    echo "spawn.sh: warning: '$name' runs in the cloud, but its tab did not attach to it. Attach it there with: claude --cloud $session" >&2
}

write_record() {
  if (write_launch_record); then reserved=""; else return 1; fi
}

write_launch_record() {
  local updated
  take_repository_lock "$root"
  lock_worker "$record" || return 1
  updated=$(mktemp "$record.XXXXXX")
  jq -nc --arg name "$name" --arg launcher "$launcher" --arg id "$id" --arg tab "$tab" --arg dir "$dir" --arg root "$root" \
    --arg socket "$socket" --arg server "$server" --arg base "$base" --arg spawner "$me" --arg label "$label" --argjson worktree "$worktree" \
    --arg pane "$pane" --arg spawner_session "$sid" --arg spawner_provider "$caller_provider" \
    --arg spawner_scope "$role_scope" --arg spawner_claim "$role_claim" --arg role "$role" --arg claude_launch "$claude_launch" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg provider "$provider" --arg codex "$codex_home" --arg launched "$launched_at" --arg token "$launch_token" \
    --arg agy_instance "$agy_instance" --arg agy_launch_pid "$agy_launch_pid" --arg agy_launch_start "$agy_launch_start" \
    --arg model "$model" --arg effort "$effort_applied" --argjson cloud "$cloud_fields" --slurpfile previous "$record" '
      ($previous[0] // {}) + {name: $name, launcher: $launcher, id: ($previous[0].id // $id), tab: $tab, socket: $socket, server: $server, dir: $dir, root: $root,
      base: $base, worktree: $worktree, spawner: $spawner, spawnerSession: $spawner_session, label: $label, startedAt: ($previous[0].startedAt // $at),
      model: $model, effort: (if $effort == "" then null else $effort end)}
      + if $pane != "" then {pane: $pane} else {} end
      + if $role != "" then {spawnerProvider: $spawner_provider, spawnerScope: (if $spawner_scope == "" then null else $spawner_scope end)}
          + (if $spawner_claim != "" then {spawnerClaimId: $spawner_claim} else {} end) else {} end
      + if $provider == "claude" then {claudeLaunchId: $claude_launch} else {} end
      + if $provider == "claude" and $spawner_provider != "claude" then {reportTransport: "transcript"} else {} end
      + if $provider == "codex" then {provider: $provider, codexHome: $codex, codexLaunchToken: $token}
          + if $launched != "" then {codexLaunchedAt: ($launched | tonumber)} else {} end else {} end
      + if $provider == "agy" then {provider: $provider} + if $agy_instance != "" then {agyInstance: ($previous[0].agyInstance // $agy_instance)} else {} end
          + if $agy_launch_start != "" then {agyLaunchPid: ($agy_launch_pid | tonumber), agyLaunchStart: $agy_launch_start} else {} end
        else {} end
      # No dir and no local session, which other scripts would look for on this machine.
      | if $cloud == null then . else del(.dir, .claudeLaunchId, .reportTransport, .codexHome, .codexLaunchToken, .codexLaunchedAt)
          + {provider: $provider} + $cloud end' > "$updated" || return 1
  mv -f "$updated" "$record"
}

failed() {
  [ -z "${1:-}" ] || echo "$1" >&2
  local work=""
  if [ "$worktree" = true ]; then
    work=$(worktree_work "$dir" "$base")
    [ -n "$work" ] || git -C "$root" worktree remove "$dir" || work="git could not remove it"
  fi
  if [ -n "$work" ]; then
    write_record
    echo "Kept $dir and its worker record because Git could not safely remove it ($work)." >&2
    exit 1
  fi
  rm -f "$record" "$agy_config" "$brief_file" "$launch_file"
  exit 1
}

# A named project's Anderton puts its own name on its workers' tabs, so the user can tell whose they are. herdr and
# tmux report a label as one whitespace-free field, so the name is folded to a-z, 0-9 and hyphens.
label=$name
if [ -n "$role_scope" ]; then
  label="$(printf '%s' "$me" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9-' '-' | sed 's/^-*//; s/-*$//')/$name"
fi

config_env="CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR:-}"
provider_name="Claude Code"
id="" tab="" pane="" socket="" server=""
if [ -n "$cloud" ]; then
  set --
  if [ -n "$model_flag" ]; then set -- "$@" --model "$model_flag"; fi
  case $provider in
    claude)
      set -- "$@" --permission-mode "$cloud_mode" --effort "$effort" --ref "$base" -n "$name"
      [ "$cloud_env" = universal-default ] || set -- "$@" --environment "$cloud_env"
      ;;
    codex)
      provider_name=Codex
      [ -z "$codex_home" ] || config_env="CODEX_HOME=$codex_home"
      set -- --cloud "$@"
      [ -z "$cloud_env" ] || set -- "$@" --env "$cloud_env"
      ;;
    agy)
      provider_name=agy
      [ -n "$model_flag" ] || set -- "$@" --effort "$effort"
      agy_settings=$(agy_session_settings "$dir") || failed "$agy_settings"
      set -- --remote-agent --project "$cloud_env" "$@" --settings "$agy_settings"
      ;;
  esac
elif [ "$provider" = codex ]; then
  provider_name=Codex
  # The account helper checks the hooks a session would run, which come from the directory it opens in: the worker's
  # own worktree, so it is chosen only once that exists.
  # The helper is found from here: a relative path or PATH entry would otherwise resolve inside the worktree, whose
  # checkout could supply it.
  helper=/nonexistent/codex-accounts
  if found=$(codex_accounts); then helper=$(cd "$(dirname "$found")" && pwd -P)/$(basename "$found"); fi
  codex_home=$(cd "$dir" && ANDERTON_CODEX_ACCOUNTS=$helper codex_start_home "$base_home") ||
    failed "Could not enter $dir to choose the worker's Codex account."
  if codex_accounts >/dev/null && ! codex_daemon_up "$codex_home"; then
    failed "Could not start the Codex daemon of $codex_home, the account new Codex sessions start on."
  fi
  [ -S "$(codex_socket "$codex_home")" ] || failed "Start the local Codex daemon before launching a Codex worker."
  codex_worker="$(dirname "$0")/codex-worker.py"
  # The worker's thread is the one created in its worktree since now; older ones there belong to an earlier worker.
  launched_at=$(date +%s)
  launch_token=$(python3 -c 'import uuid; print(uuid.uuid4())') || failed "Could not create the Codex launch token."
  brief="Anderton launch $launch_token

$brief"
  config_env="CODEX_HOME=$codex_home"
  mode="workspace-write, automatic approval review requested"
  # The thread id as the tab's title is how retire.sh tells that the tab still shows this worker's conversation.
  set -- --remote "unix://$(codex_socket "$codex_home")" \
    --sandbox workspace-write -a on-request -c 'approvals_reviewer="auto_review"' -c "model_reasoning_effort=\"$effort\"" \
    -c 'tui.terminal_title=["thread-id"]' -c "$codex_worker_status"
  case $speed in
    fast | ultrafast) set -- "$@" -c "service_tier=\"$speed\"" ;;
  esac
  if [ -n "$model_flag" ]; then set -- "$@" -m "$model_flag"; fi
elif [ "$provider" = agy ]; then
  provider_name=agy
  # agy's prompting mode would stop on routine commands, as a Claude worker in auto mode does not: the guard, which sees
  # every tool call, is the gate. --mode names one of agy's own modes instead.
  if [ -n "$mode" ]; then
    set -- --mode "$mode"
  else
    mode="no permission prompts; the guard gates every tool call"
    set -- --dangerously-skip-permissions
  fi
  # An agy model id names its effort (gemini-4-neon-low), and agy rejects --effort beside one.
  if [ -n "$model_flag" ]; then set -- "$@" --model "$model_flag"; else set -- "$@" --effort "$effort"; fi
  # The worktree spawn.sh just made is trusted for this session alone (agy_session_settings).
  agy_settings=$(agy_session_settings "$dir") || failed "$agy_settings"
  set -- "$@" --settings "$agy_settings"
  out=$("$anderton_scripts/agy-hooks.sh" check --workspace "$dir" 2>&1) || failed "$out
agy would run unguarded, so no agy worker was started."
else
  set -- -n "$name"
  if [ -n "$mode" ]; then set -- "$@" --permission-mode "$mode"; else mode="Claude's configured default permission mode"; fi
  set -- "$@" --effort "$effort"
  if [ -n "$model_flag" ]; then set -- "$@" --model "$model_flag"; fi
  set -- "$@" --session-id "$claude_launch"
  # Settings given on the command line outrank user and project settings.
  worker_settings=$(jq -nc --arg line "bash $(printf '%q' "$anderton_scripts/worker-status.sh")" \
    '{statusLine: {type: "command", command: $line}}')
  if [ "$caller_provider" != claude ]; then
    # So no profile or settings file can start this worker with permissions bypassed.
    worker_settings=$(printf '%s' "$worker_settings" | jq -c '.permissions = {disableBypassPermissionsMode: "disable"}')
    set -- "$@" --plugin-dir "$(cd "$anderton_scripts/../../.." && pwd)"
  fi
  set -- "$@" --settings "$worker_settings"
fi
# A tab or window id is unique only within its server, so the record keeps which server it was opened in.
write_record
if [ "$launcher" = herdr ]; then
  socket=$mux_socket
  # Every herdr call below, and the tab's own, goes to the server hosting this session.
  export HERDR_SOCKET_PATH=$socket
  # A tab's or window's process takes its environment from its multiplexer, not from this script: a non-default
  # Claude home is passed on, or the worker would register where neither the caller nor these scripts look.
  if [ -n "${config_env#*=}" ]; then
    out=$(herdr tab create --workspace "$mux_workspace" --cwd "$dir" --label "$label" --no-focus \
      --env "$config_env" 2>&1) || failed "Could not open a herdr tab: $out"
  else
    out=$(herdr tab create --workspace "$mux_workspace" --cwd "$dir" --label "$label" --no-focus 2>&1) ||
      failed "Could not open a herdr tab: $out"
  fi
  tab=$(printf '%s' "$out" | jq -r '.result.tab.tab_id // empty' 2>/dev/null || true)
  pane=$(printf '%s' "$out" | jq -r '.result.root_pane.pane_id // empty' 2>/dev/null || true)
  if [ -z "$tab" ] || [ -z "$pane" ]; then failed "herdr opened no tab: $out"; fi
  # Recorded as soon as the tab exists, so a spawn cut short still leaves retire.sh something to stop.
  write_record
  # A startup prompt (folder trust, a new permission mode) leaves the agent blocked: show it, then undo.
  # The brief goes to the pane, whose id herdr never reuses, not to the name, which the user can rename and reuse.
  # What agy loads hooks and agents from, as it stands when agy starts: waiting.sh reports any change from it.
  if [ "$provider" = agy ] && [ -z "$cloud" ]; then
    agy_config_state "$dir" > "$agy_config" || failed "Could not read what agy loads hooks from."
  fi
  if [ -n "$cloud" ] && [ "$provider" = claude ]; then
    start_claude_cloud "$@"
    started=0
  elif out=$(herdr agent start "$name" --kind "$provider" --pane "$pane" --timeout 120000 -- "$@" 2>&1); then
    started=0
  else
    started=1
  fi
  # herdr reports agy ready while agy still shows a screen only a person may answer: its terms (again after an update),
  # its sign-in, or anything else. The brief goes only once agy shows its prompt, whose footer is "? for shortcuts",
  # within $ANDERTON_AGY_READY_WAIT half-seconds (default 60).
  if [ "$provider" = agy ] && [ "$started" -eq 0 ]; then
    started=1 out="agy did not show its prompt: open its tab to see what it waits for."
    for _ in $(seq 1 "${ANDERTON_AGY_READY_WAIT:-60}"); do
      case $(herdr agent read "$pane" --source recent --lines 60 2>/dev/null || true) in
        *"Terms of Service"* | *"Data Use"*)
          out="agy is waiting for its terms screen: run agy once yourself and complete it."
          break
          ;;
        *"not signed in"* | *"Select login method"*)
          out="agy is not signed in: run agy once yourself and sign in."
          break
          ;;
        *"? for shortcuts"*)
          started=0
          break
          ;;
      esac
      sleep 0.5
    done
    # agy runs another model when it does not know the one named, and says so only in a warning it may draw after its
    # prompt, wrapped to the pane's width.
    if [ "$started" -eq 0 ] && [ -n "$model_flag" ]; then
      sleep 1
      case $(herdr agent read "$pane" --source recent --lines 60 2>/dev/null | tr -s '[:space:]' ' ' || true) in
        *"is not recognized as a known model"*)
          started=1 out="agy does not know the model $model, so it would run another one: agy models lists the ids it knows." ;;
      esac
    fi
  fi
  if [ "$provider" = agy ] && [ "$started" -eq 0 ]; then
    agy_launch_pid=$(agy_pid_in "$pane")
    if [ -n "$agy_launch_pid" ]; then agy_launch_start=$(proc_start "$agy_launch_pid"); fi
    if [ -n "$agy_launch_start" ]; then write_record; fi
  fi
  if [ "$started" -ne 0 ] || { [ "$cloud:$provider" != 1:claude ] && ! out=$(herdr agent prompt "$pane" "$brief" 2>&1); }; then
    screen=$(herdr agent read "$pane" 2>/dev/null | tail -n 20 || true)
    if [ "$provider" = codex ] && [ -z "$cloud" ]; then
      echo "Codex worker '$name' could not take the brief: $out
$screen
The tab and worktree were kept. Inspect the tab. If it received the launch brief, register it; otherwise close the tab, retire the worker and retry once the startup issue is resolved." >&2
      exit 1
    fi
    herdr tab close "$tab" >/dev/null 2>&1 || true
    if ! worker_gone herdr "$socket" "$tab" "$name" "" "$label"; then
      echo "$provider_name in herdr tab '$name' did not take the brief: $out
$screen
It is not confirmed stopped, so $dir and its record are kept: close tab $tab, then run retire.sh $name." >&2
      exit 1
    fi
    failed "$provider_name in herdr tab '$name' did not take the brief: $out
$screen"
  fi
  if [ "$provider" = claude ] && [ -z "$cloud" ] && ! brief_begun; then
    echo "Worker '$name' is open in herdr tab '$label' ($tab) but has not begun its brief, so it is not working:
$(herdr agent read "$pane" 2>/dev/null | tail -n 20 || true)
The tab, $dir and its record are kept. If the brief is in its input box, press Enter there; otherwise run retire.sh $name and start it again." >&2
    exit 1
  fi
  # herdr learns an agy's session from its first prompt, when herdr's antigravity-cli integration is installed. Once
  # recorded, later steps act only on that session; without it, on the agy herdr shows in this pane and worktree.
  if [ "$provider" = agy ]; then
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      agy_instance=$(herdr agent get "$pane" 2>/dev/null |
        jq -r '.result.agent | select(.agent == "agy") | .agent_session.value // empty' 2>/dev/null) || agy_instance=""
      [ -z "$agy_instance" ] || break
      sleep 0.5
    done
    if [ -n "$agy_launch_start" ] && [ "$(agy_pid_in "$pane")" != "$agy_launch_pid" ]; then agy_instance=""; fi
    write_record
    present=""
    [ -n "$cloud" ] || present=$(grep -v '	absent$' "$agy_config" | cut -f1 | grep -F "$dir/" || true)
    if [ -n "$present" ]; then
      echo "agy loads hooks, plugins or agents from this worktree as it started; the watch reports changes only from here:
$present" >&2
    fi
  fi
  where="herdr tab '$label' ($tab)"
else
  socket=$mux_socket server=$mux_server
  # Given as separate arguments, the window's command runs without a shell, so the brief needs no quoting. tmux still
  # parses each argument: one ending in ";" ends the command unless written "\;", and -c expands formats, so "#" is "##".
  # The brief follows --, since it can start with a dash. tmux refuses a command of 16 KB or more, so a long brief goes by
  # file, which the window's shell reads and removes before it becomes the worker.
  if [ "$(printf '%s' "$* $brief $config_env $dir" | wc -c)" -gt 12000 ]; then
    (umask 077 && printf '%s' "$brief" > "$brief_file") || failed "Could not write the brief to $brief_file."
    # shellcheck disable=SC2016 # the window's shell expands it
    set -- sh -c 'brief=$(cat "$0") && rm -f "$0" && exec "$@" "$brief"' "$brief_file" "$provider" "$@" --
  else
    set -- "$provider" "$@" -- "$brief"
  fi
  [ -z "${config_env#*=}" ] || set -- -e "$config_env" "$@"
  for arg; do
    shift
    case $arg in *';') arg="${arg%;}\\;" ;; esac
    set -- "$@" "$arg"
  done
  # Found by asking tmux rather than from $TMUX, the window opens in the hosting session of that server.
  window_dir=$(printf '%s' "$dir" | sed 's/#/##/g')
  # A tmux restarted since its pane was found can reuse the socket and session id, and the pane's window can move to
  # another session: the window opens only while the pane is still in the server and session found.
  if [ -n "$mux_session" ] &&
    [ "$(tmux -S "$socket" display-message -p -t "$mux_pane" '#{pid} #{session_id}' 2>/dev/null || true)" != "$server $mux_session" ]; then
    failed "tmux pane $mux_pane is no longer in the server and session spawn.sh found it in, so no window was opened."
  fi
  if [ -n "$mux_session" ]; then
    set -- -S "$socket" new-window -d -P -F '#{window_id} #{pane_id}' -n "$label" -t "$mux_session:" -c "$window_dir" "$@"
  else
    set -- new-window -d -P -F '#{window_id} #{pane_id}' -n "$label" -c "$window_dir" "$@"
  fi
  out=$(tmux "$@" 2>&1) ||
    failed "Could not open a tmux window: $out"
  tab=$(printf '%s\n' "$out" | awk '$1 ~ /^@[0-9]+$/ && $2 ~ /^%[0-9]+$/ { t = $1; p = $2 } END { if (t != "") print t, p }' || true)
  pane=${tab#* } tab=${tab%% *}
  [ -n "$tab" ] || failed "tmux opened no window: $out"
  write_record
  # The window closes when claude exits, so a worker that never registers and has no window failed to start.
  listed="" tries=$(( ${ANDERTON_START_WAIT:-30} * 2 ))
  while [ "$provider" = claude ] && [ "$tries" -gt 0 ]; do
    if claude agents --json 2>/dev/null | jq -e --arg sid "$claude_launch" 'any(.[]; .sessionId == $sid)' >/dev/null 2>&1; then
      listed=1
      break
    fi
    if [ "$(place_state tmux "$socket" "$tab" "$label" "$server")" = absent ]; then
      failed "Claude Code exited at once in tmux window '$name'."
    fi
    tries=$((tries - 1))
    sleep 0.5
  done
  where="tmux window '$label' ($tab)"
  [ "$provider" = codex ] || [ -n "$listed" ] ||
    echo "Worker '$name' has not registered yet: it may be waiting at a startup prompt in its window." >&2
fi

if [ -n "$cloud" ]; then
  if [ "$provider" != claude ]; then
    # The process that is this worker, which retire.sh closes and worker.sh types into, and no other put in its pane.
    cloud_pid=$(herdr pane process-info --pane "$pane" 2>/dev/null | jq -r --arg flag "$1" \
      'first(.result.process_info.foreground_processes[]? | select(.argv | type == "array" and index($flag) != null) | .pid) // empty' 2>/dev/null) || cloud_pid=""
    cloud_start=""
    [ -z "$cloud_pid" ] || cloud_start=$(proc_start "$cloud_pid")
    if [ -n "$cloud_start" ]; then
      cloud_fields=$(printf '%s' "$cloud_fields" | jq -c --argjson pid "$cloud_pid" --arg start "$cloud_start" '. + {cloudPid: $pid, cloudPidStart: $start}')
      write_record
    else
      echo "spawn.sh: warning: herdr does not say which process runs '$name', so worker.sh can't type into its tab and retire.sh can't close it. Use the tab itself." >&2
    fi
  fi
  emit_event "$role_claim" "$role_scope" start "worker=$name"
  if [ "$provider" = agy ]; then
    # agy opens this machine's default remote project, and says so only here, when it does not know the one named.
    shown=$(herdr pane read "$pane" --source visible 2>/dev/null |
      jq -rR 'capture("^\\? for shortcuts.* remote · (?<project>[^·]*[^· ]) +·").project' | tail -n 1) || shown=""
    shown=${shown%% (*}
    if [ -n "$shown" ] && [ "$shown" != "$cloud_env" ]; then
      echo "spawn.sh: warning: agy shows the remote project '$shown', not '$cloud_env', so '$name' may lack that project's repository access and secrets." >&2
    fi
  fi
  url=$(jq -r '.cloudUrl // empty' "$record")
  echo "Started cloud worker '$name' on $provider for $cloud_repo, in $where, on model $model $effort_said. It works on branch $branch from $base and reports to '$me' in comments on its pull request.${url:+ Session: $url}"
  exit 0
fi
if [ "$provider" = codex ]; then
  tries=$(( ${ANDERTON_START_WAIT:-30} * 2 ))
  while [ "$tries" -gt 0 ]; do
    if id=$("$codex_worker" find "$codex_home" "$dir" --since "$launched_at" --token "$launch_token"); then
      break
    else
      status=$?
    fi
    if [ "$status" -ne 3 ] || [ "$(place_state "$launcher" "$socket" "$tab" "$label" "$server")" != present ]; then break; fi
    tries=$((tries - 1))
    sleep 0.5
  done
  if [ -z "$id" ]; then
    echo "Codex worker '$name' has no verified thread ID. Inspect $where for a startup prompt; the tab and worktree were kept." >&2
    exit 1
  fi
  take_repository_lock "$root"
  lock_worker "$record"
  bind_codex_worker "$record" "$id" "$launch_token"
fi
emit_event "$role_claim" "$role_scope" start "worker=$name"
echo "Started worker '$name' in $where, in $dir ($mode), on model $model $effort_said. It reports to '$me'."
