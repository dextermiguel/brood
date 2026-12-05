#!/usr/bin/env bash
# Regression test for the publish pre-release gate: pre-release versions must
# never be publishable to the stable "latest" channel.
set -euo pipefail
script="$(cd "$(dirname "$0")/../.." && pwd)/scripts/publish-to-r2.sh"

pass=0
fail=0
expect() {
  local want="$1" version="$2" channel="$3"
  if "$script" --check-gate "$version" "$channel" >/dev/null 2>&1; then
    got=allow
  else
    got=deny
  fi
  if [[ "$got" == "$want" ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: --check-gate $version $channel => $got (want $want)" >&2
  fi
}

expect allow v0.2.0 latest
expect allow v10.20.30 latest
expect deny  v0.2.0-beta.1 latest
expect deny  v0.2.0-rc.1 latest
expect deny  v0.2.0-3-g1234abc latest
expect allow v0.2.0-beta.1 beta
expect allow v0.2.0-beta.1 nightly
expect deny  latest latest
expect deny  dev latest
expect deny  0.2.0 latest
expect allow latest nightly

# Deterministic artifact-version resolution: explicit env pins (BROOD_VERSION,
# BROOD_ARTIFACT_VERSION) must always win over git-describe of the live tree so
# a channel promotion can target an exact tag regardless of the checked-out HEAD.
expect_resolve() {
  local want="$1"; shift
  local got
  got="$(env -u BROOD_VERSION -u BROOD_ARTIFACT_VERSION "$@" "$script" --resolve-version latest)"
  if [[ "$got" == "$want" ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: resolve ($*) => $got (want $want)" >&2
  fi
}

expect_resolve v1.2.3 BROOD_VERSION=v1.2.3
expect_resolve v4.5.6 BROOD_ARTIFACT_VERSION=v4.5.6
expect_resolve v1.2.3 BROOD_VERSION=v1.2.3 BROOD_ARTIFACT_VERSION=v4.5.6

# Fail-closed archive verification: the post-publish CDN check must reject a
# missing, tampered, unlisted, or empty archive set. Verifying zero archives
# was historically a fail-open (relative $dist hidden by a chdir) — guard it.
vtmp="$(mktemp -d "${TMPDIR:-/tmp}/brood-verify-test.XXXXXX")"
trap 'chmod -R u+w "$vtmp" 2>/dev/null || true; find "$vtmp" -depth -delete 2>/dev/null || true' EXIT
printf 'alpha\n' >"$vtmp/brood-linux-amd64.zip"
printf 'beta\n'  >"$vtmp/brood-darwin-arm64.zip"
if command -v shasum >/dev/null 2>&1; then
  ( cd "$vtmp" && shasum -a 256 brood-linux-amd64.zip brood-darwin-arm64.zip ) >"$vtmp/SHA256SUMS"
else
  ( cd "$vtmp" && sha256sum brood-linux-amd64.zip brood-darwin-arm64.zip ) >"$vtmp/SHA256SUMS"
fi

expect_verify() {
  local want="$1"; shift
  local got
  if "$script" --verify-archives "$@" >/dev/null 2>&1; then got=allow; else got=deny; fi
  if [[ "$got" == "$want" ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: --verify-archives $* => $got (want $want)" >&2
  fi
}

expect_verify allow "$vtmp" "$vtmp/SHA256SUMS" brood-linux-amd64.zip brood-darwin-arm64.zip
expect_verify deny  "$vtmp" "$vtmp/SHA256SUMS"
expect_verify deny  "$vtmp" "$vtmp/SHA256SUMS" brood-linux-amd64.zip missing.zip
printf 'tampered\n' >"$vtmp/brood-linux-amd64.zip"
expect_verify deny  "$vtmp" "$vtmp/SHA256SUMS" brood-linux-amd64.zip

echo "publish-gate: ${pass} passed, ${fail} failed"
[[ "$fail" -eq 0 ]]
