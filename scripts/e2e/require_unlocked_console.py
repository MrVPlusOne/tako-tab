#!/usr/bin/env python3
"""Stop a keyboard check before it builds, opens windows or sends input on a locked desktop."""
import plistlib
import subprocess
import sys
from typing import Literal


def console_state(registry: dict) -> Literal["locked", "unlocked", "unavailable"]:
    """Read the active console's lock flags; an inactive login cannot establish an unlocked desktop."""
    active = [entry for entry in registry.get("IOConsoleUsers", []) if entry.get("kCGSSessionOnConsoleKey") is True]
    if registry.get("IOConsoleLocked") is True or any(entry.get("CGSSessionScreenIsLocked") is True for entry in active):
        return "locked"
    if any(entry.get("kCGSessionLoginDoneKey") is True for entry in active):
        return "unlocked"
    return "unavailable"


def main() -> int:
    """Return zero for an unlocked login and a concise reason otherwise. Never print registry contents."""
    try:
        data = subprocess.check_output(["/usr/sbin/ioreg", "-a", "-n", "Root", "-d1"])
        root = plistlib.loads(data)
        if isinstance(root, list):
            root = root[0] if root else {}
        state = console_state(root) if isinstance(root, dict) else "unavailable"
    except (OSError, subprocess.SubprocessError, plistlib.InvalidFileException) as error:
        print(f"Could not read the macOS console state ({type(error).__name__}). Keyboard check stopped.", file=sys.stderr)
        return 2
    if state == "locked":
        print("The Mac is locked. Unlock it before running the keyboard check.", file=sys.stderr)
        return 2
    if state == "unavailable":
        print("No unlocked, logged-in console could be verified. Keyboard check stopped.", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
