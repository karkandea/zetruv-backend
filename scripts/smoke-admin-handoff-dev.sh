#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

[[ -f .env ]] || { echo 'Missing .env.' >&2; exit 1; }
get_env() { sed -n "s/^$1=//p" .env | tail -n 1; }

ENVIRONMENT=$(get_env ZETRUV_ENVIRONMENT)
API_DOMAIN=$(get_env API_DOMAIN)
CMS_ORIGIN=$(get_env CMS_ORIGIN)
CMS_ORIGIN_LEGACY=$(get_env CMS_ORIGIN_LEGACY)
CMS_EMAIL=$(get_env CMS_ADMIN_EMAIL)
CMS_PASSWORD=$(get_env CMS_ADMIN_PASSWORD)

[[ "$ENVIRONMENT" == "dev" ]] || { echo "This smoke is DEV-only (current: $ENVIRONMENT)." >&2; exit 1; }
[[ "$API_DOMAIN" == "api-dev.zetruv.com" ]] || { echo "Unexpected DEV API_DOMAIN: $API_DOMAIN" >&2; exit 1; }
[[ "$CMS_ORIGIN" == "https://admin-dev.zetruv.com" ]] || { echo "Unexpected DEV CMS_ORIGIN: $CMS_ORIGIN" >&2; exit 1; }
[[ "$CMS_ORIGIN_LEGACY" == "https://admin.zetruv.dualangka.com" ]] || { echo "Unexpected DEV CMS_ORIGIN_LEGACY: $CMS_ORIGIN_LEGACY" >&2; exit 1; }
[[ -n "$CMS_EMAIL" && -n "$CMS_PASSWORD" ]] || { echo 'CMS admin credentials are missing.' >&2; exit 1; }

for cmd in curl python3; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "$cmd is required." >&2; exit 1; }
done

BASE_URL="https://$API_DOMAIN"
TMP_HEADERS=$(mktemp)
TMP_HEADERS_NORMALIZED=$(mktemp)
TMP_LOGIN=$(mktemp)
TMP_ORDERS=$(mktemp)
TMP_COOKIES=$(mktemp)
trap 'rm -f "$TMP_HEADERS" "$TMP_HEADERS_NORMALIZED" "$TMP_LOGIN" "$TMP_ORDERS" "$TMP_COOKIES"' EXIT

assert_cors() {
  local origin="$1"
  : > "$TMP_HEADERS"
  local status
  status=$(curl -sS -o /dev/null -D "$TMP_HEADERS" -w '%{http_code}' -X OPTIONS \
    "$BASE_URL/api/v1/cms/orders" \
    -H "Origin: $origin" \
    -H 'Access-Control-Request-Method: GET' \
    -H 'Access-Control-Request-Headers: content-type')

  [[ "$status" == "204" || "$status" == "200" ]] || {
    echo "Unexpected CMS preflight status for $origin: $status" >&2
    exit 1
  }

  tr -d '\r' < "$TMP_HEADERS" > "$TMP_HEADERS_NORMALIZED"
  grep -Fxiq "Access-Control-Allow-Origin: $origin" "$TMP_HEADERS_NORMALIZED" || {
    echo "CMS CORS does not allow $origin." >&2
    cat "$TMP_HEADERS_NORMALIZED" >&2
    exit 1
  }
  grep -Fxiq 'Access-Control-Allow-Credentials: true' "$TMP_HEADERS_NORMALIZED" || {
    echo "CMS CORS does not allow credentialed cookie requests for $origin." >&2
    cat "$TMP_HEADERS_NORMALIZED" >&2
    exit 1
  }
}

echo '1/6 CORS from new DEV admin'
assert_cors "$CMS_ORIGIN"

echo '2/6 protected CMS rejects unauthenticated request'
UNAUTH_STATUS=$(curl -sS -o /dev/null -w '%{http_code}' "$BASE_URL/api/v1/cms/orders?pageSize=1")
[[ "$UNAUTH_STATUS" == "401" ]] || { echo "Expected 401 without session cookie, got $UNAUTH_STATUS." >&2; exit 1; }

