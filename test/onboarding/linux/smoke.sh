#!/bin/sh
set -eu

if command -v erl >/dev/null 2>&1 || command -v elixir >/dev/null 2>&1; then
  echo "clean image unexpectedly contains Erlang or Elixir" >&2
  exit 1
fi

test ! -e "$BROOD_STATE_DIR"

brood auth status --json > /tmp/auth.json
grep -q '"configured": true' /tmp/auth.json

brood daemon status > /tmp/first-status.txt
test -f "$BROOD_STATE_DIR/runtime.json"
grep -q '"endpoint":"ws://127.0.0.1:3031/socket"' "$BROOD_STATE_DIR/runtime.json"
first_pid=$(sed -n 's/.*"pid":"\([0-9][0-9]*\)".*/\1/p' "$BROOD_STATE_DIR/runtime.json")
test -n "$first_pid"

brood auth status --json > /tmp/second-auth.json
second_pid=$(sed -n 's/.*"pid":"\([0-9][0-9]*\)".*/\1/p' "$BROOD_STATE_DIR/runtime.json")
test "$first_pid" = "$second_pid"
kill -0 "$first_pid"

brood daemon stop > /tmp/stop.txt
if brood daemon status > /tmp/stopped-status.txt 2>&1; then
  echo "daemon still accepts connections after stop" >&2
  exit 1
fi

echo "Linux onboarding smoke test passed (shared daemon PID $first_pid)."
