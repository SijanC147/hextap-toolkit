#!/usr/bin/env bash
#
# Release the toolkit without GitHub Actions.
#
#   scripts/release-local.sh --dry-run [--sha <commit>] [--quality-host <ssh host>] vX.Y.Z
#   scripts/release-local.sh [--sha <commit>] [--quality-host <ssh host>] vX.Y.Z
#
# It runs the jobs of .github/workflows/release-go.yml in order, from a fresh
# clone of the canonical repository, with the toolkit built from the release
# commit itself (the self-release caller uses the workflow at the same commit).
#
#   validate       release metadata, the commit on origin/main, the manifest
#                  tracked at that commit and equal to the tap registration
#   quality        gofmt, go test, go test -race, go vet, go build, shellcheck
#                  and actionlint. --quality-host runs them on another machine,
#                  from its own clone of the same commit
#   build          hextapctl release build
#   native-verify  hextapctl release verify --execute-target for each target of
#                  the native matrix: darwin-arm64 directly, darwin-amd64 under
#                  Rosetta, the Linux pair in containers
#   release        the annotated tag, then scripts/publish-release.sh, then the
#                  immutable-release check and gh release verify
#   homebrew       hextapctl formula update, pushed to the tap as one commit
#
# Two things differ from the workflow. The release has no build provenance
# attestation, because only the hosted workflow can sign one; GitHub still signs
# its own release attestation, which gh release verify checks. And tap CI is not
# awaited: install the Formula and run brew test to prove it.
#
# The tag push starts the hosted release workflow when Actions is running. The
# script cancels that run before it publishes, and stops when it cannot.
#
# --dry-run stops after printing the Formula change. It creates no tag, release,
# or push, and accepts a commit that is not on origin/main yet.
#
# A rerun after a failure past the tag resumes: the tag must name the same
# commit, and publish-release.sh accepts only byte-identical assets.

set -euo pipefail

repository=SijanC147/hextap-toolkit
tap_repository=SijanC147/homebrew-hextap
container_image=ubuntu:24.04
# One exact Go release, in the series go.mod names, so that a rerun after a
# partial failure rebuilds byte-identical assets.
export GOTOOLCHAIN=go1.26.12

die() {
  echo "release-local: $*" >&2
  exit 1
}

usage() {
  sed -n '3,/^$/s/^# \{0,1\}//p' "$0"
}

# publish-release.sh needs mapfile, and it runs after the tag is pushed.
[[ "$(env bash -c 'echo "${BASH_VERSINFO[0]}"')" -ge 4 ]] || die "bash 4 or later must be first on PATH"

dry_run=false
requested_sha=""
quality_host=""
tag=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry_run=true ;;
    --sha)
      shift
      requested_sha="${1:?--sha needs a commit}"
      ;;
    --quality-host)
      shift
      quality_host="${1:?--quality-host needs an ssh host}"
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*) die "unknown option $1" ;;
    *)
      [[ -z "$tag" ]] || die "exactly one tag is required"
      tag="$1"
      ;;
  esac
  shift
