"""Keyboard checks need a real unlocked console even when the HID idle counter is high."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "e2e"))
from require_unlocked_console import console_state


class KeyboardConsoleTests(unittest.TestCase):
    def test_locked_console_or_active_login_stops_the_check(self):
        login = {"kCGSSessionOnConsoleKey": True, "kCGSessionLoginDoneKey": True}
        self.assertEqual(console_state({"IOConsoleLocked": True, "IOConsoleUsers": [login]}), "locked")
        login["CGSSessionScreenIsLocked"] = True
        self.assertEqual(console_state({"IOConsoleUsers": [login]}), "locked")

    def test_only_the_active_login_can_establish_an_unlocked_desktop(self):
        inactive = {"kCGSSessionOnConsoleKey": False, "kCGSessionLoginDoneKey": True, "CGSSessionScreenIsLocked": True}
        active = {"kCGSSessionOnConsoleKey": True, "kCGSessionLoginDoneKey": True}
        self.assertEqual(console_state({"IOConsoleUsers": [inactive, active]}), "unlocked")
        self.assertEqual(console_state({"IOConsoleUsers": [inactive]}), "unavailable")
        self.assertEqual(console_state({}), "unavailable")
