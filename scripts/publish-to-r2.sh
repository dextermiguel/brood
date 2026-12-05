#!/usr/bin/env bash
# Package dist/brood-* binaries and upload to Cloudflare R2 (brood-releases).
# Auth: CLOUDFLARE_API_TOKEN (Brood Agent deploy key / scoped API Token), or legacy CLOUDFLARE_EMAIL + CLOUDFLARE_API_KEY.
# Usage:
#   scripts/publish-to-r2.sh
#   BROOD_CHANNEL=nightly scripts/publish-to-r2.sh
#   BROOD_VERSION=v0.1.0-beta.1 scripts/publish-to-r2.sh
#
# Uploads only binaries present in dist/, and merges SHA256SUMS with any
# existing remote manifest so a linux-only builder does not drop mac assets.
set -euo pipefail

# Pre-release gate: versions with a pre-release/dev suffix (v1.2.3-beta.1,
# v1.2.3-rc.1, git-describe v1.2.3-4-gabc...) must never reach the stable
# "latest" channel; they may only go to releases/<v>/ or a non-stable channel.
gate_stable_channel() {
  local artifact_version="$1" channel="$2"
  if [[ "$channel" != "latest" ]]; then
    return 0
  fi
  if [[ "$artifact_version" == *-* ]]; then
    echo "error: pre-release version '${artifact_version}' may not be published to the stable 'latest' channel." >&2
    echo "       Use BROOD_VERSION=${artifact_version} (publishes only releases/${artifact_version}/) or BROOD_CHANNEL=beta." >&2
    return 1
  fi
  if [[ ! "$artifact_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: '${artifact_version}' is not a release version (vX.Y.Z); refusing to publish it as latest/VERSION." >&2
    echo "       This happens when git describe finds no tag (label fallback). Tag the release or set BROOD_VERSION." >&2
    return 1
  fi
  return 0
}

if [[ "${1:-}" == "--check-gate" ]]; then
  gate_stable_channel "${2:?usage: --check-gate <version> <channel>}" "${3:?usage: --check-gate <version> <channel>}"
  exit $?
fi

# Resolve the artifact version deterministically: an explicit BROOD_VERSION
# (pinned publish) or BROOD_ARTIFACT_VERSION (e.g. a channel promotion pinned
# to a tag) always wins over git-describe of the live tree, which varies with
# the checked-out commit. The stable-channel gate still applies to the result.
resolve_artifact_version() {
  local r="$1" lbl="$2" v
  v="${BROOD_VERSION:-${BROOD_ARTIFACT_VERSION:-}}"
  if [[ -z "$v" ]] && command -v git >/dev/null 2>&1; then
    v="$(git -C "$r" describe --tags 2>/dev/null || true)"
  fi
  [[ -n "$v" ]] || v="$lbl"
  printf '%s' "$v"
}

if [[ "${1:-}" == "--resolve-version" ]]; then
  _r="$(cd "$(dirname "$0")/.." && pwd)"
  printf '%s\n' "$(resolve_artifact_version "$_r" "${2:?usage: --resolve-version <label>}")"
  exit 0
fi

# Fail-closed archive verification: every named archive must be present in <dir>
# AND listed with a matching checksum in <sums-file>. Verifying zero archives is
# an error, so a chdir that hides relative paths can never masquerade as success.
verify_archives_dir() {
  local dir="$1" sums="$2"
  shift 2
  [[ -f "$sums" ]] || { echo "error: checksums file '$sums' is missing" >&2; return 1; }
  [[ "$#" -gt 0 ]] || { echo "error: no archives named for verification" >&2; return 1; }
  local checker name line n=0
  if command -v shasum >/dev/null 2>&1; then
    checker=(shasum -a 256 -c -)
  else
    checker=(sha256sum -c -)
  fi
  for name in "$@"; do
    [[ -f "$dir/$name" ]] || { echo "error: '$name' not downloaded for verification" >&2; return 1; }
    line="$(awk -v n="$name" '$2 == n {print; hit=1} END {exit hit ? 0 : 3}' "$sums")" \
      || { echo "error: '$name' not listed in $sums" >&2; return 1; }
    ( cd "$dir" && printf '%s\n' "$line" | "${checker[@]}" >/dev/null ) \
      || { echo "error: checksum mismatch for '$name'" >&2; return 1; }
    n=$((n + 1))
  done
  echo "verified ${n} archive(s)"
}

if [[ "${1:-}" == "--verify-archives" ]]; then
  shift
  verify_archives_dir "$@"
  exit $?
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
dist="${BROOD_DIST_DIR:-$root/dist}"
channel="${BROOD_CHANNEL:-latest}"
version="${BROOD_VERSION:-}"
bucket="${BROOD_R2_BUCKET:-brood-releases}"
upload_install="${BROOD_UPLOAD_INSTALL_SH:-1}"
base_url="${BROOD_BASE_URL:-https://broodagent.com}"

if [[ -n "$version" ]]; then
  prefix="releases/${version}"
  label="$version"
else
  prefix="$channel"
  label="$channel"
fi

# Resolve the artifact version up front: prefer an explicit BROOD_VERSION,
# then git describe, then the label. Gate the stable channel before any
# tooling or credential checks so misuse fails fast.
artifact_version="$(resolve_artifact_version "$root" "$label")"
if [[ -z "$version" ]]; then
  gate_stable_channel "$artifact_version" "$channel"
fi

# Release/version drift guard: a pinned publish must agree with the server's
# compiled-in version (mix.exs), which /update and /version report. Pre-release
# suffixes on the tag are allowed (v0.3.0-beta.1 vs mix 0.3.0).
if [[ -n "$version" && -f "$root/server/mix.exs" ]]; then
  mix_vsn="$(sed -n 's/.*version: "\([^"]*\)".*/\1/p' "$root/server/mix.exs" | head -n 1)"
  if [[ -n "$mix_vsn" && "$version" != "v${mix_vsn}" && "$version" != "v${mix_vsn}-"* ]]; then
    echo "error: BROOD_VERSION ${version} does not match server/mix.exs version ${mix_vsn}." >&2
    echo "       Bump server/mix.exs (and commit) so /update and /version report the released version." >&2
    exit 1
  fi
fi

if [[ "${1:-}" != "--check-gate" ]]; then
  # Auto-load working Cloudflare credentials (env, gitignored secrets, zsh).
  # BROOD_CF_SKIP_AUTOLOAD=1 disables this for tests / constrained environments.
  if [[ "${BROOD_CF_SKIP_AUTOLOAD:-0}" != "1" && -f "$root/scripts/release/cloudflare-auth.sh" ]]; then
    # shellcheck disable=SC1091
    source "$root/scripts/release/cloudflare-auth.sh"
    export BROOD_RELEASE_ROOT="$root"
    brood_load_cloudflare_auth || exit 1
  fi
fi

command -v wrangler >/dev/null 2>&1 || {
  echo "error: wrangler is required (npm i -g wrangler / bun i -g wrangler)" >&2
  exit 1
}
command -v zip >/dev/null 2>&1 || { echo "error: zip is required" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "error: curl is required" >&2; exit 1; }

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" && -z "${CLOUDFLARE_API_KEY:-}" ]]; then
  echo "error: set CLOUDFLARE_API_TOKEN (deploy key) or CLOUDFLARE_API_KEY (+ CLOUDFLARE_EMAIL)" >&2
  exit 1
fi
if [[ -n "${CLOUDFLARE_API_KEY:-}" && -z "${CLOUDFLARE_API_TOKEN:-}" && -z "${CLOUDFLARE_EMAIL:-}" ]]; then
  echo "error: CLOUDFLARE_EMAIL is required with CLOUDFLARE_API_KEY" >&2
  exit 1
fi

stage="$(mktemp -d "${TMPDIR:-/tmp}/brood-publish.XXXXXX")"
cleanup() { rm -rf "$stage"; }
trap cleanup EXIT

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

# Seed checksums from the live channel so partial publishes merge cleanly.
: >"$stage/SHA256SUMS"
if curl -fsSL "${base_url}/${prefix}/SHA256SUMS" -o "$stage/SHA256SUMS.remote" 2>/dev/null; then
  cp "$stage/SHA256SUMS.remote" "$stage/SHA256SUMS"
  rm -f "$stage/SHA256SUMS.remote"
fi

shopt -s nullglob
bins=(
  "$dist"/brood-darwin-arm64 "$dist"/brood-darwin-amd64 "$dist"/brood-linux-amd64
)
found=0

for bin in "${bins[@]}"; do
  [[ -f "$bin" ]] || continue
  found=1
  base="$(basename "$bin")"
  chmod +x "$bin"
  cp "$bin" "$stage/$base"
  (cd "$stage" && zip -9 -q "${base}.zip" "$base")

  # Drop prior lines for this platform, then append fresh hashes.
  if [[ -f "$stage/SHA256SUMS" ]]; then
    grep -v "  ${base}$" "$stage/SHA256SUMS" | grep -v "  ${base}.zip$" >"$stage/SHA256SUMS.next" || true
    mv "$stage/SHA256SUMS.next" "$stage/SHA256SUMS"
  fi
  printf '%s  %s\n' "$(sha256_file "$stage/$base")" "$base" >>"$stage/SHA256SUMS"
  printf '%s  %s\n' "$(sha256_file "$stage/${base}.zip")" "${base}.zip" >>"$stage/SHA256SUMS"
done

[[ "$found" -eq 1 ]] || {
  echo "error: no binaries in $dist (expected brood-<platform> for darwin-arm64, darwin-amd64, linux-amd64)" >&2
  exit 1
}

# Stable sort for readable diffs.
if command -v sort >/dev/null 2>&1; then
  sort -k2,2 "$stage/SHA256SUMS" -o "$stage/SHA256SUMS"
fi

# VERSION carries the artifact version consumed by the server's /update
# check (resolved and gated at the top of this script).
printf '%s\n' "$artifact_version" >"$stage/VERSION"
printf '%s\n' "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" >"$stage/PUBLISHED_AT"
commit="${BROOD_COMMIT:-}"
if [[ -z "$commit" && -f "$root/.brood-source-commit" ]]; then
  commit="$(tr -d '[:space:]' <"$root/.brood-source-commit")"
elif [[ -z "$commit" ]] && command -v git >/dev/null 2>&1 && git -C "$root" rev-parse HEAD >/dev/null 2>&1; then
  commit="$(git -C "$root" rev-parse HEAD)"
fi
if [[ ! "$commit" =~ ^[0-9a-fA-F]{40}$ ]]; then
  echo "error: source commit is unavailable or invalid; set BROOD_COMMIT" >&2
  exit 1
fi
printf '%s\n' "$commit" >"$stage/COMMIT"

put() {
  local key="$1" file="$2" ct="${3:-}"
  local args=(r2 object put "${bucket}/${key}" --file "$file" --remote)
  if [[ -n "$ct" ]]; then
    args+=(--content-type "$ct")
  fi
  echo "put s3://${bucket}/${key}"
  wrangler "${args[@]}"
}

echo "Publishing Brood Agent ${label} -> r2://${bucket}/${prefix}/"
while IFS= read -r -d '' f; do
  rel="$(basename "$f")"
  # Do not upload unpacked binaries — zip + sums only (plus metadata).
  case "$rel" in
    brood-darwin-*|brood-linux-*)
      [[ "$rel" == *.zip ]] || continue
      ;;
  esac
  ct=""
  case "$rel" in
    *.zip) ct="application/zip" ;;
    SHA256SUMS|VERSION|COMMIT|PUBLISHED_AT) ct="text/plain; charset=utf-8" ;;
  esac
  put "${prefix}/${rel}" "$f" "$ct"
done < <(find "$stage" -type f -print0)

if [[ "$upload_install" == "1" && -f "$root/install.sh" ]]; then
  put "install.sh" "$root/install.sh" "text/plain; charset=utf-8"
fi

# Channel publishes must not announce success while the CDN can still serve a
# stale archive against the fresh manifest (/update fails closed on that skew).
# Purge the edge cache when credentials allow, then verify every uploaded
# archive through the public CDN. Skip with BROOD_SKIP_CDN_VERIFY=1 (tests).
if [[ -z "$version" && "${BROOD_SKIP_CDN_VERIFY:-0}" != "1" ]]; then
  if [[ -n "${CLOUDFLARE_API_KEY:-}" && -n "${CLOUDFLARE_EMAIL:-}" ]]; then
    zone_json="$(curl -sS -H "X-Auth-Email: ${CLOUDFLARE_EMAIL}" -H "X-Auth-Key: ${CLOUDFLARE_API_KEY}" \
      "https://api.cloudflare.com/client/v4/zones?name=${BROOD_CDN_ZONE:-broodagent.com}&status=active" || true)"
    zone_id="$(printf '%s' "$zone_json" | sed -n 's/.*"result":\[{"id":"\([a-f0-9]\{32\}\)".*/\1/p')"
    if [[ -n "$zone_id" ]]; then
      purge_files="["
      for bin in "${bins[@]}"; do
        [[ -f "$bin" ]] || continue
        purge_files+="\"${base_url}/${prefix}/$(basename "$bin").zip\","
      done
      purge_files+="\"${base_url}/${prefix}/SHA256SUMS\",\"${base_url}/${prefix}/VERSION\",\"${base_url}/${prefix}/COMMIT\"]"
      purge_ok="$(curl -sS -X POST -H "X-Auth-Email: ${CLOUDFLARE_EMAIL}" -H "X-Auth-Key: ${CLOUDFLARE_API_KEY}" \
        -H "Content-Type: application/json" --data "{\"files\":${purge_files}}" \
        "https://api.cloudflare.com/client/v4/zones/${zone_id}/purge_cache" | grep -o '"success":true' || true)"
      if [[ -n "$purge_ok" ]]; then
        echo "Purged CDN cache for ${prefix}/"
      else
        echo "warning: CDN purge failed; verification below must still pass" >&2
      fi
    else
      echo "warning: could not resolve CDN zone; skipping purge (verification below must still pass)" >&2
    fi
  else
    echo "warning: no Cloudflare purge credentials; relying on CDN verification below" >&2
  fi

  # Resolve the archive names here, where $dist still points at the artifacts:
  # the subshell below chdirs, so a relative $dist would not resolve there — the
  # historical fail-open bug that downloaded and verified nothing yet "passed".
  verify_names=()
  for bin in "${bins[@]}"; do
    [[ -f "$bin" ]] || continue
    verify_names+=("$(basename "$bin").zip")
  done

  verify_dir="$(mktemp -d "${TMPDIR:-/tmp}/brood-cdn-verify.XXXXXX")"
  (
    cd "$verify_dir"
    curl -fsSLO "${base_url}/${prefix}/SHA256SUMS"
    # curl -f fails closed if any expected archive is missing from the CDN.
    for name in "${verify_names[@]}"; do
      curl -fsSLO "${base_url}/${prefix}/${name}"
    done
    # Fail closed unless every expected archive is present and matches.
    verify_archives_dir "$verify_dir" "$verify_dir/SHA256SUMS" "${verify_names[@]}"
    cdn_version="$(curl -fsSL "${base_url}/${prefix}/VERSION")"
    if [[ "$cdn_version" != "$artifact_version" ]]; then
      echo "error: CDN ${prefix}/VERSION is '${cdn_version}', expected '${artifact_version}'" >&2
      exit 1
    fi
    echo "CDN verification passed for ${prefix}/ (${cdn_version})"
  )
  verify_status=$?
  rm -f "$verify_dir"/SHA256SUMS "$verify_dir"/brood-*.zip
  rmdir "$verify_dir" 2>/dev/null || true
  if [[ "$verify_status" -ne 0 ]]; then
    echo "error: post-publish CDN verification FAILED; do not announce this release as live" >&2
    exit "$verify_status"
  fi
fi

echo "Done. Install with:"
echo "  curl -fsSL https://broodagent.com/install.sh | sh"
if [[ -n "$version" ]]; then
  echo "  BROOD_VERSION=${version} curl -fsSL https://broodagent.com/install.sh | sh"
else
  echo "  BROOD_CHANNEL=${channel} curl -fsSL https://broodagent.com/install.sh | sh"
fi
