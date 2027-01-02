#!/usr/bin/env bash
# Cloud workers (spawn.sh --cloud): a worker whose agent runs in its provider's cloud, with a herdr tab here to watch and
# steer it, and no worktree. Its record has "mode": "cloud" and no dir. It reports in comments on its pull request, since
# nothing in the cloud reaches this machine.
#   plan <root> <provider> <env> <account> <base> [scope] [raw-path]   what spawn.sh may start, as JSON, or why nothing may
#   status | output | open-items | close <record>, message <record> <text>   for worker.sh and retire.sh
#   sweep | told <bookmarks>                        for watch.sh: news from the caller's cloud workers, and its delivery
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

envs_file="$holders/cloud-envs.json"
refuse() { echo "cloud worker refused: $1" >&2; exit 1; }
lower() { tr '[:upper:]' '[:lower:]'; }
field() { jq -r --arg f "$2" '.[$f] // empty' "$1"; } # field <record> <name>

# owner/repo, in lower case, of GitHub remote URL $1; nothing for any other.
slug_of() {
  printf '%s\n' "$1" | lower | sed -nE \
    -e 's#/+$##' -e 's#[.]git$##' \
    -e 's#^(https?|ssh|git|git[+]ssh)://([^/@]*@)?(www[.]|ssh[.])?github[.]com(:[0-9]+)?/([a-z0-9_.-]+/[a-z0-9_.-]+)$#\5#p' \
    -e 's#^([^/@:]+@)?github[.]com:/?([a-z0-9_.-]+/[a-z0-9_.-]+)$#\2#p'
}

# The config as one JSON object, or a failure for anything else, so a typo never reads as "nothing is denied". jq keeps
# only the last of two keys with one name, and takes some text that is not JSON, so Python reads the file first.
read_envs() {
  python3 -I -c '
import json, sys
def once(pairs):
    if len({key for key, _ in pairs}) != len(pairs):
        raise ValueError("a key is there twice")
    return dict(pairs)
def never(name):
    raise ValueError(name + " is not JSON")
with open(sys.argv[1], encoding="utf-8") as f:
    json.load(f, object_pairs_hook=once, parse_constant=never)' "$envs_file" 2>/dev/null || return 1
  jq -cse '
    def text: type == "string" and test("\\A[^-\\s\\p{Cc}]([^\\p{Cc}]*[^\\s\\p{Cc}])?\\z");
    def map_of(f): type == "object" and all(.[]; f);
    # Looked up in any case, so two keys that differ only in case would leave one of them unread.
    def any_case(f): map_of(f) and (keys | map(ascii_downcase) | length == (unique | length));
    def optional(k; f): (has(k) | not) or (.[k] | f);
    if length == 1 and (.[0] | type == "object" and .schemaVersion == 1
      and (.deny | type == "array" and all(.[]; text and (contains("\\") | not)))
      and optional("defaults"; type == "object" and optional("claude"; text) and optional("codex"; text)
        and optional("agy"; text) and optional("agyByOwner"; any_case(text))
        and optional("codexAccountByOwner"; any_case(text)))
      and optional("codexAccounts"; map_of(type == "object" and (.codexHome | text and startswith("/"))))
      and optional("repos"; any_case(type == "object" and optional("claude"; text) and optional("agy"; text)
        and optional("codexAccount"; text) and optional("codex"; text or map_of(text)))))
    then .[0] else error("bad shape") end' "$envs_file" 2>/dev/null
}

# Refuses when a deny rule matches any of the names given, already in lower case. A rule's * also matches /.
deny_guard() {
  local rule name
  while IFS= read -r rule; do
    [ -n "$rule" ] || continue
    for name; do
      # shellcheck disable=SC2254 # the rule is a pattern
      case $name in $rule) refuse "deny rule '$rule' in $envs_file matches $name, so nothing of this repository goes to a cloud. --env does not override it." ;; esac
    done
  done <<EOF
$(printf '%s' "$config" | jq -r '.deny[] | ascii_downcase')
EOF
}

