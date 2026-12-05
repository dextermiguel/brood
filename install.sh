#!/bin/sh
# Install Brood Agent from https://broodagent.com (Cloudflare R2).
# Usage:
#   curl -fsSL https://broodagent.com/install.sh | sh
# Optional env:
#   BROOD_CHANNEL=latest|nightly   (default: latest)
#   BROOD_VERSION=v0.1.0-beta.1    (pins a release under /releases/<version>)
#   BROOD_INSTALL_DIR=~/.local/bin
#   BROOD_BASE_URL=https://broodagent.com
set -eu

base_url="${BROOD_BASE_URL:-https://broodagent.com}"
channel="${BROOD_CHANNEL:-latest}"
version="${BROOD_VERSION:-}"
install_dir="${BROOD_INSTALL_DIR:-$HOME/.local/bin}"

fail() {
  printf '%s\n' "error: $*" >&2
  exit 1
}

command -v curl >/dev/null 2>&1 || fail "curl is required"
command -v unzip >/dev/null 2>&1 || fail "unzip is required"

case "$(uname -s):$(uname -m)" in
  Darwin:arm64) platform="darwin-arm64" ;;
  Darwin:x86_64) platform="darwin-amd64" ;;
  Linux:x86_64 | Linux:amd64) platform="linux-amd64" ;;
  *) fail "unsupported platform: $(uname -s) $(uname -m)" ;;
esac

if [ -n "$version" ]; then
  prefix="${base_url}/releases/${version}"
  label="$version"
else
  prefix="${base_url}/${channel}"
  label="$channel"
fi

asset="brood-${platform}"
archive="${asset}.zip"
tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/brood-install.XXXXXX")"
trap 'rm -rf "$tmpdir"' EXIT HUP INT TERM

printf '%s\n' "Downloading Brood Agent (${label}) for ${platform}..."
curl -fsSL "${prefix}/${archive}" -o "${tmpdir}/${archive}"
curl -fsSL "${prefix}/SHA256SUMS" -o "${tmpdir}/SHA256SUMS"

checksum_cmd=""
if command -v shasum >/dev/null 2>&1; then
  checksum_cmd="shasum -a 256 -c -"
elif command -v sha256sum >/dev/null 2>&1; then
  checksum_cmd="sha256sum -c -"
else
  fail "a SHA-256 tool (shasum or sha256sum) is required"
fi

verify() {
  pattern="$1"
  line="$(grep "  ${pattern}$" "$tmpdir/SHA256SUMS" || true)"
  [ -n "$line" ] || fail "checksum manifest has no entry for ${pattern}"
  (cd "$tmpdir" && printf '%s\n' "$line" | sh -c "$checksum_cmd")
}

verify "$archive"
(cd "$tmpdir" && unzip -q "$archive")

# Archive may contain versioned or plain binary names.
bin=""
for candidate in "$asset" "brood" "brood-${label}-${platform}"; do
  if [ -f "${tmpdir}/${candidate}" ]; then
    bin="${tmpdir}/${candidate}"
    break
  fi
done
# Fallback: single non-sum executable-ish file
if [ -z "$bin" ]; then
  bin="$(find "$tmpdir" -maxdepth 1 -type f ! -name '*.zip' ! -name 'SHA256SUMS' | head -n 1)"
fi
[ -n "$bin" ] && [ -f "$bin" ] || fail "archive did not contain a Brood Agent binary"

if grep -q "  $(basename "$bin")$" "$tmpdir/SHA256SUMS" 2>/dev/null; then
  verify "$(basename "$bin")"
fi

mkdir -p "$install_dir"
install -m 755 "$bin" "${install_dir}/brood"
printf '%s\n' "Installed Brood Agent (${label}) to ${install_dir}/brood"

case ":${PATH}:" in
  *":${install_dir}:"*) ;;
  *) printf '%s\n' "Add ${install_dir} to PATH, then run: brood --help" ;;
esac
