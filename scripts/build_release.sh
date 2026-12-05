#!/usr/bin/env bash
# Builds a Tako Tab release disk image from the committed tree, for publishing on GitHub.
#
# There is no Developer ID certificate, so the app is signed with an Apple Development identity
# (or ad hoc) and not notarized: a downloaded copy opens once through System Settings > Privacy &
# Security > Open Anyway. Signing every release with the same identity keeps the designated
# requirement stable, so macOS keeps the Accessibility and Screen Recording grants across updates;
# an ad-hoc signature ("-") changes with every build and asks for them again each time.
#
# Usage: TAKO_TAB_SIGNING_IDENTITY='Apple Development: …' scripts/build_release.sh <version> [build]
#   <version>  marketing version, such as 0.1.0 (CFBundleShortVersionString)
#   [build]    build number (CFBundleVersion), default 1
#   ALLOW_DIRTY=1  build from a tree with uncommitted changes (never for a published release)
# Output: build/release/<version>/Tako-Tab.dmg and its .sha256 beside it. The file name stays the same
# from release to release, so https://github.com/MrVPlusOne/tako-tab/releases/latest/download/Tako-Tab.dmg
# always downloads the newest one (the README and the landing page link it).
set -euo pipefail

VERSION=${1:?usage: scripts/build_release.sh <version> [build]}
BUILD=${2:-1}
IDENTITY=${TAKO_TAB_SIGNING_IDENTITY:?Set TAKO_TAB_SIGNING_IDENTITY (an Apple Development identity, or - for ad hoc)}
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Version must look like 0.1.0" >&2; exit 2; }
[[ "$BUILD" =~ ^[0-9]+$ ]] || { echo "Build number must be an integer" >&2; exit 2; }

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
if [[ -n "$(git status --porcelain)" && "${ALLOW_DIRTY:-}" != 1 ]]; then
  echo "The tree has uncommitted changes; a release is built from a commit (ALLOW_DIRTY=1 overrides)." >&2
  exit 1
fi

OUT="$ROOT/build/release/$VERSION"
mkdir -p "$OUT"
DERIVED_DATA=$(mktemp -d "$ROOT/build/DerivedData.release.XXXXXX")
trap 'rm -rf "$DERIVED_DATA"' EXIT
APP="$DERIVED_DATA/Build/Products/Release/Tako Tab.app"
DMG="$OUT/Tako-Tab.dmg"

scripts/prepare_cotabby_workspace.sh
# A generic destination builds every architecture (Apple silicon and Intel) in one binary.
xcodebuild \
  -workspace build/cotabby-dependencies/Cotabby.xcworkspace \
  -onlyUsePackageVersionsFromResolvedFile \
  -scheme "Tako Tab" \
  -configuration Release \
  -destination "generic/platform=macOS" \
  -derivedDataPath "$DERIVED_DATA" \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD" \
  CODE_SIGNING_ALLOWED=NO \
  -quiet build

echo "Architectures: $(lipo -archs "$APP/Contents/MacOS/Tako Tab")"
python3 scripts/sign_local_app.py "$APP" --identity "$IDENTITY"
codesign --verify --deep --strict --verbose=2 "$APP"

# A plain disk image: the app beside an Applications link to drag it onto. hdiutil builds it from a
# folder without mounting anything; upstream's styled dmgbuild image could not be unmounted on this
# Mac ("Resource busy", every try, Dec 5 2026).
STAGE=$(mktemp -d "$ROOT/build/release-stage.XXXXXX")
trap 'rm -rf "$DERIVED_DATA" "$STAGE"' EXIT
ditto "$APP" "$STAGE/Tako Tab.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "Tako Tab" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
hdiutil verify -quiet "$DMG"

(cd "$OUT" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "Built $DMG"
echo "Version $VERSION ($BUILD) from $(git rev-parse --short HEAD), signed by: $(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1 || true)"
cat "$DMG.sha256"
