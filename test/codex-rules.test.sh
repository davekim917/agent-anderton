#!/usr/bin/env bash
# write_codex_rules: the Codex rules file a Codex Anderton's claim and launcher write so it runs its lifecycle scripts
# without approval. Runs under macOS's bash 3.2 as well as Linux: bash test/codex-rules.test.sh
set -euo pipefail

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-rules.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
export CLAUDE_CONFIG_DIR="$work/claude"
failures=0
fail() {
  echo "FAIL: $1"
  failures=$((failures + 1))
}
allowed="spawn.sh retire.sh worker.sh waiting.sh role-message.sh adopt.sh"

# write_rules <scripts folder> <codex home>: runs the writer as that copy of the scripts; prints "changed" when it
# rewrote the file.
write_rules() {
  bash -c '. "$1/session-lib.sh"; anderton_scripts=$2; write_codex_rules "$3" || exit; [ -z "${codex_rules_changed:-}" ] || echo changed' \
    _ "$scripts" "$1" "$2"
}
copy_scripts() {
  mkdir -p "$1"
  cp "$scripts"/*.sh "$1/"
}
has_rule() { # has_rule <file> <path>: the path is allowed run directly and as bash <path>
  grep -qF "prefix_rule(pattern=[\"$2\"" "$1" && grep -qF "prefix_rule(pattern=[\"bash\", \"$2\"" "$1"
}
# shellcheck disable=SC2012 # one known file name
inode() { ls -i "$1" | awk '{ print $1 }'; }
listing() { find "$1" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' '; }

home="$work/home"
rules="$home/rules/agent-anderton.rules"
mkdir -p "$home/rules"
printf 'prefix_rule(pattern=["git", "status"], decision="allow")\n' > "$home/rules/default.rules"
printf '# the operator'"'"'s own\nprefix_rule(pattern=["ls"], decision="allow")\n' > "$home/rules/operator.rules"
cp "$home/rules/default.rules" "$work/default.before"
cp "$home/rules/operator.rules" "$work/operator.before"
v1="$work/cache/1.0.0/scripts"
copy_scripts "$v1"

[ "$(write_rules "$v1" "$home")" = changed ] || fail "a first write reports a change"
for s in $allowed; do
  has_rule "$rules" "$v1/$s" || fail "$s is allowed at its absolute path, directly and through bash"
done
grep -qF "\"$v1/worker.sh\", [\"message\", \"output\", \"status\"]]" "$rules" ||
  fail "worker.sh is allowed only with status, output or message"
for s in release.sh prompt.sh claim.sh session-lib.sh watch.sh; do
  if grep -qF "/$s\"" "$rules"; then fail "$s is not in the rules"; fi
done
[ "$(grep -c '^prefix_rule(' "$rules")" -eq 12 ] || fail "six scripts, two rules each"
cmp -s "$work/default.before" "$home/rules/default.rules" || fail "default.rules is left as it was"
cmp -s "$work/operator.before" "$home/rules/operator.rules" || fail "the operator's other rules files are left as they were"
[ "$(listing "$home/rules")" = "agent-anderton.rules default.rules operator.rules " ] ||
  fail "the writer leaves no file but its own: $(listing "$home/rules")"

# The same content is not written again: a rebind runs the claim on every turn's end.
before=$(inode "$rules")
[ -z "$(write_rules "$v1" "$home")" ] || fail "an unchanged file reports no change"
[ "$(inode "$rules")" = "$before" ] || fail "an unchanged file is not replaced"

# A new plugin version: a folder still on disk is kept, one that has gone is dropped.
v2="$work/cache/2.0.0/scripts"
copy_scripts "$v2"
[ "$(write_rules "$v2" "$home")" = changed ] || fail "a new scripts folder changes the file"
has_rule "$rules" "$v2/retire.sh" || fail "the claiming copy's scripts are allowed"
has_rule "$rules" "$v1/retire.sh" || fail "an earlier folder still on disk is kept"
rm -rf "$work/cache/1.0.0"
write_rules "$v2" "$home" >/dev/null
has_rule "$rules" "$v2/retire.sh" || fail "the current folder stays after the old one goes"
if grep -qF "$v1/" "$rules"; then fail "a folder that has gone is dropped"; fi
cmp -s "$work/default.before" "$home/rules/default.rules" || fail "default.rules is left as it was after a regeneration"

# Every agent-anderton copy in the home's plugin cache, whichever copy writes.
cached="$home/plugins/cache/market/agent-anderton/3.0.0/skills/anderton/scripts"
copy_scripts "$cached"
write_rules "$v2" "$home" >/dev/null
has_rule "$rules" "$cached/spawn.sh" || fail "the home's cached plugin copy is allowed"

# A scripts folder reached through a link is allowed as invoked and as resolved.
ln -s "$work/cache/2.0.0" "$work/current"
write_rules "$work/current/scripts" "$home" >/dev/null
has_rule "$rules" "$work/current/scripts/adopt.sh" || fail "the folder as invoked is allowed"
has_rule "$rules" "$v2/adopt.sh" || fail "the folder as resolved is allowed"

# A home whose rules folder links to another home's writes through the link and keeps it.
home2="$work/home2"
mkdir -p "$home2"
ln -s "$home/rules" "$home2/rules"
rm "$rules"
write_rules "$v2" "$home2" >/dev/null
[ -L "$home2/rules" ] || fail "a linked rules folder stays a link"
has_rule "$rules" "$v2/waiting.sh" || fail "the file is written into the linked folder"
cmp -s "$work/default.before" "$home/rules/default.rules" || fail "default.rules behind the link is left as it was"

# A path is a valid string literal whatever it holds; one with a control character is left out.
odd="$work/odd \"quote\" back\\slash/scripts"
copy_scripts "$odd"
write_rules "$odd" "$home" >/dev/null
grep -qF 'odd \"quote\" back\\slash/scripts/retire.sh"' "$rules" || fail "a quote or backslash in a path is escaped"
tabbed="$work/tab$(printf '\t')here/scripts"
copy_scripts "$tabbed"
write_rules "$tabbed" "$home" >/dev/null
if grep -q 'tab.here' "$rules"; then fail "a path with a control character is left out"; fi

# A rules folder that cannot be written fails, and nothing else is touched.
home3="$work/home3"
mkdir -p "$home3"
: > "$home3/rules"
if write_rules "$v2" "$home3" >/dev/null 2>&1; then fail "a rules folder that cannot be made fails"; fi

# What Codex itself decides, where a codex CLI is installed (CI has none).
if command -v codex >/dev/null 2>&1 && codex execpolicy check --help >/dev/null 2>&1; then
  decide() { codex execpolicy check -r "$home/rules/default.rules" -r "$rules" "$@" | jq -r '.decision // "none"'; }
  [ "$(decide "$v2/retire.sh" saint-vere)" = allow ] || fail "codex allows retire.sh <name>"
  [ "$(decide bash "$v2/spawn.sh" --effort high fixture brief.md)" = allow ] || fail "codex allows bash spawn.sh"
  [ "$(decide "$v2/worker.sh" sweep)" = none ] || fail "codex leaves worker.sh sweep to approval"
  [ "$(decide bash -lc "for w in a b; do $v2/retire.sh \$w; done")" = none ] || fail "codex leaves a loop around retire.sh to approval"
  [ "$(decide "$work/elsewhere/scripts/retire.sh" x)" = none ] || fail "codex leaves a lookalike path to approval"
else
  echo "codex-rules: no codex CLI, so Codex's own decisions were not checked"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures Codex rules check(s) failed"
  exit 1
fi
echo "codex-rules: ok"
