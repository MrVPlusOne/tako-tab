#!/usr/bin/env python3
"""Build the toneless pinyin readings table that pinyin suggestions match typed keys against.

Every reading of a character counts: a polyphone such as 重 (zhong, chong) must match whichever
syllable the writer typed, so a one-reading transliteration (CFStringTransform) is not enough.
Source: mozillazg/pinyin-data `pinyin.txt` (MIT), pinned below. Tones are dropped, ü is written
v (as typed on a keyboard), and only CJK Unified Ideographs (with Extension A) are kept.

Output: one line per character, `<character><TAB><reading>,<reading>...`.
Usage:  scripts/build_pinyin_readings.py OUTPUT_FILE
"""

import sys
import unicodedata
import urllib.request
from pathlib import Path

PINYIN_DATA_COMMIT = "056e333e26926c3f532519264ec32a6c71aafed2"
SOURCE = f"https://raw.githubusercontent.com/mozillazg/pinyin-data/{PINYIN_DATA_COMMIT}/pinyin.txt"
RANGES = ((0x3400, 0x4DBF), (0x4E00, 0x9FFF))


def toneless(reading: str) -> str:
    """'lǜ' -> 'lv', 'zhōng' -> 'zhong': strip tone marks, write ü as v."""
    reading = reading.replace("ü", "v").replace("ǖ", "v").replace("ǘ", "v").replace("ǚ", "v").replace("ǜ", "v")
    decomposed = unicodedata.normalize("NFD", reading)
    return "".join(c for c in decomposed if not unicodedata.combining(c))


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    with urllib.request.urlopen(SOURCE) as response:
        lines = response.read().decode("utf-8").splitlines()
    out = []
    for line in lines:
        if not line.startswith("U+"):
            continue
        code, rest = line.split(":", 1)
        point = int(code[2:], 16)
        if not any(low <= point <= high for low, high in RANGES):
            continue
        readings = []
        for raw in rest.split("#", 1)[0].strip().split(","):
            syllable = toneless(raw.strip())
            if syllable.isascii() and syllable.isalpha() and syllable not in readings:
                readings.append(syllable)
        if readings:
            out.append(f"{chr(point)}\t{','.join(readings)}")
    Path(sys.argv[1]).write_text("\n".join(out) + "\n", encoding="utf-8")
    print(f"{len(out)} characters")
    return 0


if __name__ == "__main__":
    sys.exit(main())
