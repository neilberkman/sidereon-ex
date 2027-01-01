#!/usr/bin/env bash
set -euo pipefail

target=$1
library=$2
case "$target" in
  *-linux-*)
    # The loader uses the dynamic symbols.
    readelf -SW "$library" | awk '
      / DYNSYM / { print; dynamic = 1 }
      / SYMTAB / { print; full = 1 }
      END { exit !dynamic || full }
    '
    ;;
  *-apple-darwin)
    # LC_DYSYMTAB separates local names from exports and imports.
    otool -l "$library" | awk '
      $1 == "nlocalsym" { print; found++; locals += $2 }
      END { exit found != 1 || locals != 0 }
    '
    if [[ "$target" == aarch64-* ]]; then
      codesign --verify "$library"
    fi
    ;;
  *-pc-windows-*)
    # The PE loader uses the export directory, not the COFF symbol table.
    python - "$library" <<'PY'
import struct
import sys

with open(sys.argv[1], "rb") as lib:
    lib.seek(0x3C)  # e_lfanew points to the PE signature and COFF header.
    lib.seek(struct.unpack("<I", lib.read(4))[0])
    signature, offset, count = struct.unpack("<4s8xII", lib.read(20))
    if signature != b"PE\0\0" or offset or count:
        sys.exit("Invalid PE signature or nonempty COFF symbol table")
PY
    ;;
  *) echo "Unknown NIF target $target" >&2; exit 1 ;;
esac
