#!/usr/bin/env bash
# End-to-end check of what Tako Tab's ghost shows while someone types.
#
# Builds the small "Cotabby E2E" test app (GhostE2E.swift with the shared scenario in
# CotabbyTests/Evals/GhostTypingScenario.swift), restarts the installed Tako Tab with
# its ghost trace on, and lets the test app type a scenario into its own window with real keystrokes
# and the real model, then prints what it saw and whether it passed. Tako Tab is restarted once
# more afterwards without the trace.
#
# It takes the keyboard focus for about two minutes: do not type or click meanwhile (a click in
# another window stops it). The first run asks for the Accessibility permission for "Cotabby E2E";
# grant it in System Settings and run again.
#
# Usage: COTABBY_SIGNING_IDENTITY='Apple Development: …' scripts/e2e/run_ghost_e2e.sh
#   GHOST_E2E_PHRASES=2    run only the first phrases (a quick check)
#   GHOST_E2E_SCRIPTS=chinese  which scenarios to type, in order (default: "english chinese mixed";
#                          the Chinese and mixed ones type through a simulated input method, English
#                          words in the mixed one committed with Return)
#   GHOST_E2E_DEBUG=1      launch Tako Tab with -cotabby-debug (full JSONL logs and LLM I/O)
#   COTABBY_APP=<path>     the Tako Tab.app to test (default: the running one)
#   GHOST_E2E_OUT=<dir>    where the trace and report go (default: ~/tmp/cotabby-e2e)
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
out=${GHOST_E2E_OUT:-$HOME/tmp/cotabby-e2e}
identity=${COTABBY_SIGNING_IDENTITY:?Set COTABBY_SIGNING_IDENTITY so the Accessibility grant survives rebuilds}
e2e_bundle_id=com.mrvplusone.cotabby.e2e

running_app() {
    local pid
    pid=$(pgrep -x 'Tako Tab' | head -1) || return 1
    ps -o comm= -p "$pid" | sed 's#\(\.app\)/Contents/MacOS/.*#\1#'
}
app=${COTABBY_APP:-$(running_app || true)}
[[ -d "$app" ]] || { echo "Tako Tab is not running; set COTABBY_APP to its .app" >&2; exit 2; }
dev_bundle_id=$(defaults read "$app/Contents/Info" CFBundleIdentifier)

e2e_app=$("$root/scripts/e2e/build_e2e_app.sh")
mkdir -p "$out"

# Keep the scenario's typing out of the user's typing history (the writing samples).
if ! defaults read "$dev_bundle_id" cotabbyTypingHistoryExcludedApps 2>/dev/null | grep -q "$e2e_bundle_id"; then
    defaults write "$dev_bundle_id" cotabbyTypingHistoryExcludedApps -array-add "$e2e_bundle_id"
fi

restart_cotabby() {
    pkill -x 'Tako Tab' || true
    while pgrep -x 'Tako Tab' >/dev/null; do sleep 0.2; done
    # Launch Services can refuse a relaunch that follows a quit too closely (-600); retry once.
    open "$@" || { sleep 1; open "$@"; }
}

trace="$out/ghost-trace.jsonl"
launch_args=()
[[ "${GHOST_E2E_DEBUG:-}" == 1 ]] && launch_args=(--args -cotabby-debug)
: > "$trace"
trap 'restart_cotabby "$app"' EXIT

status=0
for script in ${GHOST_E2E_SCRIPTS:-english chinese mixed}; do
    # The scenarios typed through an input method run with Tako Tab told a composing input source is
    # selected: the test window accepts Roman sources only, so the real one cannot be.
    composing_env=()
    [[ "$script" != english ]] && composing_env=(--env COTABBY_ASSUME_COMPOSING_INPUT_SOURCE=1)
    restart_cotabby --env COTABBY_GHOST_TRACE="$trace" ${composing_env[@]+"${composing_env[@]}"} "$app" \
        ${launch_args[@]+"${launch_args[@]}"}
    sleep 3
    report="$out/report-$script.json"
    rm -f "$report"
    echo "== $script"
    open -W -n --env GHOST_E2E_TRACE="$trace" --env GHOST_E2E_REPORT="$report" --env GHOST_E2E_SCRIPT="$script" \
        ${GHOST_E2E_PHRASES:+--env GHOST_E2E_PHRASES="$GHOST_E2E_PHRASES"} "$e2e_app"
    [[ -f "$report" ]] || { echo "The test app wrote no report" >&2; exit 1; }
    cat "$report.txt"; echo
    grep -q '"passed" : true' "$report" || status=1
done
exit $status
