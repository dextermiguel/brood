#!/usr/bin/env bash
# Load Cloudflare credentials for Brood Agent R2 publish without printing secrets.
#
# Preferred credential (release / Dokploy deploy):
#   CLOUDFLARE_API_TOKEN  — scoped Cloudflare API Token used as the Brood Agent deploy key
#   Aliases: CLOUDFLARE_DEPLOY_KEY, CLOUDFLARE_DEPLOY_TOKEN  (normalized → API_TOKEN)
#
# Legacy fallback (account Global API Key — avoid for shared deploy hosts):
#   CLOUDFLARE_EMAIL + CLOUDFLARE_API_KEY
#   Aliases for the key: CLOUDFLARE_GLOBAL_API_KEY, CLOUDFLARE_GLOBAL_KEY
#
# Prefer, in order:
#   1. Credentials already valid in the environment
#   2. Project secrets files (gitignored): .env.secrets, .envrc.secrets, .env.local
#   3. User secrets files: $BROOD_RELEASE_ENV, ~/.config/brood/release.env,
#      ~/.brood/release.env, $BROOD_STATE_DIR/release.env
#   4. Interactive zsh (sources ~/.zshrc) — last resort for daemon/REPL hosts
#      whose non-interactive env is stale or incomplete
#
# Usage (from other scripts):
#   # shellcheck source=cloudflare-auth.sh
#   source "$(dirname "$0")/cloudflare-auth.sh"
#   brood_load_cloudflare_auth || exit 1
#
# Standalone:
#   scripts/release/cloudflare-auth.sh            # load + verify, exit status only
#   scripts/release/cloudflare-auth.sh --print-status
set -euo pipefail

brood_cf_auth_status() {
  local email_set=0 key_set=0 token_set=0
  [[ -n "${CLOUDFLARE_EMAIL:-}" ]] && email_set=1
  [[ -n "${CLOUDFLARE_API_KEY:-}" ]] && key_set=1
  [[ -n "${CLOUDFLARE_API_TOKEN:-}" ]] && token_set=1
  if [[ "$token_set" -eq 1 ]]; then
    echo "cloudflare_auth=deploy_token email_set=$email_set key_set=$key_set"
    return 0
  fi
  if [[ "$key_set" -eq 1 && "$email_set" -eq 1 ]]; then
    echo "cloudflare_auth=global_api_key email_set=1 key_set=1"
    return 0
  fi
  echo "cloudflare_auth=missing email_set=$email_set key_set=$key_set token_set=$token_set"
  return 1
}

brood_cf_have_complete_pair() {
  [[ -n "${CLOUDFLARE_API_TOKEN:-}" ]] && return 0
  [[ -n "${CLOUDFLARE_API_KEY:-}" && -n "${CLOUDFLARE_EMAIL:-}" ]] && return 0
  return 1
}

# Normalize deploy-key and Global-Key aliases onto the Cloudflare-standard names
# the publish scripts and wrangler already understand.
brood_cf_normalize_aliases() {
  # Deploy key / deploy token → CLOUDFLARE_API_TOKEN (Bearer)
  if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
    if [[ -n "${CLOUDFLARE_DEPLOY_KEY:-}" ]]; then
      export CLOUDFLARE_API_TOKEN="${CLOUDFLARE_DEPLOY_KEY}"
    elif [[ -n "${CLOUDFLARE_DEPLOY_TOKEN:-}" ]]; then
      export CLOUDFLARE_API_TOKEN="${CLOUDFLARE_DEPLOY_TOKEN}"
    fi
  fi

  # Legacy Global API Key aliases → CLOUDFLARE_API_KEY (X-Auth-Key)
  if [[ -z "${CLOUDFLARE_API_KEY:-}" ]]; then
    if [[ -n "${CLOUDFLARE_GLOBAL_API_KEY:-}" ]]; then
      export CLOUDFLARE_API_KEY="${CLOUDFLARE_GLOBAL_API_KEY}"
    elif [[ -n "${CLOUDFLARE_GLOBAL_KEY:-}" ]]; then
      export CLOUDFLARE_API_KEY="${CLOUDFLARE_GLOBAL_KEY}"
    fi
  fi
}

