#!/bin/sh
set -eu

server=/usr/local/bin/brood-server
child_pid=
stopping=0

forward_term() {
  stopping=1
  if [ -n "${child_pid}" ]; then
    kill -TERM "${child_pid}" 2>/dev/null || true
  fi
}

forward_int() {
  stopping=1
  if [ -n "${child_pid}" ]; then
    kill -INT "${child_pid}" 2>/dev/null || true
  fi
}

trap forward_term TERM
trap forward_int INT

# Fresh named volumes, tmpfs mounts, and empty bind mounts can hide directories
# prepared in the image. Recreate Burrito's XDG payload path as the non-root
# runtime user and fail before launch if the state mount is not writable.
mkdir -p "${BROOD_STATE_DIR}" "${XDG_DATA_HOME}" "${HOME}"
touch "${BROOD_STATE_DIR}/.write-test"
rm -f "${BROOD_STATE_DIR}/.write-test"

# HOME is inside the state volume so imported logins and installed CLIs
# survive an image replacement. A fresh volume has no such directory, and a
# vendor CLI that cannot write its own config fails in confusing ways later.
chmod 0700 "${HOME}" 2>/dev/null || true

if [ -z "${BROOD_GATEWAY_LISTEN:-}" ]; then
  echo "BROOD_GATEWAY_LISTEN must be set for the container gateway" >&2
  exit 64
fi

if [ -z "${BROOD_GATEWAY_TOKEN_FILE:-}" ] || [ ! -r "${BROOD_GATEWAY_TOKEN_FILE}" ]; then
  echo "BROOD_GATEWAY_TOKEN_FILE must name a readable secret file" >&2
  exit 64
fi

# Burrito boots with Elixir's CLI, so --no-halt is required for a foreground
# daemon. Exit 75 is the server's deliberate restart contract (for example,
# after a Telegram bridge lifecycle restart); all other exits reach the
# container runtime unchanged.
while :; do
  "${server}" --no-halt &
  child_pid=$!
  status=0
  wait "${child_pid}" || status=$?

  if [ "${stopping}" -eq 1 ]; then
    # A trapped signal can interrupt wait before the BEAM has fully stopped.
    wait "${child_pid}" 2>/dev/null || true
    exit 0
  fi

  child_pid=
  if [ "${status}" -eq 75 ]; then
    echo "Brood Agent daemon requested restart (exit 75)" >&2
    continue
  fi
  exit "${status}"
done
