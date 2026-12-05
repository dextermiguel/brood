#!/usr/bin/env bash
# Regression test for scripts/release/build-all.sh.
#
# Uses a stub `make` (BROOD_MAKE) and a fixture git repo (BROOD_RELEASE_ROOT)
# so it exercises the driver's isolation, failure propagation, artifact
# collection, and version-mismatch guard without running real, multi-minute
# platform builds.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
script="$root/scripts/release/build-all.sh"
[ -f "$script" ] || { echo "missing $script" >&2; exit 1; }

fail() { echo "FAIL: $*" >&2; exit 1; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/brood-build-all-test.XXXXXX")"
cleanup() { chmod -R u+w "$tmp" 2>/dev/null || true; find "$tmp" -depth -delete 2>/dev/null || true; }
trap cleanup EXIT INT TERM

# --- fixture repo: one commit, server/mix.exs pinned to 9.9.9 ---
repo="$tmp/repo"
mkdir -p "$repo/server"
cat >"$repo/server/mix.exs" <<'MIX'
defmodule Fixture.MixProject do
  use Mix.Project
  def project, do: [app: :fixture, version: "9.9.9"]
end
MIX
git -C "$repo" init -q
git -C "$repo" config user.email t@example.com
git -C "$repo" config user.name test
git -C "$repo" add -A
git -C "$repo" commit -qm fixture

# --- stub make: records CWD, honors injected failures, emits dist/<artifact> ---
stubdir="$tmp/bin"
mkdir -p "$stubdir"
cat >"$stubdir/make" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
target="$1"
case "$target" in
  package-linux-amd64) artifact=brood-linux-amd64 ;;
  package-macos-arm64) artifact=brood-darwin-arm64 ;;
  package-macos-amd64) artifact=brood-darwin-amd64 ;;
  *) echo "stub: unknown target $target" >&2; exit 2 ;;
esac
mkdir -p "$RECORD_DIR"
pwd >"$RECORD_DIR/$target.cwd"
case " ${FAIL_TARGETS:-} " in
  *" $target "*) echo "stub: forced failure for $target" >&2; exit 1 ;;
esac
mkdir -p dist
printf 'binary for %s\n' "$artifact" >"dist/$artifact"
STUB
chmod +x "$stubdir/make"

# --- 1: happy path collects every artifact + metadata ---
out1="$tmp/out1"
# TMPDIR=/tmp must not pull staging off the repo disk.
RECORD_DIR="$tmp/rec1" BROOD_RELEASE_ROOT="$repo" BROOD_MAKE="$stubdir/make" \
  TMPDIR=/tmp bash "$script" v9.9.9 HEAD "$out1" >/dev/null
for a in brood-linux-amd64 brood-darwin-arm64 brood-darwin-amd64 VERSION COMMIT SHA256SUMS.local; do
  [ -f "$out1/$a" ] || fail "happy path missing $a"
done
[ "$(cat "$out1/VERSION")" = v9.9.9 ] || fail "VERSION not v9.9.9"
grep -q brood-linux-amd64 "$out1/SHA256SUMS.local" || fail "SHA256SUMS.local incomplete"

# --- 2: isolation — each platform builds in its own working directory ---
c1="$(cat "$tmp/rec1/package-linux-amd64.cwd")"
c2="$(cat "$tmp/rec1/package-macos-arm64.cwd")"
c3="$(cat "$tmp/rec1/package-macos-amd64.cwd")"
{ [ "$c1" != "$c2" ] && [ "$c1" != "$c3" ] && [ "$c2" != "$c3" ]; } \
  || fail "platform builds shared a working directory ($c1 $c2 $c3)"

# Staging is under the repo's .tmp, not /tmp — even when TMPDIR points at /tmp.
case "$c1" in
  "$repo/.tmp/"*) ;;
  *) fail "linux-amd64 build cwd $c1 is not under $repo/.tmp" ;;
esac

# --- 3: version-mismatch guard rejects a wrong version ---
if RECORD_DIR="$tmp/rec2" BROOD_RELEASE_ROOT="$repo" BROOD_MAKE="$stubdir/make" \
   bash "$script" v1.2.3 HEAD "$tmp/out2" >/dev/null 2>&1; then
  fail "version mismatch was not rejected"
fi

# --- 4: one failing platform fails the whole build; no VERSION is written ---
out3="$tmp/out3"
if FAIL_TARGETS="package-macos-amd64" RECORD_DIR="$tmp/rec3" \
   BROOD_RELEASE_ROOT="$repo" BROOD_MAKE="$stubdir/make" \
   bash "$script" v9.9.9 HEAD "$out3" >/dev/null 2>&1; then
  fail "a failing platform did not fail the build"
fi
[ ! -f "$out3/VERSION" ] || fail "VERSION written despite a failed platform"

echo "ok: build-all.sh isolation, artifact collection, version guard, failure propagation"
