#!/usr/bin/env bash
# Print the host ERTS directory for Burrito custom_erts.
# Filters OTP noise on stdout (e.g. ESOCK warnings from some images).
set -euo pipefail

if ! command -v erl >/dev/null 2>&1; then
  echo "error: erl not found" >&2
  exit 1
fi

path="$(
  erl -noshell -eval 'io:format("~s/erts-~s", [code:root_dir(), erlang:system_info(version)]), halt().' 2>/dev/null \
    | tr -d '\r' \
    | grep -Eo '/[^[:space:]]+/erts-[0-9.]+' \
    | tail -n 1
)"

if [[ -z "$path" || ! -d "$path" ]]; then
  echo "error: could not resolve host ERTS directory" >&2
  exit 1
fi

printf '%s\n' "$path"