LOGIN_PAYLOAD=$(CMS_EMAIL="$CMS_EMAIL" CMS_PASSWORD="$CMS_PASSWORD" python3 - <<'PY'
import json, os
print(json.dumps({"email": os.environ["CMS_EMAIL"], "password": os.environ["CMS_PASSWORD"]}))
PY
)

echo '3/6 canonical CMS login sets an HttpOnly session cookie'
LOGIN_STATUS=$(curl -sS -o "$TMP_LOGIN" -D "$TMP_HEADERS" -w '%{http_code}' \
  -X POST "$BASE_URL/api/v1/cms/auth/login" \
  -H "Origin: $CMS_ORIGIN" \
  -H 'Content-Type: application/json' \
  -c "$TMP_COOKIES" -b "$TMP_COOKIES" \
  --data "$LOGIN_PAYLOAD")
[[ "$LOGIN_STATUS" == "200" ]] || {
  echo "CMS login failed with HTTP $LOGIN_STATUS." >&2
  cat "$TMP_LOGIN" >&2
  exit 1
}
python3 - "$TMP_LOGIN" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
if data.get("accessToken") or data.get("AccessToken"):
    raise SystemExit("Login response must not expose the admin JWT.")
if not data.get("expiresAt") or not data.get("email") or not data.get("role"):
    raise SystemExit("Login response is missing session metadata.")
PY
grep -Fq '__Secure-zetruv-cms-session' "$TMP_COOKIES" || {
  echo 'CMS login did not set the session cookie.' >&2
  exit 1
}
tr -d '\r' < "$TMP_HEADERS" > "$TMP_HEADERS_NORMALIZED"
grep -Fqi 'HttpOnly' "$TMP_HEADERS_NORMALIZED" || {
  echo 'CMS session cookie is missing HttpOnly.' >&2
  exit 1
}
grep -Fqi 'Secure' "$TMP_HEADERS_NORMALIZED" || {
  echo 'CMS session cookie is missing Secure.' >&2
  exit 1
}

echo '4/6 session cookie opens protected CMS endpoint without bearer token'
AUTH_STATUS=$(curl -sS -o "$TMP_ORDERS" -w '%{http_code}' \
  "$BASE_URL/api/v1/cms/orders?pageSize=1" \
  -b "$TMP_COOKIES" -H "Origin: $CMS_ORIGIN")
[[ "$AUTH_STATUS" == "200" ]] || {
  echo "Protected CMS endpoint returned HTTP $AUTH_STATUS." >&2
  cat "$TMP_ORDERS" >&2
  exit 1
}

echo '5/6 logout clears the session cookie'
LOGOUT_STATUS=$(curl -sS -o /dev/null -w '%{http_code}' \
  -X POST "$BASE_URL/api/v1/cms/auth/logout" \
  -b "$TMP_COOKIES" -c "$TMP_COOKIES" -H "Origin: $CMS_ORIGIN")
[[ "$LOGOUT_STATUS" == "204" ]] || { echo "Logout returned HTTP $LOGOUT_STATUS." >&2; exit 1; }
AFTER_LOGOUT_STATUS=$(curl -sS -o /dev/null -w '%{http_code}' \
  "$BASE_URL/api/v1/cms/orders?pageSize=1" -b "$TMP_COOKIES")
[[ "$AFTER_LOGOUT_STATUS" == "401" ]] || {
  echo "Expected 401 after logout, got $AFTER_LOGOUT_STATUS." >&2
  exit 1
}

echo '6/6 legacy admin CORS remains valid during cutover'
assert_cors "$CMS_ORIGIN_LEGACY"

echo 'PASS: DEV CMS uses HttpOnly cookie sessions, rejects unauthenticated access, logs out correctly, and preserves the legacy origin during cutover.'
