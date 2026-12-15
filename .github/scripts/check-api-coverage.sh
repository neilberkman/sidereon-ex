#!/usr/bin/env bash
# Regenerates COVERAGE.md from the sidereon-core and sidereon releases that
# Cargo.lock pins, at the core revision their registry packages record, and
# fails when the committed file differs. Run from the repository root.
set -euo pipefail

crates="$(mktemp -d)"
trap 'rm -rf "$crates"' EXIT

cargo metadata --format-version 1 --locked \
  --manifest-path native/sidereon_nif/Cargo.toml \
  --filter-platform "$(rustc -vV | sed -n 's/^host: //p')" > "$crates/metadata.json"

python3 - "$crates" <<'PY'
import json
import os
import sys

crates = sys.argv[1]
with open(os.path.join(crates, "metadata.json")) as f:
    packages = json.load(f)["packages"]
for name in ("sidereon-core", "sidereon"):
    matches = [p for p in packages if p["name"] == name and p["source"]]
    if len(matches) != 1:
        sys.exit(f"expected one registry package named {name}, found {len(matches)}")
    os.symlink(os.path.dirname(matches[0]["manifest_path"]), os.path.join(crates, name))
PY

revision="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["git"]["sha1"])' \
  "$crates/sidereon-core/.cargo_vcs_info.json")"
python3 test/generators/coverage/api_coverage.py "$crates" "$revision"
git diff --exit-code COVERAGE.md
