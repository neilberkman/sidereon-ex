#!/usr/bin/env python3
"""Write the shorter files of the made-up day next to it.

    python3 test/fixtures/sp3/made_up_day_trims.py

Every file keeps the header of `made_up_day_20201770000_01D_05M.sp3`, which lists all of
its satellites, with the number of epochs of the shorter file, and unchanged records.
"""

from pathlib import Path

DAY = "made_up_day_20201770000_01D_05M.sp3"
# name, epochs from the start of the day, satellites (None: all)
FILES = [
    ("made_up_day_20201770000_02H_05M.sp3", 24, None),
    ("made_up_day_20201770000_06H_05M.sp3", 73, None),
    ("made_up_day_20201770000_01D_05M_C08_C14.sp3", 288, ("C08", "C14")),
    ("made_up_day_20201770000_10M_05M_C08_C14.sp3", 2, ("C08", "C14")),
]


def trimmed(lines, epochs, satellites):
    kept, seen = [lines[0][:32] + f"{epochs:7d}" + lines[0][39:]], 0
    for line in lines[1:]:
        if line.startswith("*"):
            seen += 1
        if seen > epochs or line == "EOF":
            break
        if line.startswith("P") and satellites and line[1:4] not in satellites:
            continue
        kept.append(line)
    return "\n".join(kept) + "\nEOF\n"


def main():
    folder = Path(__file__).parent
    lines = (folder / DAY).read_text().splitlines()
    for name, epochs, satellites in FILES:
        (folder / name).write_text(trimmed(lines, epochs, satellites))


if __name__ == "__main__":
    main()
