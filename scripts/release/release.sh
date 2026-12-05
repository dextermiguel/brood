#!/usr/bin/env bash
# Deterministic Brood Agent release driver: one command turns a release tag into
# verified, reproducible multi-platform artifacts and (optionally) an R2
# publication. Every step fails closed, and nothing depends on the state of the
# working tree — sources come from `git archive` of an exact commit.
#
# Usage:
#   scripts/release/release.sh <vX.Y.Z> [git-ref]
#   PUBLISH=1 scripts/release/release.sh <vX.Y.Z> [git-ref]
#
# Steps:
#   1. Validate the version and resolve the exact commit for the ref
#      (default ref: the tag itself).
#   2. Confirm server/mix.exs at that commit is X.Y.Z (tag/version agreement).
#   3. Build linux-amd64, macos-arm64, macos-amd64 in parallel, isolated, into
#      release-dist/<version>/ (scripts/release/build-all.sh).
#   4. With PUBLISH=1: publish releases/<version>/, then promote the stable
#      "latest" channel pinned to <version> via scripts/publish-to-r2.sh, which
#      purges the CDN and re-verifies every archive.
#
# Building needs only Go/Zig/xz. Publishing additionally needs wrangler auth and
# Cloudflare credentials via scripts/release/cloudflare-auth.sh (env,
# gitignored .env.secrets, or interactive zsh fallback).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
version="${1:?usage: release.sh <vX.Y.Z> [git-ref]}"
ref="${2:-$version}"

[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "error: version must be vX.Y.Z (got '$version')" >&2
  exit 1
}

commit="$(git -C "$root" rev-parse "${ref}^{commit}")"
mix_vsn="$(git -C "$root" show "${commit}:server/mix.exs" \
  | sed -n 's/.*version: "\([^"]*\)".*/\1/p' | head -n 1)"
[[ "$version" == "v${mix_vsn}" ]] || {
  echo "error: ${version} does not match server/mix.exs version ${mix_vsn} at ${ref}" >&2
  exit 1
}

out="$root/release-dist/$version"
echo "== build $version ($commit) =="
"$here/build-all.sh" "$version" "$commit" "$out"

if [[ "${PUBLISH:-0}" != "1" ]]; then
  echo
  echo "Built $version into $out"
  echo "Publish with: PUBLISH=1 $0 $version $ref"
  exit 0
fi

echo "== publish $version =="
"$here/publish.sh" "$version" "$out"

echo
echo "Released $version ($commit)"