# Sets account and account_home for a Codex worker: the account asked for, else the repository's own, else its owner's,
# else the one whose home this session runs on, else primary, which needs no entry unless it was asked for. A repository
# renamed since it was cloned is looked up by its present name first.
codex_account() {
  local n p active="" asked=$account
  if [ -z "$account" ]; then
    account=$(printf '%s' "$config" | jq -r --arg repo "$repo" --arg origin "$origin" '
      def ci($want): to_entries | map(select((.key | ascii_downcase) == ($want | ascii_downcase)) | .value) | .[0];
      def owner: split("/")[0];
      (.repos // {}) as $repos | (.defaults.codexAccountByOwner // {}) as $owners
      | ($repos | ci($repo)).codexAccount // ($repos | ci($origin)).codexAccount
        // ($owners | ci($repo | owner)) // ($owners | ci($origin | owner)) // ""')
  fi
  if [ -z "$account" ] && [ -n "${CODEX_HOME:-}" ] && active=$(cd "$CODEX_HOME" 2>/dev/null && pwd -P); then
    while IFS=$'\t' read -r n p; do
      if [ -n "$p" ] && [ "$(cd "$p" 2>/dev/null && pwd -P)" = "$active" ]; then account=$n; break; fi
    done <<EOF
$(printf '%s' "$config" | jq -r '.codexAccounts // {} | to_entries[] | "\(.key)\t\(.value.codexHome)"')
EOF
  fi
  account=${account:-primary}
  account_home=$(printf '%s' "$config" | jq -r --arg a "$account" '(.codexAccounts // {})[$a].codexHome // empty')
  if [ -n "$account_home" ]; then
    [ -d "$account_home" ] || refuse "the codexHome of Codex account '$account' in $envs_file is not a directory."
  elif [ -n "$asked" ] || [ "$account" != primary ]; then
    refuse "$envs_file names no Codex account '$account' under codexAccounts."
  fi
}

# Sets env: what was asked for, else the repository's own, the owner's (agy), or the default; empty for a Codex worker
# that takes the environment Codex has for the repository.
cloud_env() {
  if [ -z "$env" ]; then
    env=$(printf '%s' "$config" | jq -r --arg p "$provider" --arg repo "$repo" --arg origin "$origin" --arg account "$account" '
      def ci($want): to_entries | map(select((.key | ascii_downcase) == ($want | ascii_downcase)) | .value) | .[0];
      (.repos // {}) as $repos | (.defaults // {}) as $defaults
      | (($repos | ci($repo)) // ($repos | ci($origin)) // {})[$p] as $own
      | if ($own | type) == "object" then $own[$account] // "!\($own | keys | join(", "))"
        else $own // (if $p == "agy" then ($defaults.agyByOwner // {}) | ci($repo | split("/")[0]) else null end) // $defaults[$p] // "" end')
    case $env in
      '!'*) refuse "$envs_file gives $repo no Codex environment for account '$account', only for: ${env#!}. Pass --codex-account." ;;
      # What the Codex web settings show, which codex --env does not take.
      asenvcfg_*) env="" ;;
      '') [ "$provider" = codex ] || refuse "no $provider environment for $repo: add one to $envs_file (repos or defaults), or pass --env." ;;
    esac
  fi
  case $provider:$env in
    *:-*) refuse "'$env' is not an environment." ;;
    codex:asenvcfg_*) refuse "codex --env does not take '$env', an id from the Codex web settings. Omit --env, and Codex uses the environment it has for the repository." ;;
    claude:universal-default | claude:ccpool_*) ;;
    claude:*) refuse "claude --environment takes only a self-hosted environment (ccpool_...), not '$env'. Use universal-default for the one /remote-env in Claude Code sets." ;;
  esac
}

