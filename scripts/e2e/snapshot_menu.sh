#!/usr/bin/env bash
# A picture of Cotabby Dev's menu bar menu as it is now, for reviewing its layout.
#
# Builds the "Cotabby E2E" app (it holds the Accessibility grant), which opens the running Cotabby
# Dev's menu through the Accessibility tree, without moving the mouse or typing; this script then
# captures just the menu's window and the app closes the menu again. Takes about two seconds, and
# the menu shows the app the user was last in. Needs an unlocked screen and Screen Recording for
# the shell that runs it.
#
# Usage: COTABBY_SIGNING_IDENTITY='Apple Development: …' scripts/e2e/snapshot_menu.sh <out.png>
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
out=${1:?Give the PNG to write}
pgrep -x 'Cotabby Dev' >/dev/null || { echo "Cotabby Dev is not running" >&2; exit 2; }
e2e_app=$("$root/scripts/e2e/build_e2e_app.sh")

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
open -n --env MENU_SNAPSHOT_WINDOW_FILE="$work/window" --env MENU_SNAPSHOT_DONE_FILE="$work/done" "$e2e_app"
for _ in $(seq 100); do [[ -s "$work/window" ]] && break; sleep 0.1; done
window=$(cat "$work/window" 2>/dev/null || true)
[[ "$window" =~ ^[0-9]+$ ]] || { echo "The menu did not open: ${window:-no answer}" >&2; exit 1; }
screencapture -x -o -l"$window" "$out"
touch "$work/done"
echo "$out"
