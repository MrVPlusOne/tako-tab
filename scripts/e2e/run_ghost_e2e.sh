#!/usr/bin/env bash
# End-to-end check of what Cotabby Dev's ghost shows while someone types.
#
# Builds the small "Cotabby E2E" test app (GhostE2E.swift with the shared scenario in
# CotabbyTests/Evals/GhostTypingScenario.swift), restarts the installed Cotabby Dev with
# its ghost trace on, and lets the test app type a scenario into its own window with real keystrokes
# and the real model, then prints what it saw and whether it passed. Cotabby Dev is restarted once
# more afterwards without the trace.
#
# It takes the keyboard focus for about two minutes: do not type or click meanwhile (a click in
# another window stops it). The first run asks for the Accessibility permission for "Cotabby E2E";
# grant it in System Settings and run again.
#
# Usage: COTABBY_SIGNING_IDENTITY='Apple Development: …' scripts/e2e/run_ghost_e2e.sh
#   GHOST_E2E_PHRASES=2    run only the first phrases (a quick check)
#   GHOST_E2E_SCENARIO=hidden-content
#                          instead check an emoji a web page hides from Accessibility after the
#                          caret (Slack's case): the card there, an inline ghost at the line's end
#   GHOST_E2E_DEBUG=1      launch Cotabby Dev with -cotabby-debug (full JSONL logs and LLM I/O)
#   COTABBY_APP=<path>     the Cotabby Dev.app to test (default: the running one)
#   GHOST_E2E_OUT=<dir>    where the trace and report go (default: ~/tmp/cotabby-e2e)
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
out=${GHOST_E2E_OUT:-$HOME/tmp/cotabby-e2e}
identity=${COTABBY_SIGNING_IDENTITY:?Set COTABBY_SIGNING_IDENTITY so the Accessibility grant survives rebuilds}
e2e_bundle_id=com.mrvplusone.cotabby.e2e

running_app() {
    local pid
    pid=$(pgrep -x 'Cotabby Dev' | head -1) || return 1
    ps -o comm= -p "$pid" | sed 's#\(\.app\)/Contents/MacOS/.*#\1#'
}
app=${COTABBY_APP:-$(running_app || true)}
[[ -d "$app" ]] || { echo "Cotabby Dev is not running; set COTABBY_APP to its .app" >&2; exit 2; }
dev_bundle_id=$(defaults read "$app/Contents/Info" CFBundleIdentifier)

# Build and sign the test app. A stable signature keeps its Accessibility grant across rebuilds.
e2e_app="$root/build/ghost-e2e/Cotabby E2E.app"
mkdir -p "$e2e_app/Contents/MacOS" "$out"
swiftc -O -parse-as-library "$root"/scripts/e2e/*.swift \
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

# Keep the scenario's typing out of the user's typing history (the writing samples).
if ! defaults read "$dev_bundle_id" cotabbyTypingHistoryExcludedApps 2>/dev/null | grep -q "$e2e_bundle_id"; then
    defaults write "$dev_bundle_id" cotabbyTypingHistoryExcludedApps -array-add "$e2e_bundle_id"
fi

restart_cotabby() {
    pkill -x 'Cotabby Dev' || true
    while pgrep -x 'Cotabby Dev' >/dev/null; do sleep 0.2; done
    # Launch Services can refuse a relaunch that follows a quit too closely (-600); retry once.
    open "$@" || { sleep 1; open "$@"; }
}

trace="$out/ghost-trace.jsonl"
report="$out/report.json"
: > "$trace"
rm -f "$report"
launch_args=()
[[ "${GHOST_E2E_DEBUG:-}" == 1 ]] && launch_args=(--args -cotabby-debug)
restart_cotabby --env COTABBY_GHOST_TRACE="$trace" "$app" ${launch_args[@]+"${launch_args[@]}"}
trap 'restart_cotabby "$app"' EXIT
sleep 3

open -W -n --env GHOST_E2E_TRACE="$trace" --env GHOST_E2E_REPORT="$report" \
    ${GHOST_E2E_PHRASES:+--env GHOST_E2E_PHRASES="$GHOST_E2E_PHRASES"} \
    ${GHOST_E2E_SCENARIO:+--env GHOST_E2E_SCENARIO="$GHOST_E2E_SCENARIO"} "$e2e_app"

[[ -f "$report" ]] || { echo "The test app wrote no report" >&2; exit 1; }
cat "$report.txt"; echo
grep -q '"passed" : true' "$report"