# Sets base to a branch origin has now.
pushed_base() {
  local tip mine=1
  case $base in
    origin/*) base=${base#origin/} mine="" ;;
    '')
      base=$(git -C "$root" ls-remote --symref origin HEAD 2>/dev/null |
        awk '$1 == "ref:" && $3 == "HEAD" { sub(/^refs\/heads\//, "", $2); print $2; exit }') || base=""
      base=${base:-main}
      ;;
  esac
  git check-ref-format --branch "$base" >/dev/null 2>&1 || refuse "'$base' is not a branch name."
  tip=$(git -C "$root" ls-remote origin "refs/heads/$base" 2>/dev/null) || refuse "could not read origin, so whether it has '$base' is unknown."
  tip=$(printf '%s\n' "$tip" | awk -v r="refs/heads/$base" '$2 == r { print $1 }')
  [ -n "$tip" ] || refuse "origin has no branch '$base'. A cloud worker starts from what is pushed: push it first, or pass another --base."
  # A local branch named as the base is what the caller means, so commits only it has are never left out unsaid.
  if [ -n "$mine" ] && git -C "$root" show-ref --verify -q "refs/heads/$base"; then
    git -C "$root" cat-file -e "$tip^{commit}" 2>/dev/null || git -C "$root" fetch -q origin "refs/heads/$base" 2>/dev/null || true
    git -C "$root" merge-base --is-ancestor "refs/heads/$base" "$tip" 2>/dev/null ||
      refuse "local branch '$base' has commits origin does not. Push them, or pass --base origin/$base to start without them."
  fi
}

plan() {
  local root=$1 provider=$2 env=$3 account=$4 base=$5 scope=${6:-} raw_path=${7:-} account_home="" config urls url slug origin="" repo path logical names=()
  export GIT_TERMINAL_PROMPT=0
  if [ ! -e "$envs_file" ] && [ ! -L "$envs_file" ]; then
    refuse "there is no $envs_file, which says which repositories may never go to a cloud and which environment each uses. Write it first (README, Cloud workers)."
  fi
  config=$(read_envs) || refuse "$envs_file is not one JSON object of the shape the README gives (schemaVersion 1, a deny list). Fix it."
  git -C "$root" rev-parse --git-dir >/dev/null 2>&1 || refuse "$root is not a Git repository."
  # As configured and as git rewrites them (insteadOf), to fetch and to push.
  urls=$({ git -C "$root" config --get-all remote.origin.url; git -C "$root" remote get-url --all origin
    git -C "$root" remote get-url --push --all origin; } 2>/dev/null) || true
  while IFS= read -r url; do
    [ -n "$url" ] || continue
    slug=$(slug_of "$url")
    names+=("$(printf '%s' "$url" | lower)")
    if [ -n "$slug" ]; then names+=("$slug") origin=${origin:-$slug}; fi
  done <<EOF
$urls
EOF
  for path in "$root" "$(cd -- "$root" && pwd -P)" "$(git -C "$root" rev-parse --show-toplevel 2>/dev/null || true)" "$(project_root "$root")"; do
    [ -z "$path" ] || names+=("$(printf '%s' "$path" | lower)")
  done
  if [ -n "$scope" ]; then
    names+=("$(printf '%s' "$scope" | lower)")
  fi
  if [ -n "$raw_path" ]; then
    names+=("$(printf '%s' "$raw_path" | lower)")
    logical=$(cd -L -- "$raw_path" 2>/dev/null && pwd -L) || logical=""
    [ -z "$logical" ] || names+=("$(printf '%s' "$logical" | lower)")
  fi
  deny_guard "${names[@]}"
  [ -n "$origin" ] || refuse "origin of $root is not a github.com repository (owner/repo)."
  command -v gh >/dev/null 2>&1 || refuse "it needs the gh CLI: a cloud worker reports only on its pull request."
  # A repository renamed or moved since it was cloned is denied under its present name too.
  repo=$(gh repo view "$origin" --json nameWithOwner --jq .nameWithOwner 2>/dev/null) || repo=""
  [ -n "$repo" ] || refuse "gh could not read $origin on GitHub, so its reports could not be read either. Check gh auth status."
  deny_guard "$(printf '%s' "$repo" | lower)"
  [ "$provider" != codex ] || codex_account
  cloud_env
  pushed_base
  jq -nc --arg repo "$repo" --arg base "$base" --arg env "$env" --arg account "$account" --arg home "$account_home" \
    '{repo: $repo, base: $base, env: $env, account: $account, codexHome: $home}'
}

# For each branch given, in one JSON array: its newest pull request in repository $1, an open one first, or null; with
# its milestone comments as "reports", oldest first. One GitHub request. Anyone can comment on a public repository, and
# a fork can use the same branch name, so only a pull request from the repository itself counts, and only comments by
# its author or someone with access to the repository. It reads the last 100 comments; "all" is false when there are more.
pulls() {
  # shellcheck disable=SC2016 # GraphQL's own variables
  local repo=$1 i=0 query="" vars='$owner:String!,$name:String!' args=() branch
  shift
  for branch; do
    vars="$vars,\$b$i:String!"
    query="$query b$i:pullRequests(headRefName:\$b$i,first:20,orderBy:{field:CREATED_AT,direction:DESC}){nodes{...pull}}"
    args+=(-f "b$i=$branch")
    i=$((i + 1))
  done
  gh api graphql -f "query=query($vars){repository(owner:\$owner,name:\$name){$query}}
    fragment pull on PullRequest{number url state isCrossRepository headRefOid author{login}
      comments(last:100){pageInfo{hasPreviousPage} nodes{url createdAt body authorAssociation author{login}}}
      commits(last:1){nodes{commit{statusCheckRollup{state}}}}}" -f "owner=${repo%%/*}" -f "name=${repo#*/}" "${args[@]}" |
    jq -ce --argjson n "$i" '.data.repository as $r | if $r == null then error("no repository") else . end
      | [range($n) as $i | $r["b\($i)"].nodes | map(select(.isCrossRepository == false))
        | (map(select(.state == "OPEN")) + .)[0]
        | if . == null then null else . as $pull | {number, url, state, head: .headRefOid,
            ci: .commits.nodes[0].commit.statusCheckRollup.state, all: (.comments.pageInfo.hasPreviousPage != true),
            reports: ([.comments.nodes[] | select(.author != null and (.author.login == $pull.author.login
                or (.authorAssociation as $has | ["OWNER", "MEMBER", "COLLABORATOR"] | index($has)) != null))
              | (.body | capture("\\A[\\s*_#>`]*(?<kind>RESULT|BLOCKED|QUESTION)[*_`]*:").kind) as $kind
              | {kind: $kind, at: .createdAt, url, body: (.body | gsub("\r"; "") | gsub("[\\x00-\\x08\\x0b-\\x1f\\x7f]"; ""))}]
            | sort_by(.at))} end]'
}
pull_of() { pulls "$(field "$1" repo)" "$(field "$1" branch)" | jq -c '.[0]'; } # pull_of <record>

