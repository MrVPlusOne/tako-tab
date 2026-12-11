#!/usr/bin/env bash
# Pictures of Tako Tab's ghost in a real app, for reviewing how it looks.
#
# Builds the "Cotabby E2E" app (it holds the Accessibility grant), restarts Tako Tab with its ghost
# trace and ghost pictures on, and lets the E2E app type each phrase into the target app's focused
# field with real keystrokes. For each phrase Cotabby captures the settled ghost
# (`GhostSnapshotRecorder`), then once more after one Tab. Pictures land in GHOST_SNAPSHOT_OUT as
# <label>-<phrase>-<a|b>.png with a JSON summary each. The field is cleared before each
# phrase and at the end (Command-A, Delete; Backspace only with GHOST_SNAPSHOT_EMPTY_FIELD=1);
# Return is never pressed unless GHOST_SNAPSHOT_SYSTEM_KEYS names it.
#
# It takes the keyboard focus while it types (about ten seconds a phrase): do not type or click
# meanwhile (a click in another app stops it). Typing history recording is off for the run (a
# launch argument, nothing saved). Tako Tab is restarted afterwards as it was before.
#
# Usage: COTABBY_SIGNING_IDENTITY='Apple Development: …' GHOST_SNAPSHOT_TARGET=com.apple.TextEdit \
#          GHOST_SNAPSHOT_PHRASES=$'Thank you for your\nI will send the' scripts/e2e/run_ghost_snapshots.sh
#   GHOST_SNAPSHOT_LABEL=<name>        file name prefix (default: the target's last name component)
#   GHOST_SNAPSHOT_FIELD_HINT=<text>   placeholder text of the field to focus if focus is elsewhere
#   GHOST_SNAPSHOT_CLOSE_TITLE=<text>  close the front window at the end when its title has this text
#   GHOST_SNAPSHOT_TRAILING=<text>     typed first and left after the caret, so each phrase is typed
#                                      mid-line and Cotabby shows its card (the popover) instead
#   GHOST_SNAPSHOT_SYSTEM_KEYS=<keys>  shortcuts pressed once each ghost settles, comma-separated
#                                      (`ctrl-cmd-shift-3` puts the screen on the clipboard); the run
#                                      log says what the ghost did meanwhile
#   GHOST_SNAPSHOT_EMPTY_FIELD=1       the focused field must start empty and is cleared with Backspace
#                                      only (a comment box inside a shared document)
#   GHOST_SNAPSHOT_OUT=<dir>           default ~/tmp/cotabby-ghost-snapshots
#   GHOST_SNAPSHOT_DEBUG=1             launch with -cotabby-debug, so ~/Library/Logs/Tako Tab/cotabby.jsonl
#                                      records each ghost's font, size and caret (overlay-present)
#   COTABBY_APP=<path>                 the Tako Tab.app to picture (default: the running one)
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
out=${GHOST_SNAPSHOT_OUT:-$HOME/tmp/cotabby-ghost-snapshots}
identity=${COTABBY_SIGNING_IDENTITY:?Set COTABBY_SIGNING_IDENTITY so the Accessibility grant survives rebuilds}
target=${GHOST_SNAPSHOT_TARGET:?Set GHOST_SNAPSHOT_TARGET to the bundle identifier of the app to type into}
phrases=${GHOST_SNAPSHOT_PHRASES:?Set GHOST_SNAPSHOT_PHRASES to newline-separated phrases}
label=${GHOST_SNAPSHOT_LABEL:-${target##*.}}
e2e_bundle_id=com.mrvplusone.cotabby.e2e

running_app() {
    local pid
    pid=$(pgrep -x 'Tako Tab' | head -1) || return 1
    ps -o comm= -p "$pid" | sed 's#\(\.app\)/Contents/MacOS/.*#\1#'
}
previous_app=$(running_app || true)
app=${COTABBY_APP:-$previous_app}
[[ -d "$app" ]] || { echo "Tako Tab is not running; set COTABBY_APP to its .app" >&2; exit 2; }

e2e_app=$("$root/scripts/e2e/build_e2e_app.sh")
mkdir -p "$out"

restart() {
    pkill -x 'Tako Tab' || true
    while pgrep -x 'Tako Tab' >/dev/null; do sleep 0.2; done
    # Launch Services can refuse a relaunch that follows a quit too closely (-600); retry once.
    open "$@" || { sleep 1; open "$@"; }
}

trace="$out/ghost-trace.jsonl"
: > "$trace"
debug_args=()
[[ "${GHOST_SNAPSHOT_DEBUG:-}" == 1 ]] && debug_args=(-cotabby-debug)
restart --env COTABBY_GHOST_TRACE="$trace" --env COTABBY_GHOST_SNAPSHOT_DIR="$out" "$app" \
    --args -cotabbyTypingHistoryRecordingEnabled NO ${debug_args[@]+"${debug_args[@]}"}
trap 'restart "${previous_app:-$app}"' EXIT
sleep 4

open -W -n --env GHOST_E2E_TRACE="$trace" --env GHOST_SNAPSHOT_DIR="$out" --env GHOST_SNAPSHOT_TARGET="$target" \
    --env GHOST_SNAPSHOT_PHRASES="$phrases" --env GHOST_SNAPSHOT_LABEL="$label" \
    ${GHOST_SNAPSHOT_FIELD_HINT:+--env GHOST_SNAPSHOT_FIELD_HINT="$GHOST_SNAPSHOT_FIELD_HINT"} \
    ${GHOST_SNAPSHOT_CLOSE_TITLE:+--env GHOST_SNAPSHOT_CLOSE_TITLE="$GHOST_SNAPSHOT_CLOSE_TITLE"} \
    ${GHOST_SNAPSHOT_TRAILING:+--env GHOST_SNAPSHOT_TRAILING="$GHOST_SNAPSHOT_TRAILING"} \
    ${GHOST_SNAPSHOT_SYSTEM_KEYS:+--env GHOST_SNAPSHOT_SYSTEM_KEYS="$GHOST_SNAPSHOT_SYSTEM_KEYS"} \
    ${GHOST_SNAPSHOT_EMPTY_FIELD:+--env GHOST_SNAPSHOT_EMPTY_FIELD="$GHOST_SNAPSHOT_EMPTY_FIELD"} "$e2e_app"

cat "$out/$label-run.txt"
ls "$out" | grep "^$label-.*\.png$" | wc -l | xargs echo "pictures:"
