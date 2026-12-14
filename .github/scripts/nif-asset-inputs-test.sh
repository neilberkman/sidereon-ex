#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/nif-asset-inputs.sh"

test_repo="$(mktemp -d)"
trap 'rm -rf "$test_repo"' EXIT
cd "$test_repo"
git init --quiet

checksum=checksum-Elixir.Sidereon.NIF.exs
printf 'native release source\n' > native.rs
printf 'previous checksum\n' > "$checksum"
git add native.rs "$checksum"
build_inputs="$(nif_build_inputs)"

assets="$(jq -cn --arg expected "build-inputs:$build_inputs" '[range(9) | {state: "uploaded", label: $expected}]')"
reusable_nif_archives "$build_inputs" <<< "$assets"

printf 'current checksum\n' > "$checksum"
git add "$checksum"
reusable_nif_archives "$(nif_build_inputs)" <<< "$assets"

printf 'updated native release source\n' > native.rs
git add native.rs
if reusable_nif_archives "$(nif_build_inputs)" <<< "$assets"; then
  echo 'A changed source file accepted the earlier archives' >&2
  exit 1
fi

for filter in '.[1:]' '.[0].label = null' '.[0].state = "starter"'; do
  bad_assets="$(jq "$filter" <<< "$assets")"
  if reusable_nif_archives "$build_inputs" <<< "$bad_assets"; then
    echo "Accepted incomplete archive provenance: $filter" >&2
    exit 1
  fi
done
