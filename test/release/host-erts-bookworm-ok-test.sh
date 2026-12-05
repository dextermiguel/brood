#!/usr/bin/env bash
# Behavioral test for scripts/host-erts-bookworm-ok.sh: bookworm-or-older
# glibc is accepted, newer hosts are rejected.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
script="$root/scripts/host-erts-bookworm-ok.sh"
[ -x "$script" ] || { echo "missing $script" >&2; exit 1; }

fail() { echo "FAIL: $*" >&2; exit 1; }

expect_ok() {
  local ver="$1"
  if ! BROOD_FAKE_GLIBC="$ver" "$script"; then
    fail "expected $ver to be accepted"
  fi
}

expect_no() {
  local ver="$1"
  if BROOD_FAKE_GLIBC="$ver" "$script"; then
    fail "expected $ver to be rejected"
  fi
}

expect_ok 2.36
expect_ok 2.35
expect_ok 2.31
expect_ok 2.36.1
expect_no 2.38
expect_no 2.39
expect_no 2.43
expect_no 3.0

echo "ok: host-erts-bookworm-ok.sh accepts <= 2.36 and rejects newer glibc"
