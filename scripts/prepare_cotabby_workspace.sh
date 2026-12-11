#!/bin/bash
# Keep the workspace path shared by the app, CI and release scripts. The project already
# references the in-tree engine; the workspace supplies the pins for the remote packages.
set -euo pipefail
cd "$(dirname "$0")/.."
workspace="${1:-$PWD/build/cotabby-dependencies}/Cotabby.xcworkspace"
mkdir -p "$workspace/xcshareddata/swiftpm"
python3 - "$PWD/Cotabby.xcodeproj" "$workspace" <<'PY'
import os
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

project, workspace = (Path(arg).resolve() for arg in sys.argv[1:])
root = ET.Element("Workspace", version="1.0")
ET.SubElement(root, "FileRef", location="group:" + os.path.relpath(project, workspace.parent))
ET.ElementTree(root).write(workspace / "contents.xcworkspacedata", encoding="UTF-8", xml_declaration=True)
PY
cp Config/Package.resolved "$workspace/xcshareddata/swiftpm/Package.resolved"
