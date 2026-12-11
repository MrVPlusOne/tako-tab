# Releasing Tako Tab

Tako Tab releases are built and signed by hand on a Mac, then published as GitHub releases on
[MrVPlusOne/tako-tab](https://github.com/MrVPlusOne/tako-tab/releases). There is no release CI:
upstream Cotabby's tag-driven workflow needed a paid Developer ID certificate, notarization, a
Sparkle appcast and a Homebrew cask, none of which apply to this fork, so it was removed.

1. From a clean commit on `main`, build the disk image:

   ```bash
   TAKO_TAB_SIGNING_IDENTITY='Apple Development: …' scripts/build_release.sh <version> [build]
   ```

   It writes `build/release/<version>/Tako-Tab.dmg` and its `.sha256`. Sign every release with the
   same Apple Development identity: macOS ties Accessibility and Screen Recording grants to the
   signature, so a stable identity keeps them across updates (an ad-hoc `-` signature does not).
2. Publish it under a `tako-tab-<version>` tag with the file name kept as `Tako-Tab.dmg`, so
   `https://github.com/MrVPlusOne/tako-tab/releases/latest/download/Tako-Tab.dmg` (linked from the
   README and the landing page) always serves the newest release:

   ```bash
   gh release create tako-tab-<version> build/release/<version>/Tako-Tab.dmg \
     --repo MrVPlusOne/tako-tab --target <full-sha> --title "Tako Tab <version>" \
     --notes-file <notes.md> --latest
   ```

   `--target` names the commit the image was built from and must be the full 40-character SHA:
   GitHub rejects a short one ("target_commitish is invalid").

   The app is not notarized, so the notes should walk users through the one-time
   **System Settings > Privacy & Security > Open Anyway**, and list the checksum. Copy the previous
   release's notes as a starting point.

Tako Tab has no automatic updates (Sparkle is compiled out of every build configuration), so
users update by downloading the next release. The landing page is served by GitHub Pages straight
from `docs/` on `main`; publishing it needs no workflow.

`scripts/build_release.sh` runs `scripts/prepare_cotabby_workspace.sh` first, so a release compiles
the in-tree inference engine with the same remote dependency pins as local builds and CI. See
[CONTRIBUTING.md](CONTRIBUTING.md) for local builds and evaluations.
