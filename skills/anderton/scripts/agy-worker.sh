#!/usr/bin/env bash
# Tells the watch of an agy worker's Anderton that the worker ended a turn or exited (worker.sh sweep), as a pointer to
# worker.sh output and never what it said. Its bookmark advances only once the watch has delivered that.
# usage: agy-worker.sh sweep <record> | last <record>   last prints the newest turn's final message from agy's own log.
# Portable to macOS's bash 3.2 and BSD userland.
set -euo pipefail
# shellcheck source=SCRIPTDIR/session-lib.sh
. "$(dirname "$0")/session-lib.sh"

case "$#:${1:-}" in 2:sweep | 2:last) ;; *) echo "usage: agy-worker.sh sweep|last <record>" >&2; exit 2 ;; esac
record=$2
name=$(jq -r '.name // empty' "$record")
case $name in '' | -* | *[!a-z0-9-]*) echo "Invalid worker name in $record" >&2; exit 1 ;; esac
# How long a worker must stay idle before its turn counts as ended where the log cannot say so.
idle_wait=${ANDERTON_AGY_IDLE_WAIT:-120}
# spawn.sh records the pane before it starts agy there and gives it the brief, which take at most this long.
launch_seconds=180

# The newest ended turn in the conversation agy logs for the recorded session: {id, text, busy}, busy while a background
# task the worker started since its last direction runs. agy ends its turn then, and starts another when the task does.
# A task that never ends stops counting half an hour after it started. Fails with no log to read.
newest_turn() {
  local session log
  session=$(jq -r '.agyInstance // empty' "$record")
  case $session in '' | *[!A-Za-z0-9-]*) return 1 ;; esac
  log="$HOME/.gemini/antigravity-cli/brain/$session/.system_generated/logs/transcript_full.jsonl"
  [ -r "$log" ] || return 1
  jq -cnR 'reduce (inputs | fromjson? | objects) as $e ({id: "", tasks: {}};
      ($e.content // "" | tostring) as $text
      | .at = ($e.created_at // "" | sub("[.][0-9]+Z$"; "Z") | fromdateiso8601? // 0)
      | if $e.type == "USER_INPUT" or ($e.type == "SYSTEM_MESSAGE" and ($text | test("background tasks have been stopped"))) then .tasks = {}
        elif $e.status == "RUNNING" then reduce ($text | scan("background task with task id: (\\S+)")[0]) as $t (.; .tasks[$t] = .at)
        elif $e.type == "SYSTEM_MESSAGE" then reduce ($text | scan("Task id \"([^\"]+)\" (?:finished|was canceled)")[0]) as $t (.; del(.tasks[$t]))
        elif $e.type == "PLANNER_RESPONSE" and $e.status == "DONE" and ($e.tool_calls // [] | length) == 0 and ($text | test("\\S"))
        then .id = "\($e.step_index)@\($e.created_at)" | .text = $text
        else . end)
    | {id, text, busy: any(.tasks[]; now - . < 1800)}' "$log" 2>/dev/null
}

if [ "$1" = last ]; then
  newest_turn | jq -er .text
  exit
fi

agy_check "$record"
gone=""
case $agy_state:$agy_left in
  *:exited | *:replaced) gone=1 ;;
  running:* | *:moved) ;;
  *) exit 0 ;;
esac
# The first session seen for the process spawn.sh launched is the worker's from then on.
if [ "$agy_state" = running ] && [ -n "$agy_session" ] && jq -e '.agyInstance == null and .agyLaunchPid != null' "$record" >/dev/null; then
  (
    lock_worker "$record" 2>/dev/null || exit 0
    updated=$(mktemp "$record.XXXXXX")
    if jq -c --arg s "$agy_session" '.agyInstance = (.agyInstance // $s)' "$record" > "$updated" 2>/dev/null; then
      mv -f "$updated" "$record"
    else
      rm -f "$updated"
    fi
  )
