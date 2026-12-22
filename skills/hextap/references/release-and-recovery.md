# Release and recovery

Load this reference for source/tap coordination, tags, releases, or recovery.

## Preconditions before a tag

Require all of the following:

- Onboarding artifacts are reviewed and merged to canonical `main` through the
  protected PR path; required checks and merged-main CI are green, or, when
  GitHub Actions is unavailable, the same gates passed locally at that commit.
- The caller pins an exact stable toolkit tag comment and the corresponding full
  40-character commit, never `@main` or a floating major version.
- The project manifest, build adapter, thin caller, tap payload, and owned
  ruleset payloads pass local validation; the authorized build smoke passes.
- The source repository uses `main` as default, immutable releases are enabled,
  exact owned rulesets are active, and every secret name the generated caller
  references exists for Hextap publication: `OP_SERVICE_ACCOUNT_TOKEN` always,
  and `SUBMODULES_TOKEN` as well when `release.checkout.submodules` is not
  `false` and any submodule is private. Do not assert that one secret is the
  only one; read the caller.
- The tag target is the intended commit reachable from canonical `main`, the
  worktree is clean, Git remotes are safe, and the strict tag is unused.
- For an already registered project, the complete tag-source manifest is
  semantically equal to `Projects/FORMULA.json`, and the matching Formula is
  canonical. Run online doctor immediately before release.

Do not create, move, or recreate a tag until every applicable precondition is
proved. Use strict `vX.Y.Z` for stable releases and strict SemVer prerelease tags
such as `vX.Y.Z-rc.1` for prereleases. Build metadata is unsupported.

## Full release behavior

The generated tag-triggered caller selects `full`. It validates the resolved tag
source, runs source quality, builds every declared native target, verifies the
exact deterministic assets, creates or resumes a draft, attests assets when the
repository is public, and publishes one immutable GitHub release.

Attestation is skipped for a **private** repository, because GitHub does not
offer build provenance for private repositories on every plan and the action
fails the job rather than degrading when it is unavailable. The run then logs a
`::notice::` saying the release carries no attestation. A private release is
complete without one, and that notice is what proves the step was considered
rather than lost.

Schema-2 Bun releases use the manifest-pinned Bun version, execute only the
project-owned direct argv phases, and require tracked source to remain unchanged
after quality and after building. The complete asset graph may include raw
Linux executables, raw plus single-binary Darwin archives, and optional raw
Windows amd64 `.exe`; Windows receives PE32+ structural verification and native
`--version` execution. Every raw/archive representation of a target must contain
the same executable bytes.
Before the adapter boundary, Hextap compiles a private probe for every declared
target into a fresh dedicated Bun runtime cache. The reusable Ubuntu build runs
the complete adapter matrix inside a network namespace as the original runner
user. Do not release without proof of empty-cache failure and warmed-cache
offline success, from hosted CI or from a local build with the network denied.

- A prerelease publishes an immutable GitHub prerelease and intentionally skips
  Homebrew. A missing Formula update is success, not a recovery condition.
- A stable release may publish Homebrew only after all source/release gates pass.
  The publisher may change only Formula URL/SHA metadata and must correlate tap
  CI to the exact direct-push commit.
- A rerun may accept an existing published release only when its prerelease state,
  exact asset set and bytes match, and, for a public repository, its attestations
  match too. A private release has no attestation to compare, so the rerun accepts
  it on the asset comparison alone. Otherwise stop; never delete or replace the
  release.

## Local release path

Use this path when GitHub Actions is unavailable. Do not wait for hosted runs,
rerun them, or hold a release for them. The local path replaces the runner, not
the gates.

1. Use the project's own local release script when it has one. The toolkit's is
   `scripts/release-local.sh`. Run its dry run first.
2. Without a script, reproduce the jobs of the pinned `release-go.yml` in order
   with the toolkit at the pinned commit: `hextapctl release metadata`, a clean
   checkout of a commit on canonical `main`, the project quality gate,
   `hextapctl release build`, and `hextapctl release verify --execute-target` on
   every native target the manifest names.
3. Push the annotated tag only after all of that passes. The push also starts
   the release workflow if Actions is back. Cancel that run, or let it finish and
   stop the local publish. Never let both publish.
4. Publish with the toolkit's `scripts/publish-release.sh`, then require the
   release to read published and immutable.
5. Update the tap Formula with `hextapctl formula update` against the tap's own
   registration and template, commit only that file as
   `Update FORMULA to VERSION`, and push it without force. For a Cask, change
   only its version line and `sha256` line, as `scripts/publish-homebrew.sh`
   does.
6. Prove the published Formula on a real machine: install or upgrade it when
   that is authorized, check the version and commit, and run `brew test`.

A local release has no build provenance attestation, because only the hosted
workflow can sign one. GitHub still signs a release attestation for every
immutable release in a public repository, so `gh release verify` applies to it.
Say in the report that the release was local and has no build provenance.

## First registration bootstrap

An unregistered project's first stable release can correctly reach an immutable
source release and then stop at the tap registry gate. Preserve that release.

1. Verify the immutable release and its `SHA256SUMS`.
2. For schema 1, use the trusted pinned toolkit and real release URLs/checksums
   to render the exact Formula. For a schema-2 tap-owned Formula profile, pair
   the manifest with the already reviewed regular, non-symlink
   `packaging/<formula_profile>.rb.tmpl`; never render or coerce its
   service/caveats/tests from source. The template must have exactly the four
   approved URL/SHA tokens in the canonical Darwin architecture block and no
   other token-like placeholders. Require the current Formula to equal the
   current-metadata template rendering byte-for-byte before rendering the new
   metadata solely from that same template. Any template, Formula, URL, SHA, or
   downgrade drift is a stop condition. Never invent a checksum.
3. Open one protected tap PR containing both the byte-exact
   `Projects/FORMULA.json` registration and `Formula/FORMULA.rb`.
4. Require whole-tap PR CI, merge through protection, and require tap-main CI.
5. Dispatch the generated source workflow for the same existing stable tag; its
   manual path selects `homebrew-only`.

## Stable Homebrew recovery

Use `homebrew-only` only when an immutable stable source release already exists
and its exact tag manifest still equals the current tap registration. Recovery
must not rebuild archives, mutate GitHub release assets, create a replacement
tag, or loosen Formula checks. It re-verifies the release and either publishes
the metadata-only Formula update or reports it already current.

Recovery is intentionally windowed: any registry evolution closes recovery for
an older tag whose complete manifest differs. Resolve the registry/source policy
for a future release; do not weaken equality or rewrite history.

## Completion proof

Require the protected source merge, tag-to-main identity, immutable release,
stable/prerelease classification, exact Formula bytes when stable, tap commit
and exact correlated tap CI or the local proof that replaces it, plus installed consumer/service proof when that
local mutation has separately been approved.

The provenance half of that proof depends on visibility, and asking for the
wrong one is how a correct release gets called incomplete:

* **Public repository, hosted release:** require the build provenance
  attestation.
* **Public repository, local release:** require `gh release verify` to pass. Do
  not look for build provenance.
* **Private repository:** require the `Attest assets` step to be **skipped** and
  the run to carry the `::notice::` line saying the release has no attestation.
  Do not look for an attestation; there is none, and there cannot be one.

For Hextap's own repository, prefer the confirmed `hextap dev deploy` or
`dev release` state machine described in
[Toolkit development](toolkit-development.md). It preserves these same release
and recovery gates and stops before unresolved PR feedback.
