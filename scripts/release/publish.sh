#!/usr/bin/env bash
# Publish already-built Brood Agent release artifacts to R2 and promote latest.
#
# Usage:
#   scripts/release/publish.sh <vX.Y.Z> [artifact-dir]
#
# artifact-dir defaults to release-dist/<vX.Y.Z> under the repo root.
# Loads Cloudflare credentials via cloudflare-auth.sh (env, gitignored
# secrets files, or interactive zsh fallback), publishes immutable
# releases/<version>/, promotes latest pinned to that version, purges the
# CDN, and fails closed unless public verification passes.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
version="${1:?usage: publish.sh <vX.Y.Z> [artifact-dir]}"
out="${2:-$root/release-dist/$version}"

[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "error: version must be vX.Y.Z (got '$version')" >&2
  exit 1
}

[[ -d "$out" ]] || {
  echo "error: artifact dir not found: $out" >&2
  echo "       Build first: scripts/release/build-all.sh $version $version $out" >&2
  exit 1
}

for need in brood-darwin-arm64 brood-darwin-amd64 brood-linux-amd64 VERSION COMMIT; do
  [[ -f "$out/$need" ]] || {
    echo "error: missing $out/$need" >&2
    exit 1
  }
done

got_version="$(tr -d '[:space:]' <"$out/VERSION")"
got_commit="$(tr -d '[:space:]' <"$out/COMMIT")"
[[ "$got_version" == "$version" ]] || {
  echo "error: $out/VERSION is '$got_version', expected '$version'" >&2
  exit 1
}
[[ "$got_commit" =~ ^[0-9a-fA-F]{40}$ ]] || {
  echo "error: $out/COMMIT is not a 40-char sha" >&2
  exit 1
}

# shellcheck source=cloudflare-auth.sh
source "$here/cloudflare-auth.sh"
export BROOD_RELEASE_ROOT="$root"
brood_load_cloudflare_auth

echo "== publish releases/$version ($got_commit) =="
BROOD_DIST_DIR="$out" BROOD_VERSION="$version" BROOD_COMMIT="$got_commit" \
  "$root/scripts/publish-to-r2.sh"

echo "== promote latest (pinned to $version) =="
BROOD_DIST_DIR="$out" BROOD_CHANNEL=latest BROOD_ARTIFACT_VERSION="$version" \
  BROOD_COMMIT="$got_commit" "$root/scripts/publish-to-r2.sh"

if [[ "${BROOD_SKIP_INDEPENDENT_CDN_CHECK:-0}" != "1" ]]; then
  echo "== independent public CDN check =="
  base="${BROOD_BASE_URL:-https://broodagent.com}"
  cdn_version="$(curl -fsSL --max-time 30 "$base/latest/VERSION" | tr -d '[:space:]')"
  cdn_commit="$(curl -fsSL --max-time 30 "$base/latest/COMMIT" | tr -d '[:space:]')"
  [[ "$cdn_version" == "$version" ]] || {
    echo "error: public CDN latest/VERSION is '$cdn_version', expected '$version'" >&2
    exit 1
  }
  [[ "$cdn_commit" == "$got_commit" ]] || {
    echo "error: public CDN latest/COMMIT is '$cdn_commit', expected '$got_commit'" >&2
    exit 1
  }
  echo "public CDN latest/VERSION=$cdn_version COMMIT=$cdn_commit"
fi

echo
echo "LIVE $version ($got_commit)"