# Sets tab_state to what herdr shows in the worker's pane: running (with tab_status, herdr's status for it), exited (no
# agent there), replaced (something other than this worker's cloud agent), gone, or unknown. Claude's session is named on
# its command line; a Codex or agy one is known only by the process spawn.sh started.
look() {
  local socket pane provider out shown session pid
  tab_state=unknown tab_status=""
  socket=$(field "$1" socket) pane=$(field "$1" pane) provider=$(field "$1" provider) session=$(field "$1" cloudSessionId)
  pid=$(field "$1" cloudPid)
  [ -n "$pane" ] && command -v herdr >/dev/null 2>&1 || return 0
  out=$(HERDR_SOCKET_PATH="$socket" herdr agent get "$pane" 2>&1) || true
  shown=$(printf '%s' "$out" | jq -r '.result.agent // empty | "\(.agent // "") \(.agent_status // "")"' 2>/dev/null) || shown=""
  if [ -z "$shown" ]; then
    printf '%s' "$out" | jq -e '.error.code == "agent_not_found"' >/dev/null 2>&1 || return 0
    out=$(HERDR_SOCKET_PATH="$socket" herdr pane get "$pane" 2>&1) || true
    tab_state=$(printf '%s' "$out" | jq -r 'if .error.code == "pane_not_found" then "gone" elif .result.pane.pane_id then "exited" else "unknown" end' 2>/dev/null) || tab_state=unknown
    return 0
  fi
  if [ "${shown%% *}" != "$provider" ]; then tab_state=replaced; return 0; fi
  # The same CLI started there by hand runs on this machine, or in another session.
  [ "$provider" = claude ] || [ -n "$pid" ] || return 0
  out=$(HERDR_SOCKET_PATH="$socket" herdr pane process-info --pane "$pane" 2>/dev/null) || return 0
  tab_state=$(printf '%s' "$out" | jq -r --arg provider "$provider" --arg session "$session" --arg pid "$pid" '
    [.result.process_info.foreground_processes[] | select(.argv | type == "array")] as $all
    | if $all == [] then "unknown"
      elif any($all[]; if $provider == "claude" then (.argv | index("--cloud") != null and index($session) != null)
        else (.pid | tostring) == $pid end) then "running"
      else "replaced" end' 2>/dev/null) || tab_state=unknown
  if [ "$tab_state" = running ] && [ -n "$pid" ] && [ "$provider" != claude ]; then
    case $(proc_start "$pid") in "$(field "$1" cloudPidStart)") ;; '') tab_state=unknown ;; *) tab_state=replaced ;; esac
  fi
  [ "$tab_state" != running ] || tab_status=${shown#* }
}

