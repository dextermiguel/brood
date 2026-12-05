#!/usr/bin/env bash
# Build every supported Brood Agent terminal artifact concurrently from one exact
# Git commit. Each target gets its own exported source tree because the Make
# package targets intentionally clean and overwrite shared build paths.
set -euo pipefail

root="${BROOD_RELEASE_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}"
version="${1:?usage: build-all.sh <vX.Y.Z> [git-ref] [output-dir]}"
ref="${2:-$version}"
out="${3:-$root/release-dist/$version}"
make_bin="${BROOD_MAKE:-make}"

[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "error: version must be vX.Y.Z (got '$version')" >&2
  exit 1
}

commit="$(git -C "$root" rev-parse "${ref}^{commit}")"
mix_vsn="$(git -C "$root" show "${commit}:server/mix.exs" | sed -n 's/.*version: "\([^"]*\)".*/\1/p' | head -n 1)"
[[ "$version" == "v${mix_vsn}" ]] || {
  echo "error: ${version} does not match server/mix.exs version ${mix_vsn} at ${ref}" >&2
  exit 1
}

# Isolated source trees live in the repo's .tmp (gitignored, on the
# workspace disk) rather than /tmp, which is often a small tmpfs.
# BROOD_BUILD_TMP overrides the parent directory; TMPDIR is ignored
# because it is commonly /tmp.
stage_root="${BROOD_BUILD_TMP:-$root/.tmp}"
mkdir -p "$stage_root"
stage="$(mktemp -d "$stage_root/brood-release-build.XXXXXX")"
cleanup() {
  chmod -R u+w "$stage" 2>/dev/null || true
  find "$stage" -depth -delete
}
trap cleanup EXIT INT TERM

git -C "$root" archive --format=tar --output="$stage/source.tar" "$commit"
mkdir -p "$out"

platforms=(linux-amd64 macos-arm64 macos-amd64)
artifacts=(brood-linux-amd64 brood-darwin-arm64 brood-darwin-amd64)
pids=()

build_one() {
  local platform="$1"
  local artifact="$2"
  local work="$stage/$platform"
  mkdir -p "$work"
  tar -xf "$stage/source.tar" -C "$work"
  echo "[${platform}] building ${commit}" >&2
  if ! (cd "$work" && "$make_bin" "package-${platform}" "BROOD_VERSION=${version}") >"$stage/${platform}.log" 2>&1; then
    echo "[${platform}] failed; log follows" >&2
    cat "$stage/${platform}.log" >&2
    return 1
  fi
  [[ -f "$work/dist/$artifact" ]] || {
    echo "[${platform}] error: build succeeded without dist/${artifact}" >&2
    return 1
  }
  cp "$work/dist/$artifact" "$out/${artifact}.tmp"
  chmod +x "$out/${artifact}.tmp"
  mv "$out/${artifact}.tmp" "$out/$artifact"
  echo "[${platform}] complete" >&2
}

for i in "${!platforms[@]}"; do
  build_one "${platforms[$i]}" "${artifacts[$i]}" &
  pids+=("$!")
done

failed=0
for pid in "${pids[@]}"; do
  if ! wait "$pid"; then
    failed=1
  fi
done
[[ "$failed" -eq 0 ]] || exit 1

printf '%s\n' "$version" >"$out/VERSION"
printf '%s\n' "$commit" >"$out/COMMIT"
if command -v shasum >/dev/null 2>&1; then
  (cd "$out" && shasum -a 256 "${artifacts[@]}") >"$out/SHA256SUMS.local"
else
  (cd "$out" && sha256sum "${artifacts[@]}") >"$out/SHA256SUMS.local"
fi

echo "Built ${version} (${commit}) into ${out}"
