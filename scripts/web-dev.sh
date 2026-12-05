#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"

cd "${root}/ui"
bun install --frozen-lockfile --no-progress

cd "${root}/client"
url="$(go run ./cmd/brood web)"
echo "Brood web UI: ${url}"
