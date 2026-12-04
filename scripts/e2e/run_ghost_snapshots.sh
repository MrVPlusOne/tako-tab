#!/usr/bin/env bash
# Pictures of Cotabby Dev's ghost in a real app, for reviewing how it looks.
#
# Builds the "Cotabby E2E" app (it holds the Accessibility grant), restarts Cotabby Dev with its ghost
# trace and ghost pictures on, and lets the E2E app type each phrase into the target app's focused
# field with real keystrokes. For each phrase Cotabby captures the settled ghost
# (`GhostSnapshotRecorder`), then once more after one Tab. Pictures land in GHOST_SNAPSHOT_OUT as
# <label>-<phrase>-<a|b>.png with a JSON summary each. The field is cleared before each
# phrase and at the end (Command-A, Delete); Return is never pressed.
#
# It takes the keyboard focus while it types (about ten seconds a phrase): do not type or click
# meanwhile (a click in another app stops it). Typing history recording is off for the run (a
# launch argument, nothing saved). Cotabby Dev is restarted afterwards as it was before.
#
# Usage: COTABBY_SIGNING_IDENTITY='Apple Development: …' GHOST_SNAPSHOT_TARGET=com.apple.TextEdit \
#          GHOST_SNAPSHOT_PHRASES=$'Thank you for your\nI will send the' scripts/e2e/run_ghost_snapshots.sh
#   GHOST_SNAPSHOT_LABEL=<name>        file name prefix (default: the target's last name component)
#   GHOST_SNAPSHOT_FIELD_HINT=<text>   placeholder text of the field to focus if focus is elsewhere
#   GHOST_SNAPSHOT_CLOSE_TITLE=<text>  close the front window at the end when its title has this text
#   GHOST_SNAPSHOT_OUT=<dir>           default ~/tmp/cotabby-ghost-snapshots
#   COTABBY_APP=<path>                 the Cotabby Dev.app to picture (default: the running one)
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
    pid=$(pgrep -x 'Cotabby Dev' | head -1) || return 1
    ps -o comm= -p "$pid" | sed 's#\(\.app\)/Contents/MacOS/.*#\1#'
}
previous_app=$(running_app || true)
app=${COTABBY_APP:-$previous_app}
[[ -d "$app" ]] || { echo "Cotabby Dev is not running; set COTABBY_APP to its .app" >&2; exit 2; }

# The same test app as run_ghost_e2e.sh, so it keeps that app's Accessibility grant.
e2e_app="$root/build/ghost-e2e/Cotabby E2E.app"
mkdir -p "$e2e_app/Contents/MacOS" "$out"
swiftc -O -parse-as-library "$root/scripts/e2e/GhostE2E.swift" "$root/scripts/e2e/GhostSnapshots.swift" \
    "$root/CotabbyTests/Evals/GhostTypingScenario.swift" -o "$e2e_app/Contents/MacOS/CotabbyE2E"
cat > "$e2e_app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$e2e_bundle_id</string>
  <key>CFBundleName</key><string>Cotabby E2E</string>
  <key>CFBundleExecutable</key><string>CotabbyE2E</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign "$identity" "$e2e_app"

restart() {
    pkill -x 'Cotabby Dev' || true
    while pgrep -x 'Cotabby Dev' >/dev/null; do sleep 0.2; done
    open "$@"
}

trace="$out/ghost-trace.jsonl"
: > "$trace"
restart --env COTABBY_GHOST_TRACE="$trace" --env COTABBY_GHOST_SNAPSHOT_DIR="$out" "$app" \
    --args -cotabbyTypingHistoryRecordingEnabled NO
trap 'restart "${previous_app:-$app}"' EXIT
sleep 4

open -W -n --env GHOST_E2E_TRACE="$trace" --env GHOST_SNAPSHOT_DIR="$out" --env GHOST_SNAPSHOT_TARGET="$target" \
    --env GHOST_SNAPSHOT_PHRASES="$phrases" --env GHOST_SNAPSHOT_LABEL="$label" \
    ${GHOST_SNAPSHOT_FIELD_HINT:+--env GHOST_SNAPSHOT_FIELD_HINT="$GHOST_SNAPSHOT_FIELD_HINT"} \
    ${GHOST_SNAPSHOT_CLOSE_TITLE:+--env GHOST_SNAPSHOT_CLOSE_TITLE="$GHOST_SNAPSHOT_CLOSE_TITLE"} "$e2e_app"

cat "$out/$label-run.txt"
ls "$out" | grep "^$label-.*\.png$" | wc -l | xargs echo "pictures:"
