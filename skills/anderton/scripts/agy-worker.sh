#!/usr/bin/env bash
# Reports an agy worker's ended turns, and its exit, to the watch of the Anderton that answers for it (worker.sh sweep).
# A turn's last message comes from the conversation agy logs for the session herdr shows in the worker's pane, or else
# from the pane's screen. Its bookmark advances only once the watch has delivered what was printed.
# usage: agy-worker.sh sweep <record>
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

if [ "$#" -ne 2 ] || [ "$1" != sweep ]; then echo "usage: agy-worker.sh sweep <record>" >&2; exit 2; fi
record=$2
# An agy waiting on its own background task ends its turn and starts another when the task finishes. A turn that ended
# that way with no report is told only once it has waited this many seconds.
task_wait=${ANDERTON_AGY_TASK_WAIT:-1800}
case $task_wait in '' | *[!0-9]*) task_wait=1800 ;; esac
# spawn.sh records the pane before it starts agy there and gives it the brief, which take at most this long.
launch_seconds=180

name=$(jq -r '.name // empty' "$record")
case $name in '' | -* | *[!a-z0-9-]*) echo "Invalid worker name in $record" >&2; exit 1 ;; esac

# The conversation agy session $1 logs: whether its last entry ends a turn, how many background tasks it has running,
# and each turn's final message with a key of its own. Fails when there is none to read.
conversation() {
  local log
  case $1 in '' | *[!A-Za-z0-9-]*) return 1 ;; esac
  log="$HOME/.gemini/antigravity-cli/brain/$1/.system_generated/logs/transcript_full.jsonl"
  [ -r "$log" ] || return 1
  jq -cnR '
    def seconds: sub("[.][0-9]+Z$"; "Z") | fromdateiso8601? // 0;
    reduce (inputs | fromjson? | objects) as $e ({ended: false, tasks: {}, ends: []};
      ($e.content // "" | tostring) as $text
      | if $e.type == "CHECKPOINT" then .
        else .ended = false
          | if $e.status == "RUNNING" then reduce ($text | scan("background task with task id: (\\S+)")[0]) as $t (.; .tasks[$t] = true)
            elif $e.type == "SYSTEM_MESSAGE" and ($text | test("background tasks have been stopped")) then .tasks = {}
            elif $e.type == "SYSTEM_MESSAGE" then
              reduce ($text | scan("Task id \"([^\"]+)\" (?:finished|was canceled)")[0]) as $t (.; del(.tasks[$t]))
            elif $e.type == "PLANNER_RESPONSE" and $e.status == "DONE" and ($e.tool_calls // [] | length) == 0 and ($text | test("\\S")) then
              .ended = true
              | .ends += [{key: "\($e.step_index)@\($e.created_at)", at: ($e.created_at // "" | seconds), text: ($text | gsub("^\\s+|\\s+$"; ""))}]
            else . end
        end)
    | .tasks |= length' "$log" 2>/dev/null
}

# The host's milestone event for the turn with key $1, of kind $2 and text $3, once: a run whose output the watch could
# not deliver is run again.
milestone_once() {
  local sent="${record%.json}.agy-milestones"
  [ -n "${ANDERTON_EVENT_COMMAND:-}" ] || return 0
  case $2 in RESULT | QUESTION | BLOCKED) ;; *) return 0 ;; esac
  if grep -qxF "$id $1" "$sent" 2>/dev/null; then return 0; fi
  { tail -n 50 "$sent" 2>/dev/null || true; printf '%s %s\n' "$id" "$1"; } > "$sent.tmp" && mv -f "$sent.tmp" "$sent"
  emit_milestone "$(printf '%s' "$3" | milestone_json "$record" "$2")"
}

screen() {
  HERDR_SOCKET_PATH=$(jq -r '.socket // empty' "$record") herdr agent read "$pane" --source recent --lines 40 2>/dev/null |
    grep '[^[:space:]]' | tail -n 20 | cut -c 1-300
}

# The kind that the last line of screen $1 to open with one does.
screen_kind() {
  local line kind found=""
  while IFS= read -r line; do
    case $line in *RESULT:* | *QUESTION:* | *BLOCKED:* | *ANSWER:*) ;; *) continue ;; esac
    if kind=$(printf '%s' "$line" | "$anderton_scripts/claude-worker.py" report-kind 2>/dev/null); then found=$kind; fi
  done <<EOF
$1
EOF
  printf '%s' "$found"
}

