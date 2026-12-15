#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/nif-release-published.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
checksum="$work/checksum-Elixir.Sidereon.NIF.exs"

{
  printf '%%{\n'
  for index in $(seq 1 9); do
    printf '  "libsidereon_nif-v9.9.9-nif-2.15-target%s.so.tar.gz" => "sha256:%064x",\n' "$index" "$index"
  done
  printf '}\n'
} > "$checksum"

release="$(jq -n '{
  draft: false,
  assets: [range(1; 10) | {
    name: "libsidereon_nif-v9.9.9-nif-2.15-target\(.).so.tar.gz",
    state: "uploaded",
    digest: ("sha256:" + ("0" * (64 - (tostring | length))) + tostring)
  }]
}')"

published_nif_release "$checksum" <<< "$release"

with_notes="$(jq '.assets += [{name: "notes.txt", state: "uploaded", digest: null}]' <<< "$release")"
published_nif_release "$checksum" <<< "$with_notes"

for filter in \
  '.draft = true' \
  '.assets |= .[1:]' \
  '.assets[0].state = "starter"' \
  '.assets[0].digest = null' \
  '.assets[0].digest = ("sha256:" + ("f" * 64))' \
  '.assets[0].name = "libsidereon_nif-v9.9.8-nif-2.15-target1.so.tar.gz"' \
  '.assets += [.assets[0] | .name = "extra.tar.gz"]'; do
  bad_release="$(jq "$filter" <<< "$release")"
  if published_nif_release "$checksum" <<< "$bad_release"; then
    echo "Accepted a release that does not match the checksum file: $filter" >&2
    exit 1
  fi
done

sed -i.bak '/target9/d' "$checksum"
if published_nif_release "$checksum" <<< "$(jq '.assets |= .[:8]' <<< "$release")"; then
  echo 'Accepted a checksum file with eight archives' >&2
  exit 1
fi
