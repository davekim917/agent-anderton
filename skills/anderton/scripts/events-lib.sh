# shellcheck shell=bash
# An append-only event log that any number of processes write and read with no lock. session-lib.sh sources this file.
# Each event is one JSON object on one line: {"type", "id", "at"} and the caller's fields. event_append writes the whole
# line, with a newline before and after it, in a single write(2) on a descriptor opened O_APPEND (python's os.write,
# since a shell's printf goes through stdio buffering it does not control), so concurrent appends never interleave, and
# a line an earlier writer left cut short never runs into the next event. A line is capped well under PIPE_BUF (512
# bytes on macOS). Free text of any length goes into the log's blob store (event_blob_put), written once under its
# hash, and an event carries the hash. Nothing in a log is rewritten: every reader derives what it needs from the
# whole log at read time (event_query), streaming it line by line.

event_max_bytes=400

# event_append <log> <type> [<fields: a JSON object>]: appends one event and prints its id. The type is lower-case
# words joined by hyphens; the fields may not set type, id or at. Fails, writing nothing, on anything else and on a line
# over event_max_bytes.
event_append() {
  local log=$1 type=$2 fields=${3:-'{}'} id line size
  case $type in '' | -* | *- | *[!a-z0-9-]*) echo "event_append: '$type' is not an event type" >&2; return 2 ;; esac
  id=$(event_new_id) || return 1
  line=$(jq -cne --arg type "$type" --arg id "$id" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson f "$fields" '
    if ($f | type) != "object" then error("the fields are not a JSON object")
    elif ($f | has("type") or has("id") or has("at")) then error("the fields may not set type, id or at")
    else {type: $type, id: $id, at: $at} + $f end' 2>&1) || { echo "event_append: $line" >&2; return 2; }
  size=$(printf '\n%s\n' "$line" | wc -c | tr -d ' ')
  if [ "$size" -gt "$event_max_bytes" ]; then
    echo "event_append: a $type event of $size bytes is over $event_max_bytes; keep free text in event_blob_put" >&2
    return 2
  fi
  mkdir -p "$(dirname "$log")" || return 1
  printf '%s' "$line" | python3 -c 'import os, sys
data = b"\n" + sys.stdin.buffer.read() + b"\n"
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
sys.exit(0 if os.write(fd, data) == len(data) else 1)' "$log" || return 1
  printf '%s\n' "$id"
}

event_new_id() { # 16 random hex digits
  local id
  id=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n') || return 1
  [ "${#id}" -eq 16 ] || return 1
  printf '%s\n' "$id"
}

# event_query <log> <jq program> [jq options...]: runs the program with -n and -c over the log's events, which it reads
# as `events`, oldest first: reduce events as $e (...; ...) folds them into a state. The jq options given after the
# program reach jq ahead of it; a side input goes in by --slurpfile or --rawfile, never as an argument that grows with
# the log. A line that is not a JSON object with a type is skipped. A log not there yet has no events; one that cannot be read fails.
event_query() {
  local log=$1 program=$2
  shift 2
  if [ ! -e "$log" ]; then
    jq -cn "$@" "def events: empty; $program"
    return
  fi
  jq -cnR "$@" "def events: inputs | fromjson? | objects | select((.type | type) == \"string\"); $program" < "$log"
}

# The log's blob store: a directory beside it, one file per text, named by the text's hash.
event_blobs() { printf '%s.blobs\n' "${1%.jsonl}"; }

# event_blob_put <log> <text>: stores the text in the log's blob store unless it is there already, and prints its hash.
# Two writers of one text write the same bytes, and each lands whole by a rename.
event_blob_put() {
  local dir hash tmp
  dir=$(event_blobs "$1")
  hash=$(printf '%s' "$2" | sha256_stdin | cut -c1-32) || return 1
  [ "${#hash}" -eq 32 ] || return 1
  [ -f "$dir/$hash" ] || {
    mkdir -p "$dir" && tmp=$(mktemp "$dir/.put.XXXXXX") || return 1
    if ! { printf '%s' "$2" > "$tmp" && mv -f "$tmp" "$dir/$hash"; }; then
      rm -f "$tmp"
      return 1
    fi
  }
  printf '%s\n' "$hash"
}

# event_blob_get <log> <hash>: the text stored under that hash, byte for byte; fails when there is none.
event_blob_get() {
  case $2 in '' | *[!0-9a-f]*) return 1 ;; esac
  cat "$(event_blobs "$1")/$2" 2>/dev/null
}
