#!/usr/bin/env bash
# Which Anderton role owns an item, by the item's keys, and the routing of a probe's output by it. The owner is the
# narrowest role whose holder is not known to be gone: the project whose map lists a key, then each scope above it
# (scope a is above a/b), then the repository's role. A key that names a live project, when no map lists any key of the
# item, makes the item a request to that project to claim it.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

help() {
  cat <<'EOF'
usage: owner.sh [--root <path>] <key>...
       owner.sh --route <claim file>   (a probe's output on stdin; what stays with that role on stdout)
Prints the role that owns an item with these keys: "owner<TAB><claim file>", or "claim<TAB><claim file>" for a live
project a key names when no map lists any of the keys. Exit 3: no role owns it. Exit 4: more than one project lists or
matches a key.
A key is a thread key (slack:<channel>:<ts>), a Slack message link (read as its thread's key), or a project's scope or
the last part of one. The maps, per repository, are in anderton/owners.json in the Claude config directory:
  {"<repository root>": [{"scope": "<project scope; {dir} is each file's folder name>", "files": "<absolute glob>"}]}
Each file the glob matches lists its project's keys anywhere in its text; a Slack link there lists its thread.
--route: a line "[key <key>...] <text>" goes to its owner; a first line ending in " probe:" is the output's heading.
EOF
}
usage() {
  help >&2
  exit 2
}
case "$#:${1:-}" in 1:-h | 1:--help) help; exit 0 ;; esac

owners_file="$holders/owners.json"

# map_lookup <root> <key>...: "mapped<TAB><scope>", "named<TAB><scope>", "ambiguous<TAB><why>" or "none". A key a map
# lists wins over a key that names a project, whatever their order; otherwise the first key that settles it decides.
map_lookup() {
  local r=$1 scopes="" f
  shift
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    scopes="$scopes$(jq -r '.scope // empty' "$f" 2>/dev/null)
"
  done <<EOF
$(project_holders "$r")
EOF
  python3 -I -c '
import glob, html, json, os, re, sys, urllib.parse
path, root, claimed, keys = sys.argv[1], sys.argv[2], [s for s in sys.argv[3].split("\n") if s], sys.argv[4:]

LINK = r"https://[A-Za-z0-9-]+\.[Ss][Ll][Aa][Cc][Kk]\.[Cc][Oo][Mm]/archives/([A-Z0-9]+)/p(\d{10})(\d{6})(?:\?([^\s|<>()]*))?"

def thread_of(m):
    thread = urllib.parse.parse_qs(html.unescape(m.group(4) or "")).get("thread_ts", [""])[0]
    return "slack:%s:%s" % (m.group(1), thread if re.fullmatch(r"\d+\.\d+", thread) else m.group(2) + "." + m.group(3))

def norm(k):
    k = html.unescape(k.strip().strip("<>")).split("|", 1)[0]
    m = re.fullmatch(LINK, k)
    return thread_of(m) if m else k

maps = []
try:
    config = json.load(open(path))
    if not isinstance(config, dict) or root not in config:
        raise ValueError("it has no entry for this repository, %s" % root)
    if not isinstance(config[root], list):
        raise ValueError("the entry for %s is not a list" % root)
    for e in config[root]:
        if not isinstance(e, dict) or not isinstance(e.get("scope"), str) or not isinstance(e.get("files"), str):
            raise ValueError("an entry for %s is not {\"scope\": ..., \"files\": ...}" % root)
        if not os.path.isabs(e["files"]):
            raise ValueError("files must be an absolute glob: %s" % e["files"])
        for f in sorted(glob.glob(e["files"])):
            text = open(f, errors="replace").read()
            text += "\n" + "\n".join(thread_of(m) for m in re.finditer(LINK, text))
            maps.append((e["scope"].replace("{dir}", os.path.basename(os.path.dirname(f))), text))
except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
    sys.exit("the ownership maps in %s cannot be read: %s" % (path, error))
keys = [norm(k) for k in keys if k]
known = set(claimed) | {scope for scope, _ in maps}
names = lambda k: [k] if k in known else sorted(s for s in known if s.rsplit("/", 1)[-1] == k)
# A project name is never looked up in the maps: the file of that project names it throughout.
for k in [k for k in keys if not names(k)]:
    listed = re.compile(r"(?<![\w:./-])" + re.escape(k) + r"(?![\w:/-]|\.\w)")
    hits = sorted({scope for scope, text in maps if listed.search(text)})
    if len(hits) > 1:
        print("ambiguous\t%s is listed by more than one project: %s" % (k, ", ".join(hits)))
        sys.exit()
    if hits:
        print("mapped\t" + hits[0])
        sys.exit()
for k in keys:
    named = names(k)
    if len(named) > 1:
        print("ambiguous\t%s names more than one project: %s" % (k, ", ".join(named)))
        sys.exit()
    if named:
        print("named\t" + named[0])
        sys.exit()
print("none")
' "$owners_file" "$r" "$scopes" "$@"
}

# live_role <root> <scope, empty for the repository's>: that role's claim, when it exists and its holder is not known
# to be gone. A holder that cannot be judged counts as live, as it does for role-message.sh.
live_role() {
  local rec
  rec=$(holder_record "$1" "$2")
  [ -n "$rec" ] || return 1
  [ "$(role_liveness_locked "$rec")" != vacant ] || return 1
  printf '%s\n' "$rec"
}
parent_scope() {
  case $1 in */*) printf '%s\n' "${1%/*}" ;; *) printf '\n' ;; esac
}
# owner_chain <root> <scope>: "owner<TAB><claim>" for the narrowest live role from that scope up, the repository's last.
owner_chain() {
  local s=$2 rec
  while :; do
    if rec=$(live_role "$1" "$s"); then
      printf 'owner\t%s\n' "$rec"
      return 0
    fi
    [ -n "$s" ] || return 3
    s=$(parent_scope "$s")
  done
}
# resolve <root> <key>...: prints the verdict; 3 when no role owns it, 4 (why on stderr) when a key is ambiguous.
resolve() {
  local r=$1 found kind scope rec
  shift
  found=$(map_lookup "$r" "$@") || return 1
  kind=${found%%$'\t'*} scope=${found#*$'\t'}
  case $kind in
    mapped) owner_chain "$r" "$scope" ;;
    named)
      if rec=$(live_role "$r" "$scope"); then
        printf 'claim\t%s\n' "$rec"
      else
        owner_chain "$r" "$(parent_scope "$scope")"
      fi
      ;;
    ambiguous)
      echo "$scope" >&2
      return 4
      ;;
    *) return 3 ;;
  esac
}

# route <claim>: sorts a probe's output on stdin for the role of that claim. A line "[key <key>...] <text>" whose owner
# is another role goes to that role's mailbox, one message per role and kind; everything else is printed, without its
# keys. A key two projects list is printed with why. A first line ending in " probe:" is the output's heading, left out
# when every line after it went elsewhere. Exit 5, printing nothing, when an item's owner cannot be found (no usable
# ownership map) or its mailbox cannot take it: the caller keeps the whole run pending and tries it again.
route() {
  local self=$1 r line keys text out status kept=0 failed heading="" n=0 tmp pair kind claim stamp_out ns id body troot tscope
  r=$(jq -er '.root | select(type == "string" and . != "")' "$self" 2>/dev/null) || {
    echo "the claim $self names no repository" >&2
    return 1
  }
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/anderton-route.XXXXXX") || return 1
  : >"$tmp/kept"
  : >"$tmp/forward"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    case $line in
      '[key '*'] '*) ;;
      *)
        if [ "$n" = 1 ]; then
          case $line in *' probe:') heading=$line; continue ;; esac
        fi
        printf '%s\n' "$line" >>"$tmp/kept"
        kept=$((kept + 1))
        continue
        ;;
    esac
    keys=${line#\[key }
    keys=${keys%%\] *}
    text=${line#*\] }
    status=0
    # shellcheck disable=SC2086 # the keys are one word each, never a pattern
    out=$(set -f; resolve "$r" $keys 2>"$tmp/why") || status=$?
    case $status in
      0) ;;
      3)
        printf '%s\n' "$text" >>"$tmp/kept"
        kept=$((kept + 1))
        continue
        ;;
      4)
        printf '%s (not routed: %s)\n' "$line" "$(grep . "$tmp/why" | tail -n 1)" >>"$tmp/kept"
        kept=$((kept + 1))
        continue
        ;;
      *)
        echo "the owner of [key $keys] cannot be found: $(grep . "$tmp/why" | tail -n 1)" >&2
        rm -rf "$tmp"
        return 5
        ;;
    esac
    kind=${out%%$'\t'*} claim=${out#*$'\t'}
    if [ "$claim" = "$self" ] && [ "$kind" = owner ]; then
      printf '%s\n' "$text" >>"$tmp/kept"
      kept=$((kept + 1))
    elif [ "$claim" = "$self" ]; then
      printf '%s (it names your project, and no map of it lists these keys: claim it if it is yours)\n' "$line" >>"$tmp/kept"
      kept=$((kept + 1))
    elif [ "$kind" = owner ]; then
      printf '%s\t%s\t%s\n' "$kind" "$claim" "$text" >>"$tmp/forward"
    else
      printf '%s\t%s\t%s\n' "$kind" "$claim" "$line" >>"$tmp/forward"
    fi
  done
  failed=""
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    kind=${pair%%$'\t'*} claim=${pair#*$'\t'}
    body=$(K="$kind" C="$claim" awk -F '\t' '$1 == ENVIRON["K"] && $2 == ENVIRON["C"] { sub(/^[^\t]*\t[^\t]*\t/, ""); print }' "$tmp/forward")
    # What the item is and what to do with it travel in the text, which every version of the watch shows.
    if [ "$kind" = claim ]; then
      body="Items $(claim_name "$self")'s probe found that name your project, and no map of it lists their keys. If they are your project's, claim them: add their keys to your project's map. Nothing has been answered or approved.

$body"
    else
      body="Items $(claim_name "$self")'s probe found that are yours: their keys put them in your scope. Nothing has been answered or approved.

$body"
    fi
    # The address is read once, and must still be a claim of this version's mailbox: one released meanwhile, or held
    # by an earlier version whose watch reads no mailbox, would never deliver it.
    if ! troot=$(jq -er 'select(.inbox == "mailbox-1") | .root | select(type == "string" and . != "")' "$claim" 2>/dev/null) ||
      ! tscope=$(jq -er '.scope // ""' "$claim" 2>/dev/null) || ! stamp_out=$(message_stamp); then
      failed="the claim of $claim cannot take its items now (released, or on a version whose watch reads no mailbox)"
      continue
    fi
    ns=${stamp_out%% *} id=${stamp_out#* }
    if ! jq -nc --arg id "$id" --arg from "$(claim_name "$self")" --arg scope "$(jq -r '.scope // empty' "$self")" \
      --arg root "$r" --arg body "$body" --arg kind "$kind" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      {id: $id, from: $from, fromScope: (if $scope == "" then null else $scope end), fromRoot: $root, text: $body,
       sentAt: $at, probe: $kind}' >"$tmp/message" ||
      ! mailbox_put "$troot" "$tscope" "$ns" "$id" "$(cat "$tmp/message")" >/dev/null; then
      failed="the mailbox of $(claim_name "$claim") could not be written"
    fi
  done <<EOF
$(cut -f 1,2 "$tmp/forward" | awk '!seen[$0]++')
EOF
  if [ -n "$failed" ]; then
    echo "$failed" >&2
    rm -rf "$tmp"
    return 5
  fi
  if [ -n "$heading" ] && { [ "$kept" -gt 0 ] || [ ! -s "$tmp/forward" ]; }; then printf '%s\n' "$heading"; fi
  cat "$tmp/kept"
  rm -rf "$tmp"
}

root="" self=""
while [ "$#" -gt 0 ]; do
  case $1 in
    --root) [ -n "${2:-}" ] || usage; root=$(project_root "$2"); shift 2 ;;
    --route) [ -n "${2:-}" ] || usage; self=$2; shift 2 ;;
    --) shift; break ;;
    -*) usage ;;
    *) break ;;
  esac
done
require_tools owner.sh
if [ -n "$self" ]; then
  [ "$#" -eq 0 ] || usage
  route "$self"
  exit
fi
[ "$#" -gt 0 ] || usage
resolve "${root:-$(invoking_root)}" "$@"
