#!/usr/bin/env bash
set -euo pipefail
RUNTIME_DIR="${ZETRUV_RUNTIME_DIR:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$RUNTIME_DIR"

ENVIRONMENT="${1:-}"
case "$ENVIRONMENT" in
  dev|staging) ;;
  *) echo 'Usage: bash scripts/deploy-runtime-env.sh <dev|staging>' >&2; exit 2 ;;
esac

[[ -f .env ]] || { echo 'Missing .env. Run bootstrap-runtime-env.sh first.' >&2; exit 1; }
bash scripts/normalize-runtime-env.sh .env
get_env() { sed -n "s/^${1}=//p" .env | tail -n 1; }
command -v openssl >/dev/null 2>&1 || { echo 'openssl is required.' >&2; exit 1; }

CONFIG_ENV=$(get_env ZETRUV_ENVIRONMENT)
[[ "$CONFIG_ENV" == "$ENVIRONMENT" ]] || { echo ".env belongs to '$CONFIG_ENV', not '$ENVIRONMENT'." >&2; exit 1; }

if [[ -z "$(get_env MANUAL_LOGIN_ENCRYPTION_KEY)" ]]; then
  MANUAL_LOGIN_ENCRYPTION_KEY=$(openssl rand -base64 32 | tr -d '\n')
  printf '\nMANUAL_LOGIN_ENCRYPTION_KEY=%s\n' "$MANUAL_LOGIN_ENCRYPTION_KEY" >> .env
  chmod 600 .env
fi

CURRENT_BRANCH=$(git branch --show-current)
if [[ "$ENVIRONMENT" == dev ]]; then
  [[ "$CURRENT_BRANCH" == dev ]] || { echo "DEV deployment must run from branch 'dev' (current: $CURRENT_BRANCH)." >&2; exit 1; }
