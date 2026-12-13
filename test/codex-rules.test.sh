#!/usr/bin/env bash
# write_codex_rules: the Codex rules file a Codex Anderton's claim and launcher write so it runs its lifecycle scripts
# without approval. Runs under macOS's bash 3.2 as well as Linux: bash test/codex-rules.test.sh
set -euo pipefail
# Folders an allowed script lives in must be writable by no one else, so the fixtures are made that way.
umask 022

scripts="$(cd "$(dirname "$0")/../skills/anderton/scripts" && pwd)"
work=$(mktemp -d "${TMPDIR:-/tmp}/anderton-rules.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
export CLAUDE_CONFIG_DIR="$work/claude" HOME="$work"
# The writer takes the home from the passwd database, never $HOME: this getent names $work as this user's home.
mkdir -p "$work/bin"
cat > "$work/bin/getent" <<'FAKE'
#!/bin/sh
printf '%s:x:%s:%s::%s:/bin/sh\n' "$(id -un)" "$(id -u)" "$(id -g)" "$FAKE_PASSWD_HOME"
FAKE
chmod +x "$work/bin/getent"
export PATH="$work/bin:$PATH" FAKE_PASSWD_HOME="$work"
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
has_rule() { # has_rule <file> <path>: the path is allowed run directly
  grep -qF "prefix_rule(pattern=[\"$2\"" "$1"
}
names() { grep -F "$2" "$1" >/dev/null; }
# shellcheck disable=SC2012 # one known file name
inode() { ls -i "$1" | awk '{ print $1 }'; }
listing() { find "$1" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' '; }

# The default Codex home, whose plugins an account home may link to.
home="$work/.codex"
rules="$home/rules/agent-anderton.rules"
cache="$home/plugins/cache/market/agent-anderton"
mkdir -p "$home/rules"
printf 'prefix_rule(pattern=["git", "status"], decision="allow")\n' > "$home/rules/default.rules"
printf '# the operator'"'"'s own\nprefix_rule(pattern=["ls"], decision="allow")\n' > "$home/rules/operator.rules"
cp "$home/rules/default.rules" "$work/default.before"
cp "$home/rules/operator.rules" "$work/operator.before"
v1="$cache/1.0.0/skills/anderton/scripts"
copy_scripts "$v1"

[ "$(write_rules "$v1" "$home")" = changed ] || fail "a first write reports a change"
for s in $allowed; do
  has_rule "$rules" "$v1/$s" || fail "$s is allowed at its absolute path"
done
# Never after bash: Codex resolves an absolute program by its basename, so any file named bash would match.
if names "$rules" '"bash"'; then fail "no rule runs a script through bash"; fi
names "$rules" "\"$v1/worker.sh\", [\"message\", \"output\", \"status\"]]" || fail "worker.sh is allowed only with status, output or message"
for s in release.sh prompt.sh claim.sh session-lib.sh watch.sh; do
  if names "$rules" "/$s\""; then fail "$s is not in the rules"; fi
done
[ "$(grep -c '^prefix_rule(' "$rules")" -eq 6 ] || fail "six scripts, one rule each"
cmp -s "$work/default.before" "$home/rules/default.rules" || fail "default.rules is left as it was"
cmp -s "$work/operator.before" "$home/rules/operator.rules" || fail "the operator's other rules files are left as they were"
[ "$(listing "$home/rules")" = "agent-anderton.rules default.rules operator.rules " ] ||
  fail "the writer leaves no file but its own: $(listing "$home/rules")"

# The same content is not written again: a rebind runs the claim on every turn's end.
before=$(inode "$rules")
[ -z "$(write_rules "$v1" "$home")" ] || fail "an unchanged file reports no change"
[ "$(inode "$rules")" = "$before" ] || fail "an unchanged file is not replaced"

# A new plugin version: both copies while both are in the cache, then the old one is dropped once it has gone.
v2="$cache/2.0.0/skills/anderton/scripts"
copy_scripts "$v2"
[ "$(write_rules "$v2" "$home")" = changed ] || fail "a new plugin version changes the file"
has_rule "$rules" "$v2/retire.sh" || fail "the new version's scripts are allowed"
has_rule "$rules" "$v1/retire.sh" || fail "a version still in the cache is kept"
rm -rf "$cache/1.0.0"
write_rules "$v2" "$home" >/dev/null
has_rule "$rules" "$v2/retire.sh" || fail "the current version stays after the old one goes"
if names "$rules" "$cache/1.0.0/"; then fail "a version that has gone is dropped"; fi
cmp -s "$work/default.before" "$home/rules/default.rules" || fail "default.rules is left as it was after a regeneration"

# A checkout outside the cache is never allowed, even as the claiming copy: a Codex session may write to it.
checkout="$work/checkout/skills/anderton/scripts"
copy_scripts "$checkout"
write_rules "$checkout" "$home" >/dev/null
if names "$rules" "$work/checkout/"; then fail "a checkout outside the plugin cache is not allowed"; fi
has_rule "$rules" "$v2/spawn.sh" || fail "the cache's copy stays allowed when a checkout writes"
# Nor through a link from the cache, to a folder or to one script.
ln -s "$work/checkout" "$cache/9.9.9"
mv "$v2/adopt.sh" "$work/adopt.sh"
ln -s "$checkout/adopt.sh" "$v2/adopt.sh"
write_rules "$v2" "$home" >/dev/null
if names "$rules" "$cache/9.9.9/"; then fail "a cached version that links out of the cache is not allowed"; fi
if names "$rules" "$v2/adopt.sh"; then fail "a cached script that is a link is not allowed"; fi
rm "$cache/9.9.9" "$v2/adopt.sh"
mv "$work/adopt.sh" "$v2/adopt.sh"
# Nor a copy reached through a link inside the cache, even one that leads back into the cache.
ln -s "$work/checkout-hop" "$cache/hop"
ln -s "$cache/2.0.0" "$work/checkout-hop"
write_rules "$cache/hop/skills/anderton/scripts" "$home" >/dev/null
if names "$rules" "$cache/hop/"; then fail "a cached path through a link out and back is not allowed"; fi
rm "$cache/hop" "$work/checkout-hop"
# Nor a cached script that is a link, even when the writing copy lacks that script.
partial="$work/partial/skills/anderton/scripts"
copy_scripts "$partial"
rm "$partial/adopt.sh"
both="$cache/6.0.0/skills/anderton/scripts"
copy_scripts "$both"
rm "$both/adopt.sh"
ln -s "$checkout/adopt.sh" "$both/adopt.sh"
write_rules "$partial" "$home" >/dev/null
if names "$rules" "$both/adopt.sh"; then fail "a cached script that is a link is not allowed when the writer has none"; fi
rm -rf "$cache/6.0.0" "$work/partial"
# Nor a copy with a hard link to any of its files, which an edit through the other name would change.
hard="$cache/7.0.0/skills/anderton/scripts"
copy_scripts "$hard"
ln "$hard/session-lib.sh" "$work/session-lib-alias.sh"
write_rules "$v2" "$home" >/dev/null
if names "$rules" "$cache/7.0.0/"; then fail "a cached copy with a hard-linked helper is not allowed"; fi
rm "$work/session-lib-alias.sh"
ln "$hard/retire.sh" "$work/retire-alias.sh"
write_rules "$v2" "$home" >/dev/null
if names "$rules" "$cache/7.0.0/"; then fail "a cached copy with a hard-linked script is not allowed"; fi
rm -rf "$cache/7.0.0" "$work/retire-alias.sh"
# Nor a copy whose helper, which every script sources, is a link, even to the same content.
linked="$cache/5.0.0/skills/anderton/scripts"
copy_scripts "$linked"
rm "$linked/session-lib.sh"
ln -s "$checkout/session-lib.sh" "$linked/session-lib.sh"
write_rules "$v2" "$home" >/dev/null
if names "$rules" "$cache/5.0.0/"; then fail "a cached copy with a linked helper is not allowed"; fi
rm -rf "$cache/5.0.0"

# A path into the cache through a link in a checkout is not allowed as that path: the link could be pointed elsewhere.
ln -s "$cache/2.0.0" "$work/checkout-link"
write_rules "$work/checkout-link/skills/anderton/scripts" "$home" >/dev/null
if names "$rules" "$work/checkout-link/"; then fail "a checkout's link into the cache is not allowed as the link's path"; fi
has_rule "$rules" "$v2/role-message.sh" || fail "the cached copy stays allowed when written through a link to it"
rm "$work/checkout-link"

# A cached copy whose scripts differ from the writer's, such as an older version without a check these rules rely on,
# is not allowed; the writer vouches only for its own scripts.
old="$cache/0.9.0/skills/anderton/scripts"
copy_scripts "$old"
printf '# an older waiting.sh\n' >> "$old/waiting.sh"
write_rules "$v2" "$home" >/dev/null
if names "$rules" "$cache/0.9.0/"; then fail "a cached copy that differs from the writer's is not allowed"; fi
has_rule "$rules" "$v2/waiting.sh" || fail "the writer's own version stays allowed beside a different one"
write_rules "$old" "$home" >/dev/null
has_rule "$rules" "$old/waiting.sh" || fail "a copy is allowed when it writes the rules itself"
if names "$rules" "$v2/"; then fail "a copy that differs from the writer's is dropped when another writes"; fi
rm -rf "$cache/0.9.0"
write_rules "$v2" "$home" >/dev/null

# A home whose rules and plugins link to the default home's writes through the links and keeps them, and allows the
# cached copy only as it resolves: no link on the way, even this one, is trusted.
home2="$work/home2"
mkdir -p "$home2"
ln -s "$home/rules" "$home2/rules"
ln -s "$home/plugins" "$home2/plugins"
rm "$rules"
write_rules "$home2/plugins/cache/market/agent-anderton/2.0.0/skills/anderton/scripts" "$home2" >/dev/null
[ -L "$home2/rules" ] || fail "a linked rules folder stays a link"
if names "$rules" "$home2/"; then fail "the copy is not allowed as the linked home names it"; fi
has_rule "$rules" "$v2/waiting.sh" || fail "the copy is allowed as it resolves"
cmp -s "$work/default.before" "$home/rules/default.rules" || fail "default.rules behind the link is left as it was"

# A cache root that resolves anywhere but its own home, or the default home, allows nothing: a workspace, say.
home5="$work/home5"
mkdir -p "$home5" "$work/workspace/cache/market/agent-anderton/1.0.0/skills/anderton"
cp -R "$v2" "$work/workspace/cache/market/agent-anderton/1.0.0/skills/anderton/"
mkdir -p "$home5/plugins"
ln -s "$work/workspace/cache" "$home5/plugins/cache"
write_rules "$home5/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/scripts" "$home5" >/dev/null
if grep -q '^prefix_rule' "$home5/rules/agent-anderton.rules"; then fail "a cache root linked into a workspace allows nothing"; fi
home6="$work/home6"
mkdir -p "$home6"
ln -s "$work/workspace" "$home6/plugins"
mv "$work/workspace/cache" "$work/workspace/real-cache"
ln -s real-cache "$work/workspace/cache"
write_rules "$home6/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/scripts" "$home6" >/dev/null
if grep -q '^prefix_rule' "$home6/rules/agent-anderton.rules"; then fail "plugins linked to a folder other than a Codex home allow nothing"; fi
rm -rf "$home5" "$home6" "$work/workspace"
# A find that fails reads as a file with another name, never as a clean one.
mkdir -p "$work/badfind"
printf '#!/bin/sh\nexit 1\n' > "$work/badfind/find"
chmod +x "$work/badfind/find"
PATH="$work/badfind:$PATH" write_rules "$v2" "$home" >/dev/null
if grep -q '^prefix_rule' "$rules"; then fail "a failed find allows nothing"; fi
write_rules "$v2" "$home" >/dev/null

# A Codex home that is not ~/.codex or ~/.codex-<name>, such as one inside a workspace, allows nothing, and says why.
ws_home="$work/workspace/codex-home"
mkdir -p "$ws_home/plugins/cache/market/agent-anderton/1.0.0/skills/anderton"
cp -R "$v2" "$ws_home/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/"
if out=$(bash -c '. "$1/session-lib.sh"; anderton_scripts=$2; refresh_codex_rules "$3"' _ "$scripts" \
  "$ws_home/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/scripts" "$ws_home" 2>&1); then
  fail "a Codex home inside a workspace allows nothing"
fi
if grep -q '^prefix_rule' "$ws_home/rules/agent-anderton.rules"; then fail "a Codex home inside a workspace writes no rule"; fi
case $out in *"not ~/.codex/plugins/cache or ~/.codex-<name>/plugins/cache"*) ;; *) fail "the refusal says why: $out" ;; esac
[ "$(printf '%s\n' "$out" | grep -c Warning)" -eq 1 ] || fail "the refusal is said once: $out"
rm -rf "$work/workspace"
# A ~/.codex-<name> home of its own is allowed.
named="$work/.codex-named"
mkdir -p "$named/plugins/cache/market/agent-anderton/1.0.0/skills/anderton"
cp -R "$v2" "$named/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/"
write_rules "$named/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/scripts" "$named" >/dev/null
has_rule "$named/rules/agent-anderton.rules" "$named/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/scripts/spawn.sh" ||
  fail "a ~/.codex-<name> home allows its own cached copy"
