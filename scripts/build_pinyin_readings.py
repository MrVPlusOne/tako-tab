#!/usr/bin/env python3
"""Build the toneless pinyin readings table that pinyin suggestions match typed keys against.

Use the union of two modern dictionary fields (kTGHZ2013 and kXHC1983) wherever they
cover a character. This keeps ordinary polyphones and surnames without interpreting a common
glyph through an archaic reading. For characters neither covers, use the merged pinyin-data
table. All three are from the same pinned mozillazg/pinyin-data revision (MIT). Tones are
dropped and ü is written v as on the keyboard.

Output: one line per character, `<character><TAB><reading>,<reading>...`.
Usage:  scripts/build_pinyin_readings.py OUTPUT_FILE
"""

import sys
import unicodedata
import urllib.request
from pathlib import Path

PINYIN_DATA_COMMIT = "056e333e26926c3f532519264ec32a6c71aafed2"
SOURCE = f"https://raw.githubusercontent.com/mozillazg/pinyin-data/{PINYIN_DATA_COMMIT}/"
RANGES = ((0x3400, 0x4DBF), (0x4E00, 0x9FFF))


def toneless(reading: str) -> str:
    """'lǜ' -> 'lv', 'zhōng' -> 'zhong': strip tone marks, write ü as v."""
    reading = reading.replace("ü", "v").replace("ǖ", "v").replace("ǘ", "v").replace("ǚ", "v").replace("ǜ", "v")
    decomposed = unicodedata.normalize("NFD", reading)
    return "".join(c for c in decomposed if not unicodedata.combining(c))


def read_source(name: str) -> dict[str, list[str]]:
    """Read the pinned source's encodable toneless readings in its original order."""
    with urllib.request.urlopen(SOURCE + name) as response:
        lines = response.read().decode("utf-8").splitlines()
    table = {}
    for line in lines:
        if not line.startswith("U+"):
            continue
        code, rest = line.split(":", 1)
        point = int(code[2:], 16)
        if not any(low <= point <= high for low, high in RANGES):
            continue
        readings = [toneless(raw.strip()) for raw in rest.split("#", 1)[0].strip().split(",")]
        usable = list(dict.fromkeys(r for r in readings if r.isascii() and r.isalpha()))
        if usable:
            table[chr(point)] = usable
    return table


def main() -> int:
    """Write the reproducible table used for both suggestion search and key matching."""
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    table = read_source("pinyin.txt")
    modern = read_source("kTGHZ2013.txt")
    for character, readings in read_source("kXHC1983.txt").items():
        modern[character] = list(dict.fromkeys(modern.get(character, []) + readings))
    for character, readings in modern.items():
        surviving = [reading for reading in table.get(character, []) if reading in readings]
        table[character] = list(dict.fromkeys(surviving + readings))
    out = [f"{c}\t{','.join(table[c])}" for c in sorted(table)]
    Path(sys.argv[1]).write_text("\n".join(out) + "\n", encoding="utf-8")
    print(f"{len(out)} characters")
    return 0


if __name__ == "__main__":
    sys.exit(main())
