#!/usr/bin/env bash
# Regression tests for scripts/release/cloudflare-auth.sh and publish.sh guards.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
auth="$root/scripts/release/cloudflare-auth.sh"
[ -f "$auth" ] || { echo "missing $auth" >&2; exit 1; }

fail() { echo "FAIL: $*" >&2; exit 1; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/brood-cf-auth-test.XXXXXX")"
# Leave tmp for the OS; do not recursively delete (agent environments ban it).

# shellcheck disable=SC1090
source "$auth"

# --- 1: dotenv loader accepts export/quotes and ignores unrelated keys ---
cat >"$tmp/good.env" <<'ENV'
# comment
export CLOUDFLARE_EMAIL="agent@example.com"
CLOUDFLARE_API_KEY='abc123def456'
UNRELATED=1
CLOUDFLARE_API_TOKEN=
ENV
unset CLOUDFLARE_EMAIL CLOUDFLARE_API_KEY CLOUDFLARE_API_TOKEN \
  CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
  CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
brood_cf_load_env_file "$tmp/good.env" || fail "load good.env"
[[ "${CLOUDFLARE_EMAIL}" == "agent@example.com" ]] || fail "email not loaded"
[[ "${CLOUDFLARE_API_KEY}" == "abc123def456" ]] || fail "key not loaded"
brood_cf_have_complete_pair || fail "pair should be complete after load"

# --- 2: missing pair is incomplete ---
unset CLOUDFLARE_EMAIL CLOUDFLARE_API_KEY CLOUDFLARE_API_TOKEN \
  CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
  CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
export CLOUDFLARE_API_KEY="only-key"
brood_cf_have_complete_pair && fail "key without email should be incomplete"

# --- 3: deploy token alone is complete ---
unset CLOUDFLARE_EMAIL CLOUDFLARE_API_KEY CLOUDFLARE_API_TOKEN \
  CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
  CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
export CLOUDFLARE_API_TOKEN="tok_abc"
brood_cf_have_complete_pair || fail "token alone should be complete"

# --- 4: brood_load searches BROOD_RELEASE_ENV and skips verify ---
unset CLOUDFLARE_EMAIL CLOUDFLARE_API_KEY CLOUDFLARE_API_TOKEN \
  CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
  CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
cat >"$tmp/release.env" <<'ENV'
CLOUDFLARE_API_TOKEN=from-file-deploy-token
ENV
export BROOD_RELEASE_ENV="$tmp/release.env"
export BROOD_CF_ALLOW_ZSH_FALLBACK=0
brood_load_cloudflare_auth --no-verify || fail "should load BROOD_RELEASE_ENV"
[[ "${CLOUDFLARE_API_TOKEN}" == "from-file-deploy-token" ]] || fail "token from BROOD_RELEASE_ENV"

# --- 5: status printer does not leak secrets ---
status="$(brood_cf_auth_status)"
[[ "$status" == *cloudflare_auth=deploy_token* ]] || fail "status shape: $status"
[[ "$status" != *from-file-deploy-token* ]] || fail "status leaked token"

# --- 6: publish.sh refuses missing artifact dir (no network) ---
if BROOD_CF_SKIP_AUTOLOAD=1 "$root/scripts/release/publish.sh" v9.9.9 "$tmp/missing-dir" >"$tmp/pub-deny.log" 2>&1; then
  fail "publish.sh should deny missing artifact dir"
fi
grep -q "artifact dir not found" "$tmp/pub-deny.log" || fail "missing dir error text"

# --- 7: publish.sh refuses VERSION mismatch ---
mkdir -p "$tmp/dist"
printf 'v1.0.0\n' >"$tmp/dist/VERSION"
printf '%s\n' "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" >"$tmp/dist/COMMIT"
: >"$tmp/dist/brood-darwin-arm64"
: >"$tmp/dist/brood-darwin-amd64"
: >"$tmp/dist/brood-linux-amd64"
if BROOD_CF_SKIP_AUTOLOAD=1 "$root/scripts/release/publish.sh" v9.9.9 "$tmp/dist" >"$tmp/pub-vsn.log" 2>&1; then
  fail "publish.sh should deny VERSION mismatch"
fi
grep -q "VERSION" "$tmp/pub-vsn.log" || fail "version mismatch error text"

# --- 8: CLOUDFLARE_DEPLOY_KEY alias normalizes to CLOUDFLARE_API_TOKEN ---
unset CLOUDFLARE_EMAIL CLOUDFLARE_API_KEY CLOUDFLARE_API_TOKEN \
  CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
  CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
export CLOUDFLARE_DEPLOY_KEY="deploy-alias-key-999"
brood_cf_normalize_aliases
[[ "${CLOUDFLARE_API_TOKEN}" == "deploy-alias-key-999" ]] || fail "DEPLOY_KEY alias not applied"
brood_cf_have_complete_pair || fail "deploy alias should be complete"
status="$(brood_cf_auth_status)"
[[ "$status" == *cloudflare_auth=deploy_token* ]] || fail "deploy status shape: $status"

# --- 9: CLOUDFLARE_DEPLOY_TOKEN alias also works ---
unset CLOUDFLARE_EMAIL CLOUDFLARE_API_KEY CLOUDFLARE_API_TOKEN \
  CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
  CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
export CLOUDFLARE_DEPLOY_TOKEN="deploy-token-alias-888"
brood_cf_normalize_aliases
[[ "${CLOUDFLARE_API_TOKEN}" == "deploy-token-alias-888" ]] || fail "DEPLOY_TOKEN alias not applied"

# --- 10: dotenv loader accepts CLOUDFLARE_DEPLOY_KEY ---
unset CLOUDFLARE_EMAIL CLOUDFLARE_API_KEY CLOUDFLARE_API_TOKEN \
  CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
  CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
cat >"$tmp/deploy.env" <<'ENV'
CLOUDFLARE_DEPLOY_KEY=from-file-deploy
ENV
brood_cf_load_env_file "$tmp/deploy.env" || fail "load deploy.env"
[[ "${CLOUDFLARE_API_TOKEN}" == "from-file-deploy" ]] || fail "file DEPLOY_KEY not normalized"
brood_cf_have_complete_pair || fail "file deploy pair incomplete"

# --- 11: Global API Key aliases still normalize (legacy) ---
unset CLOUDFLARE_EMAIL CLOUDFLARE_API_KEY CLOUDFLARE_API_TOKEN \
  CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
  CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
export CLOUDFLARE_EMAIL="legacy@example.com"
export CLOUDFLARE_GLOBAL_API_KEY="legacy-global-key"
brood_cf_normalize_aliases
[[ "${CLOUDFLARE_API_KEY}" == "legacy-global-key" ]] || fail "GLOBAL_API_KEY alias not applied"
brood_cf_have_complete_pair || fail "legacy pair incomplete"
status="$(brood_cf_auth_status)"
[[ "$status" == *cloudflare_auth=global_api_key* ]] || fail "legacy status shape: $status"

# --- 12: deploy token is NOT promoted into API_KEY when email is also set ---
unset CLOUDFLARE_EMAIL CLOUDFLARE_API_KEY CLOUDFLARE_API_TOKEN \
  CLOUDFLARE_DEPLOY_KEY CLOUDFLARE_DEPLOY_TOKEN \
  CLOUDFLARE_GLOBAL_API_KEY CLOUDFLARE_GLOBAL_KEY || true
export CLOUDFLARE_EMAIL="keep@example.com"
export CLOUDFLARE_API_TOKEN="must-stay-bearer-token"
brood_cf_normalize_aliases
[[ "${CLOUDFLARE_API_TOKEN}" == "must-stay-bearer-token" ]] || fail "token should remain TOKEN"
[[ -z "${CLOUDFLARE_API_KEY:-}" ]] || fail "token must not be copied to API_KEY"
status="$(brood_cf_auth_status)"
[[ "$status" == *cloudflare_auth=deploy_token* ]] || fail "token+email should still be deploy_token"

echo "ok: cloudflare-auth loaders, status hygiene, publish.sh guards"
