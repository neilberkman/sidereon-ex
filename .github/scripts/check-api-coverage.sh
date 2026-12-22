#!/usr/bin/env bash
# Regenerates COVERAGE.md from the sidereon-core and sidereon releases that
# Cargo.lock pins, at the core revision their registry packages record or, for a
# Git pin, at the pinned revision, and fails when the committed file differs.
# Run from the repository root.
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
        sys.exit(f"expected one released package named {name}, found {len(matches)}")
    root = os.path.dirname(matches[0]["manifest_path"])
    os.symlink(root, os.path.join(crates, name))
    if name == "sidereon-core":
        source = matches[0]["source"]
        if source.startswith("git+"):
            revision = source.rsplit("#", 1)[1]
        else:
            with open(os.path.join(root, ".cargo_vcs_info.json")) as f:
                revision = json.load(f)["git"]["sha1"]
        with open(os.path.join(crates, "revision"), "w") as f:
            f.write(revision)
PY

revision="$(cat "$crates/revision")"
python3 test/generators/coverage/api_coverage.py "$crates" "$revision"
git diff --exit-code COVERAGE.md