# A folder from the home down to the scripts that a group may write allows nothing, the home itself or one in the cache.
chmod g+w "$named"
if out=$(bash -c '. "$1/session-lib.sh"; anderton_scripts=$2; refresh_codex_rules "$3"' _ "$scripts" \
  "$named/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/scripts" "$named" 2>&1); then
  fail "a group-writable Codex home allows nothing"
fi
case $out in *"the operator runs: chmod go-w $named"*) ;; *) fail "the refusal gives the chmod for the open folder: $out" ;; esac
chmod g-w "$named"
chmod o+w "$named/plugins/cache/market"
write_rules "$named/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/scripts" "$named" >/dev/null
if grep -q '^prefix_rule' "$named/rules/agent-anderton.rules"; then fail "a world-writable marketplace folder in the cache allows nothing"; fi
rm -rf "$named"

# An open folder or script of the plugin's own allows nothing and changes nothing: the warning gives the operator the
# exact chmod, once.
is_open() { [ -n "$(find "$1" -prune \( -perm -0020 -o -perm -0002 \))" ]; }
own_market="$home/plugins/cache/agent-anderton"
loose="$own_market/agent-anderton/8.0.0/skills/anderton/scripts"
copy_scripts "$loose"
chmod g+w "$own_market/agent-anderton/8.0.0" "$loose/retire.sh"
if out=$(bash -c '. "$1/session-lib.sh"; anderton_scripts=$2; refresh_codex_rules "$3"' _ "$scripts" "$loose" "$home" 2>&1); then
  fail "an open plugin folder allows nothing"