pane=$(jq -r '.pane // empty' "$record")
started=$(jq -r '.startedAt // empty' "$record")
# A worker of an earlier record with this name is another one.
id="$pane $started"
bookmark="agy-$name.json"
# A watch's bookmarks are its role's own, and another role can come to answer for the worker: the latest of them counts.
kept="${record%.json}.agy-told"
saved=$({ cat "$kept" "$ANDERTON_PROBE_STATE/$bookmark" "$holders"/*.codex-probe/bookmarks/"$bookmark" 2>/dev/null || true; } |
  jq -cs --arg id "$id" 'map(select(.id == $id)) | max_by(.n) // empty' 2>/dev/null) || saved=""
IFS=$'\x1f' read -r told seq worked up seen left screened n <<EOF
$(printf '%s' "$saved" | jq -rn '(try input catch {}) | [.told, .seq, .worked, .up, .seen, .left, .screened, .n // 0] | map(. // "" | tostring) | join("\u001f")')
EOF
state_json() { # state_json <n>
  jq -nc --arg id "$id" --arg told "$told" --arg seq "$seq" --arg worked "$worked" --arg up "$up" --arg seen "$seen" --arg left "$left" \
    --arg screened "$screened" --argjson n "$1" \
    '{id: $id, told: $told, seq: $seq, worked: $worked, up: $up, seen: $seen, left: $left, screened: $screened, n: $n}'
}
save() {
  [ "$(state_json "$n")" = "$saved" ] || state_json "$((n + 1))" > "$ANDERTON_PROBE_STAGE/$bookmark"
}

agy_check "$record"
age=$(jq -r '(.startedAt // "" | fromdateiso8601? // 0) as $at | now - $at | floor' "$record")
gone=""
case $agy_state:$agy_left in
  *:exited | *:replaced) gone=1 ;;
  running:* | *:moved) up=1 ;;
  *) exit 0 ;;
esac
session=$(jq -r '.agyInstance // empty' "$record")
if [ -z "$session" ] && [ -z "$gone" ]; then session=$agy_session; fi
log=$(conversation "$session") || log=""
if [ -z "$saved" ]; then
  # spawn.sh starts a worker's bookmark at the beginning of its conversation, "-". One started before it did starts at
  # its newest turn, kept at once: were that not delivered, the next look would start at a later one.
  if [ -n "$log" ]; then told=$(printf '%s' "$log" | jq -r '.ends[-2].key // "-"'); fi
  state_json 0 > "$kept.tmp" && mv -f "$kept.tmp" "$kept"
fi

if [ -n "$gone" ]; then
  [ "$left" != "$agy_left" ] || exit 0
  # Its pane stands empty while spawn.sh starts agy in it, and one answer from herdr is not yet an exit.
  [ -n "$up" ] || [ "$age" -ge "$launch_seconds" ] || exit 0
  if [ "$seen" != "$agy_left" ]; then
    seen=$agy_left
    save
    exit 0
  fi
  left=$agy_left
else
  left=""
  case $agy_status in
    idle | done) ;;
    *)
      case $agy_status in working | blocked) worked=1 ;; esac
      seen=""
      save
      exit 0
      ;;
  esac
fi

was_seen=$seen
seen="" ended="" tasks=0 told_turn=""
if [ -n "$log" ]; then
  IFS=$'\x1f' read -r ended tasks <<EOF
$(printf '%s' "$log" | jq -r '[if .ended then "1" else "" end, (.tasks | tostring)] | join("\u001f")')
EOF
fi
label="$name (agy ${session:-in herdr pane $pane})"
# Every final message since the last one told that opens with a kind, and the turn just ended whatever it says. One agy
# wrote before its screen was told was on that screen, however late its log shows it.
while IFS= read -r end; do
  [ -n "$end" ] || continue
  key=$(printf '%s' "$end" | jq -r .key)
  text=$(printf '%s' "$end" | jq -r .text)
  kind=$(printf '%s' "$text" | "$anderton_scripts/claude-worker.py" report-kind 2>/dev/null) || kind=""
  last=$(printf '%s' "$end" | jq -r .last)
  if [ -n "$kind" ]; then milestone_once "$key" "$kind" "$text"; fi
  if [ -n "$screened" ] && [ "$(printf '%s' "$end" | jq -r .at)" -lt "$screened" ]; then
    told=$key
    continue
  fi
  if [ -n "$kind" ]; then
    printf '%s report:\n' "$label"
  elif [ "$last" != true ] || [ -z "$ended" ]; then
    told=$key
    continue
  elif [ -z "$gone" ] && [ "$tasks" -gt 0 ] && [ "$(( $(date +%s) - $(printf '%s' "$end" | jq -r .at) ))" -lt "$task_wait" ]; then
    break
  elif [ -z "$gone" ] && [ "$tasks" -gt 0 ]; then
    printf '%s ended its turn and still waits on a background task:\n' "$label"
  else
    printf '%s ended its turn:\n' "$label"
  fi
  printf '%s' "$end" | jq -r '.text[:2000]'
  told=$key told_turn=$ended
done <<EOF
$([ -z "$log" ] || printf '%s' "$log" | jq -c --arg told "$told" '.ends as $ends
  | ([$ends[].key] | index($told)) as $at
  | (if $told == "-" then $ends elif $at == null then $ends[-1:] else $ends[$at + 1:] end) as $new
  | range($new | length) as $i | $new[$i] + {last: ($i + 1 == ($new | length))}')
EOF

if [ -z "$gone" ] && [ -z "$ended" ]; then
  # Idle with no final message to read: no conversation, or a turn that stopped without one. The turn is told by the
  # number herdr gives each one that ends, or without it by the worker having been seen working.
  if { [ -n "$agy_seq" ] && [ "$agy_seq" != "$seq" ]; } || { [ -z "$agy_seq" ] && [ -n "$worked" ]; }; then
    if [ -n "$worked" ] || [ "$age" -ge "$launch_seconds" ]; then
      # herdr can show it idle just before agy logs its message, so it waits for the next sweep.
      if [ "$was_seen" = "screen $agy_seq" ]; then
        if [ -n "$log" ]; then why="with no final message"; else why="and its conversation could not be read"; fi
        now=$(date +%s)
        shown=$(screen || true)
        # With nothing read there is nothing to tell yet: the next sweep reads it again.
        if [ -n "$shown" ]; then
          kind=$(screen_kind "$shown")
          printf '%s ended its turn %s%s. Its screen:\n%s\n' "$label" "${kind:+($kind) }" "$why" "$shown"
          told_turn=1 screened=$now
          [ -n "$log" ] || told=""
        fi
      fi
      if [ -z "$told_turn" ]; then seen="screen $agy_seq"; fi
    fi
  fi
fi
if [ -n "$told_turn" ]; then seq=$agy_seq worked=""; fi
if [ -n "$gone" ]; then printf '%s stopped: %s\n' "$label" "$agy_why"; fi
save
