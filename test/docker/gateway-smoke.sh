#!/usr/bin/env bash
# Build the final image, test its own authenticated healthcheck, then cross the
# published host/container boundary with the native terminal client.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
image="${BROOD_GATEWAY_SMOKE_IMAGE:-brood-gateway-smoke:local}"
name="brood-gateway-smoke-$$"
volume="${name}-state"
temp="$(mktemp -d)"

cleanup() {
  docker stop --time 5 "$name" >/dev/null 2>&1 || true
  docker rm "$name" >/dev/null 2>&1 || true
  docker volume rm "$volume" >/dev/null 2>&1 || true
  rm -f "$temp/token" "$temp/wrong-token"
  rmdir "$temp/workspace" "$temp/host-state" "$temp" 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$temp/workspace" "$temp/host-state"
printf '%s\n' 'smoke-correct-token-0123456789abcdef' > "$temp/token"
printf '%s\n' 'smoke-wrong-token-0123456789abcdef00' > "$temp/wrong-token"
# These values are disposable. Readability by UID 10001 models the ownership
# metadata declared on the Compose secret.
chmod 0444 "$temp/token" "$temp/wrong-token"

docker build --tag "$image" "$root"
docker volume create "$volume" >/dev/null
docker run --detach --name "$name" \
  --publish 127.0.0.1::7777 \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid,nodev,mode=1777 \
  --mount "type=volume,src=$volume,dst=/var/lib/brood" \
  --env BROOD_GATEWAY_LISTEN=0.0.0.0:7777 \
  --env BROOD_GATEWAY_TOKEN_FILE=/run/secrets/brood-gateway-token \
  --mount "type=bind,src=$temp/token,dst=/run/secrets/brood-gateway-token,readonly" \
  "$image" >/dev/null

for _ in $(seq 1 60); do
  status="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$name")"
  case "$status" in
    healthy) break ;;
    unhealthy)
      docker logs "$name" >&2
      exit 1
      ;;
  esac
  sleep 1
done

if [ "$(docker inspect --format '{{.State.Health.Status}}' "$name")" != healthy ]; then
  docker logs "$name" >&2
  echo "gateway did not become healthy" >&2
  exit 1
fi

# Exercise the probe shipped in the final image against the container network.
docker run --rm --network "container:$name" \
  --entrypoint /usr/local/bin/brood-gateway-healthcheck \
  --env BROOD_GATEWAY_ADDRESS=ws://127.0.0.1:7777/socket \
  --env BROOD_GATEWAY_TOKEN_FILE=/run/secrets/brood-gateway-token \
  --mount "type=bind,src=$temp/token,dst=/run/secrets/brood-gateway-token,readonly" \
  "$image"

if docker run --rm --network "container:$name" \
  --entrypoint /usr/local/bin/brood-gateway-healthcheck \
  --env BROOD_GATEWAY_ADDRESS=ws://127.0.0.1:7777/socket \
  --env BROOD_GATEWAY_TOKEN_FILE=/run/secrets/brood-gateway-token \
  --mount "type=bind,src=$temp/wrong-token,dst=/run/secrets/brood-gateway-token,readonly" \
  "$image"; then
  echo "wrong token unexpectedly passed the image healthcheck" >&2
  exit 1
fi

# Exercise the actual host-native terminal over the ephemeral loopback port.
host_address="$(docker port "$name" 7777/tcp)"
host_port="${host_address##*:}"
if [ -z "$host_port" ] || ! [[ "$host_port" =~ ^[0-9]+$ ]]; then
  echo "could not resolve the ephemeral host gateway port: $host_address" >&2
  exit 1
fi

(
  cd "$root/client"
  BROOD_STATE_DIR="$temp/host-state" \
  BROOD_GATEWAY_ADDRESS="ws://127.0.0.1:$host_port/socket" \
  BROOD_GATEWAY_TOKEN_FILE="$temp/token" \
    go run ./cmd/brood daemon status
)

if (
  cd "$root/client"
  BROOD_STATE_DIR="$temp/host-state" \
  BROOD_GATEWAY_ADDRESS="ws://127.0.0.1:$host_port/socket" \
  BROOD_GATEWAY_TOKEN_FILE="$temp/wrong-token" \
    go run ./cmd/brood daemon status
); then
  echo "native host client unexpectedly accepted the wrong gateway token" >&2
  exit 1
fi

printf '%s\n' 'authenticated native-client/container gateway smoke test passed'