open_items() {
  local pull body
  pull=$(pull_of "$1") || return 1
  # With no RESULT: among the comments read, and older ones not read, there may be one.
  body=$(printf '%s' "$pull" | jq -r '(. // {all: true}) as $pull | [($pull.reports // [])[] | select(.kind == "RESULT")] | last
    | if . == null and ($pull.all | not) then error("older comments not read") else .body // empty end') || return 1
  printf '%s' "$body" | "$anderton_scripts/claude-worker.py" open-items |
    jq -r 'if . == null then empty elif .items == null then "its last RESULT: has no Open: line" else .items[] end'
}

message() {
  local record=$1 text=$2 name provider session cwd out status=0
  name=$(field "$record" name) provider=$(field "$record" provider) session=$(field "$record" cloudSessionId)
  if [ "$provider" = claude ]; then
    [ -n "$session" ] || { echo "Cloud worker '$name' has no recorded session, so the direction was not sent. Look in its tab." >&2; return 1; }
    cwd=$(field "$record" cloudDir)
    [ -n "$cwd" ] || cwd=$(field "$record" root)
    out=$(cd -- "$cwd" && printf '%s' "$text" | claude -p --cloud "$session" --output-format json) || status=$?
    if [ "$status" != 0 ] || ! printf '%s' "$out" | jq -se 'any(.[]; .ok == true)' >/dev/null 2>&1; then
      echo "Claude did not confirm the direction for cloud worker '$name'. Look at $(field "$record" cloudUrl) before sending it again.
$out" >&2
      return 1
    fi
    echo "Sent the direction to cloud worker '$name' ($session)."
    return 0
  fi
  look "$record"
  if [ "$tab_state" != running ]; then
    echo "Cloud worker '$name' is steered through its tab, which does not show it ($tab_state), so the direction was not sent." >&2
    return 1
  fi
  case $tab_status in
    idle | done) ;;
    *) echo "Cloud worker '$name' is not idle (herdr says: ${tab_status:-nothing}), so the direction was not sent. Send it again once it is." >&2; return 1 ;;
  esac
  if [ "$provider" = agy ]; then
    agy_type "$(field "$record" socket)" "$(field "$record" pane)" "$text" || status=$?
  else
    HERDR_SOCKET_PATH=$(field "$record" socket) herdr agent prompt "$(field "$record" pane)" "$text" >/dev/null 2>&1 || status=1
  fi
  case $status in
    0) echo "Sent the direction to cloud worker '$name' in its tab." ;;
    3) echo "The input box of cloud worker '$name' is not empty, or could not be read, so the direction was not sent. Send it again later." >&2; return 1 ;;
    *) echo "herdr did not take the direction for cloud worker '$name'." >&2; return 1 ;;
  esac
}

# Prints $1 and succeeds, unless this run's wake could not hold it: then it waits for a later run, its place unmoved. It is
# printed before its place is staged, since a sweep that fails later still has what it staged committed.
tell() {
  [ -n "$1" ] || return 0
  told=$((told + $(printf '%s\n' "$1" | wc -c)))
  [ "$told" -le 5500 ] || return 1
  printf '%s\n' "$1"
}