fi

# A worker of an earlier record with this name is another one.
id=$(jq -r '"\(.pane) \(.startedAt)"' "$record")
bookmark="agy-$name.json"
saved=$(jq -c --arg id "$id" 'select(.id == $id)' "$ANDERTON_PROBE_STATE/$bookmark" 2>/dev/null) || saved=""
# The turn last told, by its log entry and by herdr's number for it; whether it was seen working since, or running at
# all; since when it has been idle with no end of turn to show for it; how it left; and the report kind (RESULT,
# QUESTION, BLOCKED, ANSWER, or empty) of the ended turn so watch.sh can classify milestone vs routine turn-ends.
IFS=$'\x1f' read -r told seq worked up seen left kind <<EOF
$(jq -rn --argjson s "${saved:-null}" '$s // {} | [.told, .seq, .worked, .up, .seen, .left, .kind] | map(. // "") | join("\u001f")')
EOF
save() {
  local now
  now=$(jq -nc --arg id "$id" --arg told "$told" --arg seq "$seq" --arg worked "$worked" --arg up "$up" --arg seen "$seen" --arg left "$left" --arg kind "$kind" \
    '{id: $id, told: $told, seq: $seq, worked: $worked, up: $up, seen: $seen, left: $left, kind: $kind}')
  [ "$now" = "$saved" ] || printf '%s\n' "$now" > "$ANDERTON_PROBE_STAGE/$bookmark"
}
launching=$(jq -r --argjson s "$launch_seconds" '(.startedAt // "" | fromdateiso8601? // 0) as $at | if .agyLaunchPid == null and now - $at < $s then 1 else empty end' "$record")

if [ -n "$gone" ]; then
  [ -z "$left" ] || exit 0
  # Its pane stands empty while spawn.sh starts agy in it.
  [ -n "$up" ] || [ -z "$launching" ] || exit 0
  left=$agy_left
  echo "agy worker $name exited: $agy_why Read the last it said with worker.sh output $name."
  save
  exit 0
fi

left="" up=1 was=$seen
# Whatever it did before this role's first look is yet to be told.
[ -n "$saved" ] || worked=1
case $agy_status in
  idle | done) ;;
  working | blocked) worked=1 seen="" kind=""; save; exit 0 ;;
  *) exit 0 ;;
esac
newest=none busy="" log=""
if log=$(newest_turn); then
  IFS=$'\x1f' read -r newest busy <<EOF
$(printf '%s' "$log" | jq -r '[.id, if .busy then "1" else "" end] | join("\u001f")')
EOF
fi
if [ -n "$busy" ]; then seen=""; save; exit 0; fi
# The log is back, and the turn told without it is its newest.
if [ "$told" = none ] && [ -z "$worked" ] && [ "$agy_seq" = "$seq" ]; then told=$newest; fi
ended=""
if [ "$newest" != none ] && [ -n "$newest" ] && [ "$newest" != "$told" ]; then
  ended=1
elif [ -n "$worked" ] || [ "$agy_seq" != "$seq" ]; then
  # No log, or a turn it shows no end of: it has ended once the worker has stayed idle.
  if [ "${seen%% *}" != "idle:$agy_seq" ]; then seen="idle:$agy_seq $(date +%s)"; fi
  if [ "$(( $(date +%s) - ${seen##* } ))" -ge "$idle_wait" ] && [ "$was" = "$seen" ]; then ended=1; fi
fi
if [ -n "$ended" ]; then
  kind=""
  if [ "$newest" != none ] && [ -n "$log" ]; then
    kind=$(printf '%s' "$log" | jq -r '.text // empty' | "$anderton_scripts/claude-worker.py" report-kind 2>/dev/null) || kind=""
  fi
  told=$newest seq=$agy_seq worked="" seen=""
  echo "agy worker $name ended a turn; read it with worker.sh output $name."
fi
save
