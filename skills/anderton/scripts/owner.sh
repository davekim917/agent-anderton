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
    mapped)
      # Listed by a project whose chain has no live holder at all: an owner exists, none can take it.
      owner_chain "$r" "$scope" || {
        echo "$scope and every role above it have no live holder" >&2
        return 6
      }
      ;;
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

# who <claim>: its holder's name, or the claim file when that cannot be read.
who() {
  claim_name "$1" 2>/dev/null || printf '%s\n' "$1"
}

# The text that marks an item kept here because it could not go to its owner, for the holder who reads it.
not_routed() { # not_routed <owner> <why> <line>
  printf 'NOT ROUTED (belongs to %s: %s; hand it to that Anderton with role-message.sh, or to the repository'"'"'s Anderton when its owner is unknown, and never report it to the user as your own news): %s\n' "$1" "$2" "$3"
}

# route <claim>: sorts a probe's output on stdin for the role of that claim. A line "[key <key>...] <text>" whose owner
# is another role goes to that role's mailbox; everything else is printed, unkeyed lines without change. Each item is
# sent once: its id is a hash of its line, and the owner's mailbox keeps a mark of each id it took (.taken/), so an item
# a later run prints again is not sent again; the items of one owner not yet taken ride one message. A role holding a
# scope forwards only inside its own workgroup (its scope before the first "/"); only the repository's role forwards
# across workgroups, and an item for another workgroup is printed flagged NOT FORWARDED. An item whose owner cannot be
# found or reached (no usable ownership map, an owner whose claim vanished, or whose mailbox cannot take it) is printed
# flagged NOT ROUTED, and stderr's last line is "not routed <n>: <why>". A first line ending in " probe:" is the
# output's heading, left out when nothing else is printed. Exit 1 when it cannot work at all.
route() {
  local self=$1 r reach sub scope line n=0 heading="" tmp keys keylist text out status why id kind claim dest pair mailbox
  local troot tscope fresh bid stamp unrouted=0 unmarked=0 last_why=""
  r=$(jq -er '.root | select(type == "string" and . != "")' "$self" 2>/dev/null) || {
    echo "the claim $self names no repository" >&2
    return 1
  }
  scope=$(jq -r '.scope // ""' "$self")
  # A scope whose part before the first "/" is empty is a workgroup of its own, with nothing under it.
  reach=${scope%%/*} sub=/
  if [ -z "$reach" ]; then reach=$scope sub=""; fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/anderton-route.XXXXXX")
  : >"$tmp/kept"
  : >"$tmp/forward"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    if [ "$n" = 1 ]; then
      case $line in '[key '*) ;; *' probe:') heading=$line; continue ;; esac
    fi
    case $line in
      '[key '*'] '*) ;;
      *)
        printf '%s\n' "$line" >>"$tmp/kept"
        continue
        ;;
    esac
    keys=${line#\[key }
    keys=${keys%%\] *}
    text=${line#*\] }
    status=0
    # Split on spaces, never globbed: a key is not a pattern.
    read -r -a keylist <<EOF
$keys
EOF
    out=$(resolve "$r" ${keylist[@]+"${keylist[@]}"} 2>"$tmp/why") || status=$?
    why=$(grep . "$tmp/why" | tail -n 1) || why=""
    case $status in
      0) ;;
      3)
        printf '%s\n' "$text" >>"$tmp/kept"
        continue
        ;;
      6)
        not_routed "a project whose roles have no live holder" "$why" "$line" >>"$tmp/kept"
        unrouted=$((unrouted + 1)) last_why="[key $keys]: $why"
        continue
        ;;
      4)
        not_routed "more than one project" "$why" "$line" >>"$tmp/kept"
        unrouted=$((unrouted + 1)) last_why=$why
        continue
        ;;
      *)
        not_routed "an owner that cannot be found" "${why:-the owner lookup failed}" "$line" >>"$tmp/kept"
        unrouted=$((unrouted + 1)) last_why="the owner of [key $keys] cannot be found: $why"
        continue
        ;;
    esac
    kind=${out%%$'\t'*} claim=${out#*$'\t'}
    if [ "$claim" = "$self" ] && [ "$kind" = owner ]; then
      printf '%s\n' "$text" >>"$tmp/kept"
      continue
    fi
    if [ "$claim" = "$self" ]; then
      printf '%s (it names your project, and no map of it lists these keys: claim it if it is yours)\n' "$line" >>"$tmp/kept"
      continue
    fi
    if ! dest=$(jq -er '.scope // ""' "$claim" 2>/dev/null); then
      not_routed "$claim" "its claim vanished while this ran" "$line" >>"$tmp/kept"
      unrouted=$((unrouted + 1)) last_why="the claim $claim vanished while this ran"
      continue
    fi
    if [ -n "$reach" ] && [ "$dest" != "$reach" ] && { [ -z "$sub" ] || case $dest in "$reach"/*) false ;; *) true ;; esac; }; then
      printf 'NOT FORWARDED (belongs to %s, outside this role'"'"'s workgroup, %s; only the repository'"'"'s Anderton forwards across workgroups, so hand it to that one with role-message.sh, and never report it to the user as your own news): %s\n' \
        "${dest:-the repository}" "$reach" "$line" >>"$tmp/kept"
      echo "not forwarded: [key $keys] belongs to ${dest:-the repository}, outside workgroup $reach" >&2
      continue
    fi
    id=$(printf '%s' "$line" | git hash-object --stdin)
    printf '%s\t%s\t%s\t%s\n' "$kind" "$claim" "$id" "$line" >>"$tmp/forward"
  done
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    kind=${pair%%$'\t'*} claim=${pair#*$'\t'}
    K="$kind" C="$claim" awk -F '\t' '$1 == ENVIRON["K"] && $2 == ENVIRON["C"]' "$tmp/forward" >"$tmp/items"
    if ! troot=$(jq -er 'select(.inbox == "mailbox-1") | .root | select(type == "string" and . != "")' "$claim" 2>/dev/null) ||
      ! tscope=$(jq -er '.scope // ""' "$claim" 2>/dev/null); then
      why="its claim cannot take items now (released, or on a version whose watch reads no mailbox)"
      while IFS=$'\t' read -r _ _ _ line; do not_routed "$(who "$claim")" "$why" "$line" >>"$tmp/kept"; done <"$tmp/items"
      unrouted=$((unrouted + $(wc -l <"$tmp/items"))) last_why="$(who "$claim"): $why"
      continue
    fi
    mailbox=$(mailbox_dir "$troot" "$tscope")
    # The items this mailbox has not taken yet; one it took before (marked within 30 days) is not sent again.
    : >"$tmp/fresh"
    while IFS=$'\t' read -r _ _ id line; do
      [ -d "$mailbox/.taken/$id" ] || printf '%s\t%s\n' "$id" "$line" >>"$tmp/fresh"
    done <"$tmp/items"
    find "$mailbox/.taken" -mindepth 1 -maxdepth 1 -mtime +30 -exec rm -rf {} + 2>/dev/null || true
    [ -s "$tmp/fresh" ] || continue
    if [ "$kind" = claim ]; then
      printf "Items %s's probe found that name your project, and no map of it lists their keys. If they are your project's, claim them: add their keys to your project's map. Nothing has been answered or approved.\n\n" "$(who "$self")" >"$tmp/body"
      cut -f 2- "$tmp/fresh" >>"$tmp/body"
    else
      printf "Items %s's probe found that are yours: their keys put them in your scope. Nothing has been answered or approved.\n\n" "$(who "$self")" >"$tmp/body"
      cut -f 2- "$tmp/fresh" | sed 's/^\[key [^]]*\] //' >>"$tmp/body"
    fi
    bid=$(cut -f 1 "$tmp/fresh" | git hash-object --stdin)
    stamp=$(message_stamp) && stamp=${stamp%% *} || stamp=""
    fresh=$(wc -l <"$tmp/fresh" | tr -d ' ')
    if ! jq -nc --arg id "$bid" --arg from "$(who "$self")" --arg scope "$scope" --arg root "$r" --rawfile body "$tmp/body" \
      --arg kind "$kind" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      {id: $id, from: $from, fromScope: (if $scope == "" then null else $scope end), fromRoot: $root, text: ($body | rtrimstr("\n")),
       sentAt: $at, probe: $kind}' >"$tmp/message" ||
      ! case $stamp in [0-9]*) true ;; *) false ;; esac ||
      ! mailbox_put "$troot" "$tscope" "$stamp" "$bid" "$(cat "$tmp/message")" >/dev/null; then
      why="its mailbox could not be written"
      while IFS=$'\t' read -r _ line; do not_routed "$(who "$claim")" "$why" "$line" >>"$tmp/kept"; done <"$tmp/fresh"
      unrouted=$((unrouted + fresh)) last_why="$(who "$claim"): $why"
      continue
    fi
    # Released while this ran, its role may never read the mailbox again: the items come here as well.
    if [ "$(jq -r '[.root, (.scope // "")] | @tsv' "$claim" 2>/dev/null)" != "$(printf '%s\t%s' "$troot" "$tscope")" ]; then
      why="its claim was released while this ran"
      while IFS=$'\t' read -r _ line; do not_routed "$(who "$claim")" "$why" "$line" >>"$tmp/kept"; done <"$tmp/fresh"
      unrouted=$((unrouted + fresh)) last_why="$(who "$claim"): $why"
      continue
    fi
    while IFS=$'\t' read -r id _; do
      if ! mkdir -p "$mailbox/.taken/$id" 2>/dev/null; then
        unmarked=$((unmarked + 1))
        echo "could not mark item $id taken in $mailbox: a later run may send it again" >&2
      fi
    done <"$tmp/fresh"
  done <<EOF
$(cut -f 1,2 "$tmp/forward" | awk '!seen[$0]++')
EOF
  if [ -n "$heading" ] && [ -s "$tmp/kept" ]; then printf '%s\n' "$heading"; fi
  cat "$tmp/kept"
  rm -rf "$tmp"
  if [ "$unmarked" -gt 0 ] && [ "$unrouted" = 0 ]; then
    last_why="$unmarked item(s) sent but not marked taken; a later run may send them again"
  fi
  if [ "$unrouted" -gt 0 ] || [ "$unmarked" -gt 0 ]; then echo "not routed $unrouted: $last_why" >&2; fi
  return 0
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