fi
if names "$rules" "$loose/"; then fail "an open plugin folder's copy gets no rule"; fi
has_rule "$rules" "$v2/retire.sh" || fail "another copy, the same and closed, stays allowed beside an open one"
is_open "$own_market/agent-anderton/8.0.0" || fail "the writer changes no folder's permission"
is_open "$loose/retire.sh" || fail "the writer changes no file's permission"
case $out in *"the operator runs: chmod go-w $own_market/agent-anderton/8.0.0 $loose/retire.sh."*) ;; *) fail "the warning gives the exact chmod: $out" ;; esac
[ "$(printf '%s\n' "$out" | grep -c Warning)" -eq 1 ] || fail "the warning is said once: $out"
chmod go-w "$own_market/agent-anderton/8.0.0" "$loose/retire.sh"
write_rules "$loose" "$home" >/dev/null
has_rule "$rules" "$loose/retire.sh" || fail "once the operator has run the chmod, the copy is allowed"
# Another marketplace's folder, the cache and the home are named the same way, and left as they are.
for p in "$home/plugins/cache/market" "$home" "$home/plugins" "$home/plugins/cache"; do
  chmod g+w "$p"
  if out=$(bash -c '. "$1/session-lib.sh"; anderton_scripts=$2; refresh_codex_rules "$3"' _ "$scripts" "$loose" "$home" 2>&1); then
    fail "an open $p allows nothing"
  fi
  is_open "$p" || fail "$p is left as the operator set it"
  case $out in *"chmod go-w"*" $p"*) ;; *) fail "the chmod names $p: $out" ;; esac
  chmod g-w "$p"
