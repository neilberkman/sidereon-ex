#!/usr/bin/env bash

# Prints the archive names and digests a checksum file records, one
# "name sha256:digest" line each, sorted.
checksum_nif_archives() {
  sed -En 's/^[[:space:]]*"([^"]+\.tar\.gz)"[[:space:]]*=>[[:space:]]*"(sha256:[[:xdigit:]]{64})",?[[:space:]]*$/\1 \2/p' "$1" |
    sort
}

# Receives a GitHub release as JSON on stdin. Succeeds only when the release
# is published and its .tar.gz assets are exactly the nine uploaded archives
# that the checksum file named by $1 records, with the same digests.
published_nif_release() {
  local release expected actual
  release="$(cat)"
  expected="$(checksum_nif_archives "$1")"
  actual="$(
    jq -r '
      select(.draft == false)
      | .assets[]
      | select(.name | endswith(".tar.gz"))
      | if .state == "uploaded" then "\(.name) \(.digest)" else "\(.name) \(.state)" end
    ' <<< "$release" | sort
  )" || return 1
  [[ -n "$expected" && "$(wc -l <<< "$expected")" -eq 9 && "$actual" == "$expected" ]]
}