done
[[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || die "a stable vX.Y.Z tag is required"
[[ -z "$requested_sha" || "$requested_sha" =~ ^[0-9a-f]{40}$ ]] || die "--sha needs a full 40-character commit"
[[ -z "$quality_host" || "$quality_host" =~ ^[A-Za-z0-9][A-Za-z0-9_.@-]*$ ]] || die "invalid quality host"
version="${tag#v}"

[[ "$(uname -s)/$(uname -m)" == Darwin/arm64 ]] || die "an Apple silicon Mac is required to run both Darwin binaries"
for tool in git gh go docker ruby shasum shellcheck actionlint; do
  command -v "$tool" >/dev/null || die "$tool is not on PATH"
done
arch -x86_64 /usr/bin/true 2>/dev/null || die "Rosetta is required to run the darwin-amd64 binary"
docker info >/dev/null 2>&1 || die "Docker is required to run the Linux binaries"

phase() { printf '\n== %s\n' "$*"; }

# The caller's git configuration may name an SSH remote or another helper; every
# network call here uses HTTPS with the gh credential.
git_auth() {
  git -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"
}

work="$(mktemp -d)"
quality_pid=""
cleanup() {
  if [[ -n "$quality_pid" ]]; then
    pkill -P "$quality_pid" 2>/dev/null || true
    kill "$quality_pid" 2>/dev/null || true
    wait "$quality_pid" 2>/dev/null || true
  fi
  find "$work" -depth -delete
}
trap cleanup EXIT
source_dir="$work/source"
dist="$work/dist"
manifest="$source_dir/.hextap.json"
hextapctl="$work/hextapctl"

phase "validate $tag"
git_auth clone --quiet "https://github.com/$repository.git" "$source_dir"
tag_sha="$(git -C "$source_dir" rev-parse --verify --quiet "refs/tags/$tag^{commit}" || true)"
sha="${requested_sha:-${tag_sha:-$(git -C "$source_dir" rev-parse origin/main)}}"
[[ -z "$tag_sha" || "$tag_sha" == "$sha" ]] || die "$tag already names $tag_sha"
if ! git -C "$source_dir" merge-base --is-ancestor "$sha" origin/main; then
  [[ "$dry_run" == true ]] || die "$sha is not on origin/main"
  echo "note: $sha is not on origin/main; a real release would stop here"
fi
git -C "$source_dir" checkout --quiet --detach "$sha"
echo "commit $sha"
(cd "$source_dir" && go build -trimpath -o "$hextapctl" ./cmd/hextapctl)
: >"$work/metadata"
"$hextapctl" release metadata --tag "$tag" --mode full --github-output "$work/metadata"
git -C "$source_dir" ls-files --error-unmatch .hextap.json >/dev/null
[[ -f "$manifest" && ! -L "$manifest" ]] || die ".hextap.json is not a regular file"
: >"$work/manifest"
"$hextapctl" manifest export --file "$manifest" --repository "$repository" --github-output "$work/manifest"
formula="$(sed -n 's/^formula=//p' "$work/manifest")"
native_matrix="$(sed -n 's/^native_matrix=//p' "$work/manifest")"
[[ -n "$formula" && -n "$native_matrix" ]] || die "the manifest export is incomplete"

# update_formula <tap checkout>: rewrite only the release metadata.
update_formula() {
  local tap="$1" arm64 amd64
  ruby -rjson -e 'abort "tap/source manifest mismatch" unless JSON.parse(File.read(ARGV[0])) == JSON.parse(File.read(ARGV[1]))' \
    "$manifest" "$tap/Projects/$formula.json"
  arm64="$(awk -v file="$formula-darwin-arm64.tar.gz" '$2 == file { print $1 }' "$dist/SHA256SUMS")"
  amd64="$(awk -v file="$formula-darwin-amd64.tar.gz" '$2 == file { print $1 }' "$dist/SHA256SUMS")"
  [[ "$arm64" =~ ^[0-9a-f]{64}$ && "$amd64" =~ ^[0-9a-f]{64}$ ]] || die "SHA256SUMS has no Darwin archives"
  "$hextapctl" formula update --manifest "$tap/Projects/$formula.json" --formula "$tap/Formula/$formula.rb" \
    --version "$version" --arm64-sha "$arm64" --amd64-sha "$amd64"
}

# The gate runs beside the build and is awaited before anything is published.
phase "quality${quality_host:+ on $quality_host}, in the background"
# shellcheck disable=SC2016 # expanded by the shell that runs the gate
quality_gate='set -euo pipefail
test -z "$(gofmt -l .)"
go test -count=1 ./... & plain=$!
go test -race -count=1 ./... & race=$!
failed=0
wait "$plain" || failed=1
wait "$race" || failed=1
test "$failed" -eq 0
go vet ./...
go build -trimpath ./...
for script in scripts/*.sh; do bash -n "$script"; done
shellcheck scripts/*.sh
scripts/check-actionlint.sh
git diff --exit-code'
run_quality() {
  if [[ -z "$quality_host" ]]; then
    (cd "$source_dir" && bash -c "$quality_gate")
    return
  fi
  # The login shell gives the remote PATH; every interpolated value is a fixed
  # string or a validated commit.
  # shellcheck disable=SC2029,SC2087
  ssh -o BatchMode=yes "$quality_host" "exec \"\$SHELL\" -lc 'exec bash -s'" <<REMOTE
set -euo pipefail
export GOTOOLCHAIN=$GOTOOLCHAIN
clone="\$(mktemp -d)"
trap 'chmod -R u+w "\$clone"; find "\$clone" -depth -delete' EXIT
git clone --quiet https://github.com/$repository.git "\$clone/source"
cd "\$clone/source"
git checkout --quiet --detach $sha
$quality_gate
REMOTE
}
run_quality >"$work/quality.log" 2>&1 &
quality_pid=$!

phase "build"
mkdir "$dist"
"$hextapctl" release build --manifest "$manifest" --version "$version" --commit "$sha" \
  --source "$source_dir" --output "$dist"
[[ -z "$(git -C "$source_dir" status --porcelain)" ]] || die "the build changed the source tree"
cat "$dist/SHA256SUMS"

phase "native-verify"
targets="$(ruby -rjson -e 'j=JSON.parse(ARGV[0]); puts (j.is_a?(Hash) ? j.fetch("include") : j).map { |e| e.fetch("target") }' "$native_matrix")"
[[ -n "$targets" ]] || die "the native matrix is empty"
for target in $targets; do
  os="${target%-*}"
  arch="${target##*-}"
  verifier="$work/hextapctl-$target"
  (cd "$source_dir" && CGO_ENABLED=0 GOOS="$os" GOARCH="$arch" go build -trimpath -o "$verifier" ./cmd/hextapctl)
  verify=(release verify --version "$version" --commit "$sha" --execute-target "$target")
  case "$target" in
    darwin-arm64) "$verifier" "${verify[@]}" --manifest "$manifest" --dir "$dist" ;;
    darwin-amd64) arch -x86_64 "$verifier" "${verify[@]}" --manifest "$manifest" --dir "$dist" ;;
    linux-amd64 | linux-arm64)
      docker run --rm --network none --platform "linux/$arch" \
        -v "$verifier:/verify/hextapctl:ro" \
        -v "$manifest:/verify/manifest.json:ro" \
        -v "$dist:/verify/dist:ro" \
        "$container_image" /verify/hextapctl "${verify[@]}" \
        --manifest /verify/manifest.json --dir /verify/dist </dev/null
      ;;
    *) die "native target $target is not supported" ;;
  esac
  echo "verified $target"
done

phase "formula change"
git_auth clone --quiet --depth 1 "https://github.com/$tap_repository.git" "$work/tap-preview"
update_formula "$work/tap-preview"
git -C "$work/tap-preview" --no-pager diff --stat --patch
# Commit here too: a missing identity or a locked signing key must fail now, not
# after the immutable release exists.
commit_formula() {
  git -C "$1" add "Formula/$formula.rb"
  if git -C "$1" diff --cached --quiet; then
    return 0
  fi
  git -C "$1" commit --quiet -m "Update $formula to $version"
}
commit_formula "$work/tap-preview" || die "cannot commit a Formula update on this machine"

phase "quality result"
quality_status=0
wait "$quality_pid" || quality_status=$?
quality_pid=""
cat "$work/quality.log"
[[ "$quality_status" -eq 0 ]] || die "the quality gate failed"
echo "quality passed"

if [[ "$dry_run" == true ]]; then
  phase "dry run complete: no tag, release, or push was made"
  exit 0
fi

phase "tag"
if [[ -z "$tag_sha" ]]; then
  git -C "$source_dir" tag -a "$tag" -m "$tag" "$sha"
  git_auth -C "$source_dir" push --quiet origin "refs/tags/$tag"
fi
[[ "$(git_auth ls-remote "https://github.com/$repository.git" "refs/tags/$tag^{}" | cut -f 1)" == "$sha" ]] ||
  die "the remote tag does not name $sha"

# hosted_runs: "<id> <status> <conclusion>" for each release run of this tag.
hosted_runs() {
  gh api --method GET "repos/$repository/actions/workflows/hextap-release.yml/runs" \
    -f event=push -f branch="$tag" -f per_page=20 \
    --jq '.workflow_runs[] | "\(.id) \(.status) \(.conclusion // "none")"'
}
runs=""
for _ in {1..20}; do
  runs="$(hosted_runs)" || die "cannot list hosted release runs; the tag is pushed, so rerun to resume"
  [[ -z "$runs" ]] || break
  sleep 3
done
[[ -n "$runs" ]] || echo "no hosted release run started within 60 seconds"
while read -r run_id run_status _; do
  [[ -n "$run_id" && "$run_status" != completed ]] || continue
  gh run cancel "$run_id" --repo "$repository" || true
done <<<"$runs"
# A cancelled run can still be finishing a step, so wait until it has stopped.
for _ in {1..40}; do
  runs="$(hosted_runs)" || die "cannot list hosted release runs; the tag is pushed, so rerun to resume"
  awk '$2 != "completed" { active = 1 } END { exit active }' <<<"${runs:-0 completed none}" && break
  sleep 3
done
while read -r run_id run_status conclusion; do
  [[ -n "$run_id" ]] || continue
  echo "hosted release run $run_id: $run_status $conclusion"
  [[ "$run_status" == completed ]] || die "hosted release run $run_id is still active; stop it, then rerun"
  [[ "$conclusion" != success ]] || die "hosted release run $run_id already published $tag"
done <<<"$runs"

phase "release"
RELEASE_ATTESTED=false "$source_dir/scripts/publish-release.sh" "$repository" "$tag" "$dist" false
released=false
for _ in {1..20}; do
  state="$(gh release view "$tag" --repo "$repository" --json isDraft,isImmutable --jq '[.isDraft,.isImmutable] | @tsv' || true)"
  if [[ "$state" == $'false\ttrue' ]] && gh release verify "$tag" --repo "$repository"; then
    released=true
    break
  fi
  sleep 3
done
[[ "$released" == true ]] || die "$tag did not read as a published, immutable, verified release"

phase "homebrew"
tap_commit=""
for attempt in 1 2 3; do
  tap="$work/tap-$attempt"
  git_auth clone --quiet --depth 1 "https://github.com/$tap_repository.git" "$tap"
  update_formula "$tap"
  tap_base="$(git -C "$tap" rev-parse HEAD)"
  commit_formula "$tap" || die "the release is published, but the Formula commit failed; rerun to resume"
  if [[ "$(git -C "$tap" rev-parse HEAD)" == "$tap_base" ]]; then
    tap_commit="$tap_base"
    echo "the tap Formula is already current"
    break
  fi
  if git_auth -C "$tap" push --quiet origin HEAD:main; then
    tap_commit="$(git -C "$tap" rev-parse HEAD)"
    break
  fi
  sleep "$attempt"
done
[[ -n "$tap_commit" ]] || die "the release is published, but the tap push failed; rerun to resume"

phase "released $tag at $sha, tap commit $tap_commit"
echo "This release has no build provenance attestation."
echo "Prove the Formula: brew update && brew upgrade $formula && brew test $formula"