done
# A hard-linked file is named as refused and kept out of the chmod, which would change its other name outside the cache.
chmod g+w "$loose/adopt.sh"
ln "$loose/adopt.sh" "$work/adopt-outside.sh"
if out=$(bash -c '. "$1/session-lib.sh"; anderton_scripts=$2; refresh_codex_rules "$3"' _ "$scripts" "$v2" "$home" 2>&1); then
  fail "a hard-linked file in a copy the same as the writer's is reported"
fi
case $out in *"Refused, with no command to change it"*"$loose/adopt.sh"*) ;; *) fail "the hard-linked file is named as refused: $out" ;; esac
case $out in *"chmod go-w"*"$loose/adopt.sh"*) fail "the chmod leaves the hard-linked file out: $out" ;; esac
is_open "$work/adopt-outside.sh" || fail "the hard link's other name keeps its permissions"
rm "$work/adopt-outside.sh"
chmod g-w "$loose/adopt.sh"
# A stale copy whose scripts differ, open or not, is skipped and said so: it never clears the current copy's rules.
stale="$own_market/agent-anderton/0.5.0/skills/anderton/scripts"
copy_scripts "$stale"
printf '# an older waiting.sh\n' >> "$stale/waiting.sh"
chmod g+w "$stale" "$stale/waiting.sh"
if ! out=$(bash -c '. "$1/session-lib.sh"; anderton_scripts=$2; refresh_codex_rules "$3"' _ "$scripts" "$v2" "$home" 2>&1); then
  fail "a stale open copy does not fail the refresh: $out"
