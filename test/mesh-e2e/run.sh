#!/usr/bin/env bash
# Two real Brood daemons, two containers, one Docker bridge network.
#
# Proves: WebSocket peer discovery and handshake, live roster sync visible
# through Brood.agents(cross_machine: true), cross-node Brood.send by agent
# name, and the reply pushed back to the originating node - all over sockets
# between separate OS processes with separate state directories.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NETWORK="brood-mesh-e2e"
IMAGE="brood-mesh-e2e:local"
TOKEN="${BROOD_MESH_E2E_TOKEN:-$(head -c 32 /dev/urandom | base64 | tr -d '=+/' | cut -c1-43)}"
ALPHA_LOG="$(mktemp -t brood-mesh-alpha.XXXXXX.log)"
BETA_LOG="$(mktemp -t brood-mesh-beta.XXXXXX.log)"

cleanup() {
  docker rm --force node-alpha node-beta >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "== building $IMAGE"
docker build --quiet --file "$ROOT/test/mesh-e2e/Dockerfile" --tag "$IMAGE" "$ROOT"

cleanup
echo "== creating network $NETWORK"
docker network create "$NETWORK" >/dev/null

run_node() {
  local name="$1" peers="$2" script="$3"
  docker run --detach --name "$name" --hostname "$name" --network "$NETWORK" \
    --env BROOD_MESH_TOKEN="$TOKEN" \
    --env BROOD_MESH_NODE="$name" \
    --env BROOD_MESH_PEERS="$peers" \
    --volume "$ROOT/test/mesh-e2e:/e2e:ro" \
    "$IMAGE" \
    mix run /e2e/"$script" >/dev/null
}

# Each node dials the other: a mesh is symmetric, and both directions have to
# work for a reply to find its way home.
echo "== starting node-beta"
run_node node-beta "node-alpha:3032" beta.exs
echo "== starting node-alpha"
run_node node-alpha "node-beta:3032" alpha.exs

wait_for_result() {
  local name="$1" log="$2" deadline=$(( $(date +%s) + 240 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    docker logs "$name" >"$log" 2>&1 || true
    if grep -q "E2E RESULT:" "$log"; then
      return 0
    fi
    if [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = "false" ]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

status=0
for pair in "node-alpha:$ALPHA_LOG" "node-beta:$BETA_LOG"; do
  name="${pair%%:*}"
  log="${pair#*:}"
  if ! wait_for_result "$name" "$log"; then
    echo "!! $name never reported a result"
    status=1
  fi
done

for pair in "node-alpha:$ALPHA_LOG" "node-beta:$BETA_LOG"; do
  name="${pair%%:*}"
  log="${pair#*:}"
  echo
  echo "===== $name ====="
  grep -E "^E2E" "$log" || sed -n '1,80p' "$log"
  if ! grep -q "^E2E RESULT: PASS" "$log"; then
    status=1
  fi
done

echo
echo "== logs kept at $ALPHA_LOG and $BETA_LOG"
if [ "$status" -eq 0 ]; then
  echo "== mesh 2-daemon E2E: PASS"
else
  echo "== mesh 2-daemon E2E: FAIL"
fi
exit "$status"
