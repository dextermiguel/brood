#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
token="$(mktemp)"
trap 'rm -f "$token"' EXIT
printf '%s\n' 'packaging-test-token-0123456789abcdef' > "$token"

(cd "$root/docker/gateway-healthcheck" && go test ./...)

BROOD_GATEWAY_TOKEN_FILE="$token" \
BROOD_PROJECT_PATH="$root" \
  docker compose -f "$root/docker-compose.gateway.yml" config --quiet

grep -Fq '"127.0.0.1:7777:7777"' "$root/docker-compose.gateway.yml"
grep -Fq 'BROOD_GATEWAY_LISTEN: 0.0.0.0:7777' "$root/docker-compose.gateway.yml"
grep -Fq 'BROOD_GATEWAY_TOKEN_FILE: /run/secrets/brood-gateway-token' "$root/docker-compose.gateway.yml"
grep -Fq 'USER 10001:10001' "$root/Dockerfile"
grep -Fq 'ca-certificates git libssl3t64 tini' "$root/Dockerfile"
grep -Fq 'ERL_CRASH_DUMP=/var/lib/brood/erl_crash.dump' "$root/Dockerfile"
grep -Fq 'CMD ["/usr/local/bin/brood-gateway-healthcheck"]' "$root/Dockerfile"

if grep -Eq -- '- "?7777:7777"?$' "$root/docker-compose.gateway.yml"; then
  echo "gateway port is not restricted to loopback" >&2
  exit 1
fi

printf '%s\n' 'container packaging checks passed'