else
  [[ "$CURRENT_BRANCH" == main || "$CURRENT_BRANCH" == release/* ]] || { echo "STAGING deployment must run from 'main' or 'release/*' (current: $CURRENT_BRANCH)." >&2; exit 1; }
fi

PROJECT=$(get_env COMPOSE_PROJECT_NAME)
API_PORT=$(get_env API_PORT)
API_DOMAIN=$(get_env API_DOMAIN)
API_DOMAIN_LEGACY=$(get_env API_DOMAIN_LEGACY)
DB_NAME=$(get_env POSTGRES_DB)
ASPNET_ENV=$(get_env ASPNETCORE_ENVIRONMENT)
FORWARDED=$(get_env FORWARDED_HEADERS_ENABLED)
FRONTEND_ORIGIN=$(get_env FRONTEND_ORIGIN)
FRONTEND_ORIGIN_LEGACY=$(get_env FRONTEND_ORIGIN_LEGACY)
CMS_ORIGIN=$(get_env CMS_ORIGIN)
CMS_ORIGIN_LEGACY=$(get_env CMS_ORIGIN_LEGACY)

[[ -n "$PROJECT" && -n "$API_PORT" && -n "$API_DOMAIN" && -n "$DB_NAME" && -n "$FRONTEND_ORIGIN" && -n "$CMS_ORIGIN" ]] || { echo 'Required runtime values are missing from .env.' >&2; exit 1; }
[[ "$FORWARDED" == true ]] || { echo 'FORWARDED_HEADERS_ENABLED must be true behind Nginx.' >&2; exit 1; }
if [[ "$ENVIRONMENT" == dev ]]; then
  [[ "$ASPNET_ENV" == Development ]] || { echo 'DEV must use ASPNETCORE_ENVIRONMENT=Development.' >&2; exit 1; }
  [[ "$API_PORT" == 8081 ]] || { echo 'DEV API_PORT must remain 8081 on this VPS layout.' >&2; exit 1; }
  [[ "$API_DOMAIN" == "api-dev.zetruv.com" ]] || { echo "DEV API_DOMAIN must be api-dev.zetruv.com (current: $API_DOMAIN)." >&2; exit 1; }
  [[ "$API_DOMAIN_LEGACY" == "api-dev.zetruv.dualangka.com" ]] || { echo "DEV API_DOMAIN_LEGACY must preserve api-dev.zetruv.dualangka.com during cutover." >&2; exit 1; }
  [[ "$FRONTEND_ORIGIN" == "https://dev.zetruv.com" ]] || { echo "DEV FRONTEND_ORIGIN must be https://dev.zetruv.com (current: $FRONTEND_ORIGIN)." >&2; exit 1; }
  [[ "$FRONTEND_ORIGIN_LEGACY" == "https://dev.zetruv.dualangka.com" ]] || { echo "DEV FRONTEND_ORIGIN_LEGACY must preserve https://dev.zetruv.dualangka.com during cutover." >&2; exit 1; }
  [[ "$CMS_ORIGIN" == "https://admin-dev.zetruv.com" ]] || { echo "DEV CMS_ORIGIN must be https://admin-dev.zetruv.com (current: $CMS_ORIGIN)." >&2; exit 1; }
  [[ "$CMS_ORIGIN_LEGACY" == "https://admin.zetruv.dualangka.com" ]] || { echo "DEV CMS_ORIGIN_LEGACY must preserve https://admin.zetruv.dualangka.com during cutover." >&2; exit 1; }
else
  [[ "$ASPNET_ENV" == Staging ]] || { echo 'STAGING must use ASPNETCORE_ENVIRONMENT=Staging.' >&2; exit 1; }
  [[ "$API_PORT" == 8082 ]] || { echo 'STAGING API_PORT must remain 8082 on this VPS layout.' >&2; exit 1; }
  [[ "$API_DOMAIN" == "api-staging.zetruv.com" ]] || { echo "STAGING API_DOMAIN must be api-staging.zetruv.com (current: $API_DOMAIN)." >&2; exit 1; }
  [[ "$API_DOMAIN_LEGACY" == "api-staging.zetruv.dualangka.com" ]] || { echo "STAGING API_DOMAIN_LEGACY must preserve api-staging.zetruv.dualangka.com during cutover." >&2; exit 1; }
  [[ "$FRONTEND_ORIGIN" == "https://staging.zetruv.com" ]] || { echo "STAGING FRONTEND_ORIGIN must be https://staging.zetruv.com (current: $FRONTEND_ORIGIN)." >&2; exit 1; }
  [[ "$FRONTEND_ORIGIN_LEGACY" == "https://staging.zetruv.dualangka.com" ]] || { echo "STAGING FRONTEND_ORIGIN_LEGACY must preserve https://staging.zetruv.dualangka.com during cutover." >&2; exit 1; }
  [[ "$CMS_ORIGIN" == "https://admin-staging.zetruv.com" ]] || { echo "STAGING CMS_ORIGIN must be https://admin-staging.zetruv.com (current: $CMS_ORIGIN)." >&2; exit 1; }
  [[ -z "$CMS_ORIGIN_LEGACY" ]] || { echo "STAGING CMS_ORIGIN_LEGACY must remain empty unless a dedicated legacy staging admin domain exists." >&2; exit 1; }
fi

JWT_KEY=$(get_env JWT_KEY)
[[ ${#JWT_KEY} -ge 32 ]] || { echo 'JWT_KEY must be at least 32 characters.' >&2; exit 1; }
MANUAL_LOGIN_ENCRYPTION_KEY=$(get_env MANUAL_LOGIN_ENCRYPTION_KEY)
MANUAL_LOGIN_KEY_BYTES=$(printf '%s' "$MANUAL_LOGIN_ENCRYPTION_KEY" | openssl base64 -d -A 2>/dev/null | wc -c | tr -d ' ') || true
[[ "$MANUAL_LOGIN_KEY_BYTES" == 32 ]] || { echo 'MANUAL_LOGIN_ENCRYPTION_KEY must decode to exactly 32 bytes.' >&2; exit 1; }
for key in POSTGRES_PASSWORD CMS_ADMIN_EMAIL CMS_ADMIN_PASSWORD PAYMENTS_MOCK_WEBHOOK_SECRET; do
  value=$(get_env "$key")
  [[ -n "$value" && "$value" != *change-me* && "$value" != replace-with-* ]] || { echo "$key is missing or unsafe." >&2; exit 1; }
done

SHA=$(git rev-parse --short HEAD)
echo "=== DEPLOY $ENVIRONMENT ==="
echo "Branch: $CURRENT_BRANCH"
echo "Commit: $SHA"
echo "Compose project: $PROJECT"
echo "Database: $DB_NAME"
echo "API bind: 127.0.0.1:$API_PORT"
echo "API domain: https://$API_DOMAIN"
[[ -n "$API_DOMAIN_LEGACY" ]] && echo "Legacy API alias: https://$API_DOMAIN_LEGACY"
echo "Frontend origin: $FRONTEND_ORIGIN"
[[ -n "$FRONTEND_ORIGIN_LEGACY" ]] && echo "Legacy frontend origin: $FRONTEND_ORIGIN_LEGACY"
echo "CMS origin: $CMS_ORIGIN"
[[ -n "$CMS_ORIGIN_LEGACY" ]] && echo "Legacy CMS origin: $CMS_ORIGIN_LEGACY"

if [[ "$ENVIRONMENT" == dev ]]; then
  if [[ "${LEGACY_IMAGE_ROLLBACK:-false}" == true ]]; then
    echo "=== ROLLBACK TO PRE-HOSTED DEV IMAGE (NO BUILD) ==="
    docker compose --project-name "$PROJECT" --env-file .env up -d --no-build --remove-orphans
  else
    [[ -n "${HOSTED_PUBLISH_PATH:-}" && -s "$HOSTED_PUBLISH_PATH/Zetruv.Api.dll" ]] || {
      echo "DEV deployment requires a verified hosted publish artifact; local builds are disabled." >&2
      exit 1
    }
    export HOSTED_PUBLISH_PATH
    docker compose -f docker-compose.yml -f docker-compose.hosted.yml --project-name "$PROJECT" --env-file .env config --format json |
      python3 -c 'import json,sys; s=json.load(sys.stdin)["services"]["api"]; assert s.get("build") is None; assert s.get("image")=="mcr.microsoft.com/dotnet/aspnet:10.0"; assert s.get("entrypoint")==["dotnet","/app/publish/Zetruv.Api.dll"]; assert s.get("working_dir")=="/app"; assert any(v.get("target")=="/app/publish" and v.get("read_only") for v in s["volumes"]); assert any(v.get("target")=="/app/media" for v in s["volumes"]); print("PASS: DEV hosted runtime config contains no Docker build; publish is read-only and media volume remains writable")'
    docker compose -f docker-compose.yml -f docker-compose.hosted.yml --project-name "$PROJECT" --env-file .env up -d --no-build --remove-orphans
  fi
else
  docker compose --project-name "$PROJECT" --env-file .env up -d --build --remove-orphans
fi

healthy=0
for _ in $(seq 1 90); do
  if curl -fsS "http://127.0.0.1:$API_PORT/health" >/dev/null 2>&1; then healthy=1; break; fi
  sleep 1
done
[[ "$healthy" == 1 ]] || { echo "$ENVIRONMENT API did not become healthy within 90s." >&2; docker compose --project-name "$PROJECT" --env-file .env ps; exit 1; }

API_CONTAINER=$(docker compose --project-name "$PROJECT" --env-file .env ps -q api)
POSTGRES_CONTAINER=$(docker compose --project-name "$PROJECT" --env-file .env ps -q postgres)
[[ -n "$API_CONTAINER" && -n "$POSTGRES_CONTAINER" ]] || { echo 'Expected API/Postgres containers are missing.' >&2; exit 1; }

BIND=$(docker port "$API_CONTAINER" 8080/tcp)
[[ "$BIND" == "127.0.0.1:$API_PORT" ]] || { echo "Unsafe/unexpected API bind: $BIND" >&2; exit 1; }

VOLUME="${PROJECT}_postgres_data"
MEDIA_VOLUME="${PROJECT}_media_data"
docker volume inspect "$VOLUME" >/dev/null 2>&1 || { echo "Expected isolated volume missing: $VOLUME" >&2; exit 1; }
docker volume inspect "$MEDIA_VOLUME" >/dev/null 2>&1 || { echo "Expected isolated media volume missing: $MEDIA_VOLUME" >&2; exit 1; }

curl -fsS "http://127.0.0.1:$API_PORT/health"; echo
docker compose --project-name "$PROJECT" --env-file .env ps

echo "PASS: $ENVIRONMENT is healthy, branch-gated, localhost-only, and uses isolated PostgreSQL/media volumes $VOLUME and $MEDIA_VOLUME"
