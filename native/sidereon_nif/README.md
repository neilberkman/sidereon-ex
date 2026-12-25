# Sidereon native NIF

`Sidereon.NIF` loads this crate through `RustlerPrecompiled`. It uses the
project version for the GitHub release URL and the archive names. Consumers
with a matching `checksum-Elixir.Sidereon.NIF.exs` download and verify the
archives for supported targets. Source checkouts and packages with a missing
or stale checksum build from source. The crate uses `sidereon` and
`sidereon-core` 4.11.0 and `trust-region-least-squares` 0.15.0 from crates.io.

To force a local source build, the consuming application must activate
Sidereon's optional Rustler dependency:

```elixir
def deps do
  [
    {:sidereon, "~> 4.11"},
    {:rustler, ">= 0.0.0", optional: true}
  ]
end
```

Then compile with a Rust toolchain installed:

```bash
SIDEREON_BUILD=1 mix compile
```

The precompiled archive workflow is `.github/workflows/precompiled-nifs.yml`.
`.github/workflows/release.yml` publishes the package and docs to Hex through
trusted publishing when a version tag is pushed. Staged publishing holds the
release on hex.pm until a package owner approves it. The release order is
strict:

1. Land the release commits on `main` and wait for CI. Create an annotated
   version tag at that commit and push it with GitHub write access. The tag
   runs CI and the packaged source build, builds nine draft NIF archives,
   smoke-tests them and uploads the `<tag>-checksum` workflow artifact.
   `release.yml` also runs on this tag and refuses it, because the checksum
   file does not yet name the version.
2. Download that checksum artifact using an authenticated GitHub session and
   compare all nine SHA-256 values with the draft release archives. Record
   the commit SHA from the run that built those archives. Put the verified
   checksum file at the repository root. Build and inspect the Hex package,
   then commit the checksum file and land that commit on `main`.
3. Compare the checksum commit with the archive build commit. The checksum
   file must be the only difference. If other files differ, rebuild the
   draft archives from the intended release source and replace the checksum
   file. Move the version tag to the checksum commit only after the source
   comparison passes, and push it with a lease on the original tag object.
   The moved tag runs both workflows. `precompiled-nifs.yml` checks the
   archives against the checksum file and publishes the GitHub release.
   `release.yml` waits for CI on the commit and for that published release,
   then stages the package and docs on hex.pm.
4. Approve the staged Hex release only after `precompiled-nifs.yml` has
   published the GitHub release with all nine archives. Before approving,
   verify from the final tag that the package includes the checksum file and
   that the docs build. Do not run `mix hex.publish` by hand; the staged
   release is the publication.

```bash
git tag -a vX.Y.Z -m vX.Y.Z
preparation_tag=$(git rev-parse refs/tags/vX.Y.Z)
git push origin vX.Y.Z

# Download the checksum artifact after the NIF workflow succeeds.
archive_build_commit=$(gh run view RUN_ID --json headSha --jq .headSha)
gh run download RUN_ID --name vX.Y.Z-checksum
mix hex.build --unpack
git add checksum-Elixir.Sidereon.NIF.exs
git commit -m "build: record X.Y.Z NIF archive checksums"

# Run from the checksum commit on main after CI succeeds.
git diff --exit-code "$archive_build_commit" HEAD -- . ':(exclude)checksum-Elixir.Sidereon.NIF.exs'
git tag -fa vX.Y.Z -m vX.Y.Z
git push --force-with-lease="refs/tags/vX.Y.Z:${preparation_tag}" origin vX.Y.Z

# The tag push stages the Hex release through release.yml. Approve it on
# hex.pm after the tag workflow publishes the GitHub release.
gh release view vX.Y.Z --json isDraft,assets --jq '{isDraft, archives: (.assets | length)}'
mix hex.build --unpack
mix docs --warnings-as-errors
```

The unpack check should include `checksum-Elixir.Sidereon.NIF.exs` and should not
include `native/sidereon_nif/target`.

The workflow reuses archives only when all nine carry the fingerprint of the
tagged source tree. The checksum file is excluded from that fingerprint. To
replace the draft archives, run the workflow on the intended release source
with `rebuild_existing_assets` enabled before recording the new checksums.
