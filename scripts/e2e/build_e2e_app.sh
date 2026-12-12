#!/usr/bin/env bash
# Builds and signs the "Cotabby E2E" test app shared by the scripts in this folder, and prints its
# path. One app holds one Accessibility grant, and a stable signature keeps it across rebuilds, so
# every driver (typing test, ghost pictures, menu picture) lives in this one app.
#
# Usage: app=$(COTABBY_SIGNING_IDENTITY='Apple Development: …' scripts/e2e/build_e2e_app.sh)
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
identity=${COTABBY_SIGNING_IDENTITY:?Set COTABBY_SIGNING_IDENTITY so the Accessibility grant survives rebuilds}
app="$root/build/ghost-e2e/Cotabby E2E.app"
mkdir -p "$app/Contents/MacOS"
swiftc -O -parse-as-library "$root/scripts/e2e/GhostE2E.swift" "$root/scripts/e2e/GhostSnapshots.swift" \
    "$root/scripts/e2e/PinyinKeyboardPreflight.swift" "$root/scripts/e2e/PinyinEditorKeys.swift" "$root/scripts/e2e/PinyinEditorObservation.swift" "$root/scripts/e2e/PinyinCardCheck.swift" "$root/scripts/e2e/MenuSnapshot.swift" "$root/CotabbyTests/Evals/GhostTypingScenario.swift" \
    "$root/Cotabby/Support/Focus/Applications/BrowserAppDetector.swift" "$root/Cotabby/Support/Focus/Applications/HitTestOwnershipPolicy.swift" \
    "$root/Cotabby/Services/Presentation/SystemScreenshotWindows.swift" \
    -o "$app/Contents/MacOS/CotabbyE2E" >&2
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.mrvplusone.cotabby.e2e</string>
  <key>CFBundleName</key><string>Cotabby E2E</string>
  <key>CFBundleExecutable</key><string>CotabbyE2E</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign "$identity" "$app" >&2
echo "$app"