# record_told <record> <bookmarks>: the record says what was last told once its place is committed, with the comments of
# that second, for an Anderton that takes the worker over without these bookmarks. The worker's lock alone: the watch may
# commit under the repository's.
record_told() {
  local last started
  # Its worker may be retired at any moment, which must not end the caller's loop over the others.
  started=$(field "$1" startedAt 2>/dev/null) || return 0
  [ -n "$started" ] || return 0
  last=$(jq -c --slurpfile r "$1" '$r[0] as $r | select(.started == $r.startedAt and (.at > $r.cloudLastCommentAt
      or (.at == $r.cloudLastCommentAt and .urls != $r.cloudLastCommentUrls)))
    | {cloudLastCommentAt: .at, cloudLastCommentUrls: .urls}' "$2/cloud-report-$(field "$1" name)" 2>/dev/null) || return 0
  [ -n "$last" ] || return 0
  # Each step checks for itself: the || after this subshell turns set -e off in it. What was read before the lock is asked
  # again under it, since the worker may have been retired or started anew meanwhile.
  (
    lock_worker "$1" || exit 1
    updated=$(mktemp "$1.XXXXXX") || exit 1
    if jq -c --argjson last "$last" --arg started "$started" \
      'select(.startedAt == $started and .cloudLastCommentAt <= $last.cloudLastCommentAt) | . + $last' "$1" > "$updated" && [ -s "$updated" ]; then
      mv -f "$updated" "$1" || rm -f "$updated"
    else
      rm -f "$updated"
    fi
  ) 2>/dev/null || true
}

# told <bookmarks>: as the watch commits them, so nothing told is left out of a record between two sweeps.
told() {
  local place record
  for place in "$1"/cloud-report-*; do
    record="$holders/workers/${place##*/cloud-report-}.json"
    if [ -f "$place" ] && [ -f "$record" ]; then record_told "$record" "$1"; fi
  done
}

