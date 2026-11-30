#!/usr/bin/env bash
# Review one commit against its brief with a model family other than its author's: Codex for a Claude or agy author,
# Claude for a Codex one. A worker and its Anderton both run this, so both reviews get the same text.
# Run it in the repository. The reviewer reads copies of the base and head trees, with no history, hooks or settings of
# the repository's, and cannot write. <commit> defaults to HEAD, <base> to the default branch.
# Prints the verdict and the review's path, beside the brief. Exits 0 on APPROVE, 3 on CHANGES, 1 without a verdict.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail

usage="usage: review.sh <author: claude|codex|agy> <brief-file> [commit [base]]"
case ${1:-} in
  claude | agy) reviewer=codex ;;
  codex) reviewer=claude ;;
  *) echo "$usage" >&2; exit 2 ;;
esac
brief=${2:-} commit=${3:-HEAD} base=${4:-}
[ -s "$brief" ] || { echo "$usage
review.sh: no brief in '$brief'." >&2; exit 2; }
command -v "$reviewer" >/dev/null 2>&1 || { echo "review.sh needs the $reviewer CLI on PATH." >&2; exit 2; }
criteria="$(cd "$(dirname "$0")/../references" && pwd)/review.md"
cd "$(git rev-parse --show-toplevel)"
head=$(git rev-parse -q --verify "$commit^{commit}") || { echo "review.sh: no commit '$commit' here." >&2; exit 2; }
for ref in "$base" "$(git symbolic-ref -q --short refs/remotes/origin/HEAD || true)" origin/main origin/master; do
  if [ -n "$ref" ] && git rev-parse -q --verify "$ref^{commit}" >/dev/null; then
    base=$ref
    break
  fi
done
if [ -z "$base" ] || ! base=$(git merge-base "$base" "$head") || [ "$base" = "$head" ]; then
  echo "review.sh: $head changes nothing from its base; pass the base." >&2
  exit 2
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-review.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/change/base" "$work/change/head"
for side in base head; do
  rm -f "$work/index"
  GIT_INDEX_FILE="$work/index" git read-tree "${!side}"
  GIT_INDEX_FILE="$work/index" git checkout-index -a --prefix="$work/change/$side/"
done
git diff --no-ext-diff --no-textconv "$base" "$head" > "$work/change/change.diff"
prompt="$(cat "$criteria")

# The brief

$(cat "$brief")"

review=$(mktemp "$brief.review-$(printf '%.8s' "$head").XXXXXX")
status=0
cd "$work/change"
if [ "$reviewer" = codex ]; then
  codex exec -s read-only --skip-git-repo-check -c approval_policy=never -c model_reasoning_effort=high \
    -c web_search=disabled "$prompt" </dev/null >"$review" 2>"$review.log" || status=$?
  # Codex runs the model its own configuration names, and prints it.
  model=$(sed -n 's/^model: //p' "$review.log" | head -n 1)
  if [ "$status" -eq 0 ] && printf '%s\n' "${model:-none}" | grep -Eiq '(^|[^a-z])(none|mini|nano|lite|small|luna|terra|spark)([^a-z]|$)'; then
    echo "review.sh: ${model:-an unnamed model} may not review; configure Codex's frontier model. $review.log" >&2
    exit 1
  fi
else
  printf '%s' "$prompt" | claude -p --model opus --effort high --tools Read,Grep,Glob --strict-mcp-config \
    --settings '{"disableAllHooks":true}' --no-session-persistence >"$review" 2>"$review.log" || status=$?
fi
verdict=$(grep -Eo 'VERDICT: (APPROVE|CHANGES)' "$review" | tail -n 1 || true)
if [ "$status" -ne 0 ] || [ -z "$verdict" ]; then
  echo "review.sh: $reviewer gave no verdict on $head (exit $status). $review.log" >&2
  exit 1
fi
echo "$verdict on $head (base $base): $review"
[ "$verdict" = "VERDICT: APPROVE" ] || exit 3
