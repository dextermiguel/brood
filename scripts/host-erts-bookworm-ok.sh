#!/usr/bin/env bash
# Exit 0 when this host's glibc is old enough that a host ERTS built here
# still boots on Debian bookworm (GLIBC_2.36). Newer hosts (Ubuntu 24.04,
# Arch) must not embed their ERTS into linux-amd64 packages.
set -euo pipefail

max_ok="${BROOD_BOOKWORM_GLIBC:-2.36}"

host_glibc() {
  if [[ -n "${BROOD_FAKE_GLIBC:-}" ]]; then
    printf '%s\n' "$BROOD_FAKE_GLIBC"
    return 0
  fi
  getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $NF}'
}

# Compare only major.minor (bookworm is 2.36, not 2.36.x).
major_minor() {
  awk -F. '{printf "%d.%d\n", $1+0, $2+0}' <<<"$1"
}

version_le() {
  local left right lmaj lmin rmaj rmin
  left="$(major_minor "$1")"
  right="$(major_minor "$2")"
  IFS=. read -r lmaj lmin <<<"$left"
  IFS=. read -r rmaj rmin <<<"$right"
  if ((lmaj < rmaj)); then
    return 0
  fi
  if ((lmaj > rmaj)); then
    return 1
  fi
  ((lmin <= rmin))
}

ver="$(host_glibc)"
[[ -n "$ver" ]] || exit 1
if [[ -z "${BROOD_FAKE_GLIBC:-}" && "$(uname -s)" != "Linux" ]]; then
  exit 1
fi
version_le "$ver" "$max_ok"