# Parse only CLOUDFLARE_* assignments from a dotenv-style file. Never echoes values.
brood_cf_load_env_file() {
  local file="$1" line key val
  [[ -f "$file" && -r "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == export\ * ]] && line="${line#export }"
    case "$line" in
      CLOUDFLARE_EMAIL=*|CLOUDFLARE_API_KEY=*|CLOUDFLARE_API_TOKEN=*|\
      CLOUDFLARE_DEPLOY_KEY=*|CLOUDFLARE_DEPLOY_TOKEN=*|\
      CLOUDFLARE_GLOBAL_API_KEY=*|CLOUDFLARE_GLOBAL_KEY=*) ;;
      *) continue ;;
    esac
    key="${line%%=*}"
    val="${line#*=}"
    if [[ "$val" == \"*\" && "$val" == *\" ]]; then
      val="${val:1:${#val}-2}"
    elif [[ "$val" == \'*\' && "$val" == *\' ]]; then
      val="${val:1:${#val}-2}"
    fi
    export "$key=$val"
  done <"$file"
  brood_cf_normalize_aliases
  return 0
}

brood_cf_candidate_files() {
  local root="${BROOD_RELEASE_ROOT:-}"
  if [[ -z "$root" ]]; then
    root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  fi
  local state="${BROOD_STATE_DIR:-${BROOD_HOME:-$HOME/.brood}}"
  local f
  for f in \
    "${BROOD_RELEASE_ENV:-}" \
    "$root/.env.secrets" \
    "$root/.envrc.secrets" \
    "$root/.env.local" \
    "$HOME/.config/brood/release.env" \
    "$HOME/.config/brood/global-api-key.env" \
    "$HOME/.brood/release.env" \
    "$state/release.env"
  do
    [[ -n "$f" && -f "$f" ]] && printf '%s\n' "$f"
  done
}

# Verify loaded credentials against Cloudflare without printing secrets.
brood_cf_verify_auth() {
  local code tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/brood-cf-auth.XXXXXX")"
  if [[ -n "${CLOUDFLARE_API_TOKEN:-}" ]]; then
    code="$(curl -sS -o "$tmp" -w '%{http_code}' \
      -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
      https://api.cloudflare.com/client/v4/user/tokens/verify 2>/dev/null || echo 000)"
  elif [[ -n "${CLOUDFLARE_API_KEY:-}" && -n "${CLOUDFLARE_EMAIL:-}" ]]; then
    code="$(curl -sS -o "$tmp" -w '%{http_code}' \
      -H "X-Auth-Email: ${CLOUDFLARE_EMAIL}" \
      -H "X-Auth-Key: ${CLOUDFLARE_API_KEY}" \
      https://api.cloudflare.com/client/v4/user 2>/dev/null || echo 000)"
  else
    : >"$tmp"
    return 1
  fi
  # Best-effort cleanup without recursive delete tools
  : >"$tmp"
  [[ "$code" == "200" ]]
}

# Last resort: pull CLOUDFLARE_* from interactive zsh (loads ~/.zshrc).
brood_cf_load_from_interactive_zsh() {
  command -v zsh >/dev/null 2>&1 || return 1
  local out line key val
  out="$(
    zsh -ic '[[ -n ${CLOUDFLARE_EMAIL:-} ]] && printf "CLOUDFLARE_EMAIL=%s\n" "$CLOUDFLARE_EMAIL"
             [[ -n ${CLOUDFLARE_API_KEY:-} ]] && printf "CLOUDFLARE_API_KEY=%s\n" "$CLOUDFLARE_API_KEY"
             [[ -n ${CLOUDFLARE_API_TOKEN:-} ]] && printf "CLOUDFLARE_API_TOKEN=%s\n" "$CLOUDFLARE_API_TOKEN"
             [[ -n ${CLOUDFLARE_DEPLOY_KEY:-} ]] && printf "CLOUDFLARE_DEPLOY_KEY=%s\n" "$CLOUDFLARE_DEPLOY_KEY"
             [[ -n ${CLOUDFLARE_DEPLOY_TOKEN:-} ]] && printf "CLOUDFLARE_DEPLOY_TOKEN=%s\n" "$CLOUDFLARE_DEPLOY_TOKEN"
             [[ -n ${CLOUDFLARE_GLOBAL_API_KEY:-} ]] && printf "CLOUDFLARE_GLOBAL_API_KEY=%s\n" "$CLOUDFLARE_GLOBAL_API_KEY"
             [[ -n ${CLOUDFLARE_GLOBAL_KEY:-} ]] && printf "CLOUDFLARE_GLOBAL_KEY=%s\n" "$CLOUDFLARE_GLOBAL_KEY"' \
      2>/dev/null || true
  )"
  [[ -n "$out" ]] || return 1
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in
      CLOUDFLARE_EMAIL|CLOUDFLARE_API_KEY|CLOUDFLARE_API_TOKEN|\
      CLOUDFLARE_DEPLOY_KEY|CLOUDFLARE_DEPLOY_TOKEN|\
      CLOUDFLARE_GLOBAL_API_KEY|CLOUDFLARE_GLOBAL_KEY) export "$key=$val" ;;
    esac
  done <<<"$out"
  brood_cf_normalize_aliases
  brood_cf_have_complete_pair
}

brood_load_cloudflare_auth() {
  local skip_verify=0 f
  [[ "${1:-}" == "--no-verify" ]] && skip_verify=1

  brood_cf_normalize_aliases

  if brood_cf_have_complete_pair; then
    if [[ "$skip_verify" -eq 1 ]] || brood_cf_verify_auth; then
      return 0
    fi
    echo "warning: Cloudflare credentials in the environment failed verification; trying secrets files" >&2
    unset CLOUDFLARE_API_KEY CLOUDFLARE_EMAIL CLOUDFLARE_API_TOKEN \
      CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
      CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
  fi

  while IFS= read -r f; do
    brood_cf_load_env_file "$f" || true
    if brood_cf_have_complete_pair; then
      if [[ "$skip_verify" -eq 1 ]] || brood_cf_verify_auth; then
        echo "loaded Cloudflare auth from $f" >&2
        return 0
      fi
      echo "warning: credentials in $f failed verification; continuing search" >&2
      unset CLOUDFLARE_API_KEY CLOUDFLARE_EMAIL CLOUDFLARE_API_TOKEN \
        CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
        CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
    fi
  done < <(brood_cf_candidate_files)

  if [[ "${BROOD_CF_ALLOW_ZSH_FALLBACK:-1}" == "1" ]]; then
    if brood_cf_load_from_interactive_zsh; then
      if [[ "$skip_verify" -eq 1 ]] || brood_cf_verify_auth; then
        echo "loaded Cloudflare auth from interactive zsh" >&2
        return 0
      fi
      echo "warning: interactive zsh credentials failed verification" >&2
    fi
  fi

  echo "error: no working Cloudflare credentials found." >&2
  echo "       Preferred: CLOUDFLARE_API_TOKEN  (Brood Agent deploy key — scoped API Token)" >&2
  echo "       Aliases:   CLOUDFLARE_DEPLOY_KEY or CLOUDFLARE_DEPLOY_TOKEN" >&2
  echo "       Legacy:    CLOUDFLARE_EMAIL + CLOUDFLARE_API_KEY (account Global API Key)" >&2
  echo "       Put them in the environment or a gitignored secrets file:" >&2
  echo "         .env.secrets  |  .envrc.secrets  |  .env.local" >&2
  echo "         ~/.config/brood/release.env" >&2
  echo "       Example:" >&2
  echo "         cp scripts/release/env.secrets.example .env.secrets && chmod 600 .env.secrets" >&2
  return 1
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  if [[ "${1:-}" == "--print-status" ]]; then
    if brood_load_cloudflare_auth; then
      brood_cf_auth_status
      exit 0
    fi
    brood_cf_auth_status || true
    exit 1
  fi
  brood_load_cloudflare_auth "$@"
fi