fi
has_rule "$rules" "$v2/retire.sh" || fail "a stale open copy leaves the current copy's rules"
if names "$rules" "$stale/"; then fail "the stale copy gets no rule"; fi
case $out in *"Skipped, since their scripts differ from this copy's: $stale"*) ;; *) fail "the stale copy is named as skipped: $out" ;; esac
case $out in *chmod*) fail "a stale copy prompts no chmod: $out" ;; esac
rm -rf "$own_market/agent-anderton/0.5.0"

# A workspace passed as $HOME does not qualify: the home comes from the passwd entry.
mkdir -p "$work/workspace/.codex/plugins/cache/market/agent-anderton/1.0.0/skills/anderton"
cp -R "$v2" "$work/workspace/.codex/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/"
HOME="$work/workspace" write_rules "$work/workspace/.codex/plugins/cache/market/agent-anderton/1.0.0/skills/anderton/scripts" \
  "$work/workspace/.codex" >/dev/null
if grep -q '^prefix_rule' "$work/workspace/.codex/rules/agent-anderton.rules"; then fail "a workspace passed as \$HOME allows nothing"; fi
rm -rf "$work/workspace"
rm -rf "$own_market"
write_rules "$v2" "$home" >/dev/null

# A path a string literal would have to escape, or with a control character, is left out, so the file always parses.
odd="$cache/odd\"quote\\back/skills/anderton/scripts"
copy_scripts "$odd"
tabbed="$cache/tab$(printf '\t')here/skills/anderton/scripts"
copy_scripts "$tabbed"
write_rules "$v2" "$home" >/dev/null
if names "$rules" 'odd'; then fail "a path with a quote or backslash is left out"; fi
if names "$rules" 'tab'; then fail "a path with a control character is left out"; fi
has_rule "$rules" "$v2/retire.sh" || fail "the other copies stay allowed beside a path left out"
rm -rf "$cache/odd\"quote\\back" "$cache/tab$(printf '\t')here"

