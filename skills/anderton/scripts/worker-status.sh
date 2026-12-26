#!/usr/bin/env bash
# The status line spawn.sh gives a Claude worker: folder, model and context used. It leaves out how much of the user's
# plan is used, which their own line can show: an Anderton that reads it in a worker's pane holds work back to save it.
# Portable to macOS's bash 3.2 and BSD userland.
jq -r '[(.workspace.current_dir // "" | split("/") | last), .model.display_name,
  (.context_window.used_percentage | numbers | "\(floor)% context")] | map(strings | select(. != "")) | join(" | ")' 2>/dev/null
exit 0