# tell_reports <record> <pulls> <index>: each milestone comment after the worker's place, which is staged as it is told.
# A long one is cut to fit a wake, and each is indented so that none of its lines reads as one of the watch's own tags.
tell_reports() {
  local seen item place
  place="cloud-report-$(field "$1" name)"
  seen=$(jq -ce . "$ANDERTON_PROBE_STATE/$place" 2>/dev/null) || seen=null
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    tell "$(printf '%s' "$item" | jq -r .text)" || break
    printf '%s' "$item" | jq -c .place > "$ANDERTON_PROBE_STAGE/$place"
  done <<EOF
$(printf '%s' "$2" | jq -c --argjson i "$3" --argjson seen "$seen" --slurpfile r "$1" '$r[0] as $r
  | def shown: split("\n") | map("  " + .) | join("\n")
      | if utf8bytelength <= 4000 then . else until(utf8bytelength <= 4000; .[0:(length * 0.9 | floor)]) + "\n  (cut: worker.sh output \($r.name) prints it whole)" end;
  (if $seen.started == $r.startedAt then $seen else {at: $r.cloudLastCommentAt, urls: ($r.cloudLastCommentUrls // [])} end) as $from
  | .[$i] as $pull | (($pull // {}).reports // []) as $all
  | $all[] | . as $one | select(.at > $from.at or (.at == $from.at and ($from.urls | index($one.url)) == null))
  | {text: "Cloud worker \($r.name) on \($pull.url):\n\(.body | shown)",
     place: {started: $r.startedAt, at: .at, urls: ([$all[] | select(.at == $one.at) | .url] | .[0:(index($one.url) + 1)])}}')
EOF
}

# tell_tab <record> <pulls> <index>: once, that the tab no longer shows a worker with no RESULT: yet. A Claude session
# goes on, and is steered, without one.
tell_tab() {
  local name text="" now was place
  [ "$(field "$1" provider)" != claude ] || return 0
  name=$(field "$1" name) place="cloud-tab-$name"
  look "$1"
  case $tab_state in running) now=running ;; exited | gone | replaced) now=ended ;; *) return 0 ;; esac
  now="$(field "$1" startedAt) $now"
  was=$(cat "$ANDERTON_PROBE_STATE/$place" 2>/dev/null) || was="$(field "$1" startedAt) running"
  [ "$was" != "$now" ] || return 0
  if [ "$tab_state" != running ] && printf '%s' "$2" | jq -e --argjson i "$3" 'any((.[$i] // {}).reports[]?; .kind == "RESULT") | not' >/dev/null; then
    text="[urgent] Cloud worker $name has no RESULT: yet and its tab no longer shows it ($tab_state), so it can't be steered from here. Its cloud turn may go on: check branch $(field "$1" branch), then retire it (retire.sh $name) or start another."
  fi
  tell "$text" || return 0
  printf '%s\n' "$now" > "$ANDERTON_PROBE_STAGE/$place"
}

# What the caller's cloud workers have to tell. Each worker's place is staged like any probe's bookmark, so it moves only
# once the Anderton has been told (watch.sh), starting from what the record says was last told.
sweep() {
  local records repos repo record found branches group i told=0 failed=""
  records=$("$anderton_scripts/waiting.sh" --cloud-workers)
  [ -n "$records" ] || return 0
  # A worker retired meanwhile has no record any more.
  repos=$(while IFS= read -r record; do field "$record" repo 2>/dev/null || true; done <<< "$records" | sort -u)
  while IFS= read -r repo; do
    branches=() group=()
    while IFS= read -r record; do
      [ "$(field "$record" repo 2>/dev/null || true)" = "$repo" ] || continue
      group+=("$record") branches+=("$(field "$record" branch)")
    done <<< "$records"
    [ "${#group[@]}" -gt 0 ] || continue
    if ! found=$(pulls "$repo" "${branches[@]}" 2>/dev/null); then
      failed="$failed $repo"
      continue
    fi
    i=0
    for record in "${group[@]}"; do
      if [ -f "$record" ]; then
        record_told "$record" "$ANDERTON_PROBE_STATE"
        tell_reports "$record" "$found" "$i"
        tell_tab "$record" "$found" "$i"
      fi
      i=$((i + 1))
    done
  done <<< "$repos"
  [ -z "$failed" ] || { echo "gh could not read the pull requests of cloud workers in$failed" >&2; return 1; }
}

status() {
  local pull
  look "$1"
  pull=$(pull_of "$1" 2>/dev/null) || pull='"unreadable"'
  jq --arg tab "$tab_state" --arg status "$tab_status" --argjson pull "$pull" '
    {mode, provider, repo, branch, base, cloudEnv, cloudSessionId, cloudUrl, pane, tab: $tab, status: (if $status == "" then null else $status end),
     pullRequest: (if ($pull | type) == "object" then $pull | {number, url, state, head, ci,
       lastReport: (.reports | last | if . == null then null else {kind, at, url} end)} else $pull end)}' "$1"
}

output() {
  local pull shown=""
  if pull=$(pull_of "$1" 2>/dev/null); then
    printf '%s' "$pull" | jq -r 'if . == null then "No pull request for its branch yet."
      else "\(.url) (\(.state | ascii_downcase), CI \(.ci // "none" | ascii_downcase)):\n\(.reports | last | .body // "No RESULT:, BLOCKED: or QUESTION: comment yet.")" end'
    shown=1
  else
    echo "gh could not read its pull request." >&2
  fi
  look "$1"
  if [ "$tab_state" = running ]; then
    echo "Screen read of herdr pane $(field "$1" pane) (recent output, not a transcript):"
    if HERDR_SOCKET_PATH=$(field "$1" socket) herdr pane read "$(field "$1" pane)" --source recent --lines 200; then shown=1; fi
  fi
  [ -n "$shown" ]
}

# Closes the worker's pane only while herdr shows the worker there, idle.
close() {
  local name pane _
  name=$(field "$1" name) pane=$(field "$1" pane)
  look "$1"
  case $tab_state:$tab_status in
    running:idle | running:done)
      HERDR_SOCKET_PATH=$(field "$1" socket) herdr pane close "$pane" >/dev/null 2>&1 || true
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        look "$1"
        [ "$tab_state" != gone ] || return 0
        sleep 0.5
      done
      echo "Could not confirm the tab of cloud worker '$name' closed (herdr pane $pane); kept its record." >&2
      return 1
      ;;
    running:*) echo "Cloud worker '$name' is not idle (herdr says: ${tab_status:-nothing}). Retire it once it is." >&2; return 1 ;;
    gone:*) ;;
    exited:* | replaced:*) echo "Left herdr pane $pane open: it no longer shows '$name'." ;;
    *) echo "herdr could not say what runs in pane ${pane:-(none recorded)} of cloud worker '$name'; kept its record." >&2; return 1 ;;
  esac
}

case "${1:-}:$#" in
  plan:6 | plan:7 | plan:8 | sweep:1 | message:3 | status:2 | output:2 | close:2 | told:2) "$@" ;;
  open-items:2) open_items "$2" ;;
  *) echo "usage: cloud-worker.sh plan <root> <provider> <env> <account> <base> [scope] [raw-path] | status|output|open-items|close <record> | message <record> <text> | sweep | told <bookmarks>" >&2; exit 2 ;;
esac