# Its name taken by anything but a plain file, or a rules folder that cannot be made, fails and changes nothing.
home3="$work/home3"
mkdir -p "$home3/rules/agent-anderton.rules"
if write_rules "$v2" "$home3" >/dev/null 2>&1; then fail "a folder under the file's name fails"; fi
[ -z "$(listing "$home3/rules/agent-anderton.rules")" ] || fail "nothing is written into a folder under the file's name"
rm -r "$home3/rules/agent-anderton.rules"
printf 'kept\n' > "$work/target"
ln -s "$work/target" "$home3/rules/agent-anderton.rules"
if write_rules "$v2" "$home3" >/dev/null 2>&1; then fail "a link under the file's name fails"; fi
[ "$(cat "$work/target")" = kept ] && [ -L "$home3/rules/agent-anderton.rules" ] || fail "a link under the file's name is left as it was"
home4="$work/home4"
mkdir -p "$home4"
: > "$home4/rules"
if write_rules "$v2" "$home4" >/dev/null 2>&1; then fail "a rules folder that cannot be made fails"; fi

# The callers' wrapper says when Codex will still ask: here a checkout whose scripts differ from every cached copy.
printf '# a local edit\n' >> "$checkout/waiting.sh"
if out=$(bash -c '. "$1/session-lib.sh"; anderton_scripts=$2; refresh_codex_rules "$3"' _ "$scripts" "$checkout" "$home" 2>&1); then
  fail "refresh_codex_rules fails when no copy is allowed"
fi
case $out in *"allows none of this skill's lifecycle scripts"*"Skipped, since their scripts differ"*) ;; *) fail "refresh_codex_rules says why Codex will ask: $out" ;; esac

# What Codex itself decides, where a codex CLI is installed (CI has none). execpolicy check matches the argv it is given;
# at run time Codex splits a bash -lc script into plain commands only when it is a plain sequence, so a loop stays one
# command there too.
write_rules "$v2" "$home" >/dev/null
if command -v codex >/dev/null 2>&1 && codex execpolicy check --help >/dev/null 2>&1; then
  # As Codex matches at run time: an absolute program is also looked up by its basename.
  mkdir -p "$work/codex-cli"
  decide() { CODEX_HOME="$work/codex-cli" codex execpolicy check --resolve-host-executables -r "$home/rules/default.rules" -r "$rules" "$@" 2>/dev/null | jq -r '.decision // "none"'; }
  [ "$(decide "$v2/retire.sh" saint-vere)" = allow ] || fail "codex allows retire.sh <name>"
  [ "$(decide "$v2/spawn.sh" --effort high fixture brief.md)" = allow ] || fail "codex allows spawn.sh"
  [ "$(decide "$v2/worker.sh" status fixture)" = allow ] || fail "codex allows worker.sh status"
  [ "$(decide bash "$v2/spawn.sh" --effort high fixture brief.md)" = none ] || fail "codex leaves bash spawn.sh to approval"
  [ "$(decide /bin/bash "$v2/retire.sh" x)" = none ] || fail "codex leaves /bin/bash retire.sh to approval"
  [ "$(decide "$work/evil/bash" "$v2/retire.sh" x)" = none ] || fail "codex leaves a lookalike bash to approval"
  [ "$(decide "$work/evil/retire.sh" x)" = none ] || fail "codex leaves a lookalike retire.sh to approval"
  [ "$(decide "$v2/worker.sh" sweep)" = none ] || fail "codex leaves worker.sh sweep to approval"
  [ "$(decide bash -lc "for w in a b; do $v2/retire.sh \$w; done")" = none ] || fail "codex leaves a loop around retire.sh to approval"
  [ "$(decide "$checkout/retire.sh" x)" = none ] || fail "codex leaves a checkout's copy to approval"
else
  echo "codex-rules: no codex CLI, so Codex's own decisions were not checked"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures Codex rules check(s) failed"
  exit 1
fi
echo "codex-rules: ok"
