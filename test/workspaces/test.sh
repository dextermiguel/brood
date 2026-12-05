#!/usr/bin/env bash
# Behavioral check that this repo is a Bun workspace: root `bun install`
# links ui/ and site/ and those packages can resolve
# their own tools. Does not string-match package.json.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"

pass=0
fail=0
log="$(mktemp "${TMPDIR:-/tmp}/brood-bun-install.XXXXXX")"
trap 'rm -f "$log"' EXIT

ok() {
  pass=$((pass + 1))
}

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}

if bun install --frozen-lockfile --no-progress >"$log" 2>&1; then
  ok
else
  bad "bun install --frozen-lockfile from repo root"
  cat "$log" >&2
fi

listing="$(bun pm ls 2>/dev/null || true)"
for workspace in \
  "brood-site@workspace:site" \
  "brood-ui@workspace:ui"
do
  if printf '%s\n' "$listing" | grep -F -q "$workspace"; then
    ok
  else
    bad "bun pm ls missing $workspace"
    printf '%s\n' "$listing" >&2
  fi
done

resolve() {
  local dir="$1" specifier="$2"
  if (
    cd "$root/$dir"
    bun -e 'import(process.argv[1]).then(() => {}).catch((err) => { console.error(err); process.exit(1) })' "$specifier"
  ); then
    ok
  else
    bad "could not import $specifier from $dir/"
  fi
}

resolve ui vite
resolve ui react-markdown
resolve ui remark-gfm
resolve site astro

if [[ "$fail" -ne 0 ]]; then
  echo "workspaces: $pass passed, $fail failed" >&2
  exit 1
fi

echo "workspaces: $pass passed"
