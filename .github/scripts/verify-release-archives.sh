#!/usr/bin/env bash
# verify-release-archives.sh TAG: the archives of the release TAG are the nine
# that the checksum file records, by name and digest.
set -euo pipefail

tag=$1
work="$(mktemp -d)"
gh api "repos/$GITHUB_REPOSITORY/releases?per_page=100" |
  jq -r --arg tag "$tag" '
    .[] | select(.tag_name == $tag) | .assets[]
    | select(.name | endswith(".tar.gz")) | "\(.name) \(.digest)"
  ' | sort > "$work/archives.txt"
sed -En 's/^[[:space:]]*"([^"]+\.tar\.gz)"[[:space:]]*=>[[:space:]]*"(sha256:[[:xdigit:]]{64})",?[[:space:]]*$/\1 \2/p' \
  checksum-Elixir.Sidereon.NIF.exs | sort > "$work/checksums.txt"

echo "archives:  $(wc -l < "$work/archives.txt")"
echo "checksums: $(wc -l < "$work/checksums.txt")"
if [[ "$(wc -l < "$work/checksums.txt")" -ne 9 ]] || ! diff -u "$work/checksums.txt" "$work/archives.txt"; then
  echo "::error::checksum file and staged archives disagree" >&2
  exit 1
fi
