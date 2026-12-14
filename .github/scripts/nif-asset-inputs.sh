#!/usr/bin/env bash

nif_build_inputs() {
  git ls-files --stage -z -- . ':(exclude)checksum-Elixir.Sidereon.NIF.exs' |
    sha256sum | cut -d ' ' -f 1
}

# Receives the release's archive assets as a JSON array on stdin.
reusable_nif_archives() {
  # Newer jq releases parse `$label` as the `label` keyword, so the expected label is bound as $expected.
  jq -e --arg expected "build-inputs:$1" '
    length == 9 and all(.[]; .state == "uploaded" and .label == $expected)
  ' >/dev/null
}
