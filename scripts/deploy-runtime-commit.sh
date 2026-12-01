#!/usr/bin/env bash
set -euo pipefail
ENVIRONMENT="$1"
EXPECTED_SHA="$2"

case "$ENVIRONMENT" in
  dev)
    REPO_DIR=/opt/zetruv-backend-dev
    BRANCH=dev
    PUBLIC_HEALTH=https://api-dev.zetruv.dualangka.com/health
    PUBLISH_ROOT=""
    ;;
  staging)
    REPO_DIR=/opt/zetruv-backend-staging
    BRANCH=main
    PUBLIC_HEALTH=https://api-staging.zetruv.dualangka.com/health
    PUBLISH_ROOT=/var/lib/zetruv/staging/publish
    ;;
  *)
    echo 'Usage: deploy-runtime-commit.sh <dev|staging> <40-char-commit-sha>' >&2
    exit 2
    ;;
esac

[[ "$EXPECTED_SHA" =~ ^[0-9a-f]{40}$ ]] || { echo 'Expected a full 40-character commit SHA.' >&2; exit 2; }
[[ $EUID -eq 0 ]] || { echo 'This deployment entrypoint must run as root.' >&2; exit 1; }
[[ -d "$REPO_DIR/.git" ]] || { echo "Runtime clone missing: $REPO_DIR" >&2; exit 1; }

exec 9>"/run/lock/zetruv-backend-$ENVIRONMENT.lock"
flock -x 9
cd "$REPO_DIR"

CURRENT_BRANCH=$(git branch --show-current)
[[ "$CURRENT_BRANCH" == "$BRANCH" ]] || { echo "Unexpected runtime branch: $CURRENT_BRANCH (expected $BRANCH)" >&2; exit 1; }
PREVIOUS_SHA=$(printenv DEPLOY_PREVIOUS_SHA || git rev-parse HEAD)
HOSTED_PUBLISH_PATH=$(printenv HOSTED_PUBLISH_PATH || true)
PREVIOUS_PUBLISH_PATH=""
ROLLBACK_ENV_SCRIPT=""

echo "Fetching origin/$BRANCH..."
git fetch origin "$BRANCH"
REMOTE_SHA=$(git rev-parse FETCH_HEAD)
[[ "$REMOTE_SHA" == "$EXPECTED_SHA" ]] || { echo "Skipping stale deployment: event=$EXPECTED_SHA current-origin/$BRANCH=$REMOTE_SHA"; exit 0; }

if [[ "$ENVIRONMENT" == staging && -n "$HOSTED_PUBLISH_PATH" ]]; then
  [[ -s "$HOSTED_PUBLISH_PATH/Zetruv.Api.dll" ]] || { echo "Hosted publish artifact is missing." >&2; exit 1; }
  PREVIOUS_PUBLISH_PATH=$(readlink -f "$PUBLISH_ROOT/current" 2>/dev/null || true)
  python3 - "$HOSTED_PUBLISH_PATH/.buildkite-artifact.json" "$EXPECTED_SHA" <<'PYMETA'
import json,sys
path,sha=sys.argv[1:]
data=json.load(open(path,encoding="utf-8"))
if data.get("commit") != sha or data.get("pipeline") != "zetruv-backend-build":
    raise SystemExit("Hosted artifact metadata does not match expected staging commit/pipeline")
PYMETA
  ROLLBACK_ENV_SCRIPT=$(mktemp /tmp/zetruv-runtime-env.XXXXXX)
  git show "$EXPECTED_SHA:scripts/deploy-runtime-env.sh" > "$ROLLBACK_ENV_SCRIPT"
  chmod 700 "$ROLLBACK_ENV_SCRIPT"
  export HOSTED_PUBLISH_PATH
fi

rollback() {
  local failed_status=$?
  trap - ERR
  set +e
  echo "Deployment failed; rolling $ENVIRONMENT back to $PREVIOUS_SHA" >&2
  git reset --hard "$PREVIOUS_SHA"
  if [[ "$ENVIRONMENT" == staging && -n "$ROLLBACK_ENV_SCRIPT" ]]; then
    if [[ -n "$PREVIOUS_PUBLISH_PATH" && -s "$PREVIOUS_PUBLISH_PATH/Zetruv.Api.dll" ]]; then
      ZETRUV_RUNTIME_DIR="$REPO_DIR" HOSTED_PUBLISH_PATH="$PREVIOUS_PUBLISH_PATH" bash "$ROLLBACK_ENV_SCRIPT" staging
    else
      ZETRUV_RUNTIME_DIR="$REPO_DIR" LEGACY_IMAGE_ROLLBACK=true bash "$ROLLBACK_ENV_SCRIPT" staging
    fi
  else
    bash scripts/deploy-runtime-env.sh "$ENVIRONMENT"
  fi
  if [[ -n "$ROLLBACK_ENV_SCRIPT" ]]; then rm -f "$ROLLBACK_ENV_SCRIPT"; fi
  exit "$failed_status"
}
trap rollback ERR

git reset --hard "$EXPECTED_SHA"
bash scripts/deploy-runtime-env.sh "$ENVIRONMENT"
curl -fsS "$PUBLIC_HEALTH" >/dev/null

if [[ "$ENVIRONMENT" == staging && -n "$HOSTED_PUBLISH_PATH" ]]; then
  mkdir -p "$PUBLISH_ROOT"
  ln -sfn "$HOSTED_PUBLISH_PATH" "$PUBLISH_ROOT/current"
fi

trap - ERR
if [[ -n "$ROLLBACK_ENV_SCRIPT" ]]; then rm -f "$ROLLBACK_ENV_SCRIPT"; fi
echo "PASS: $ENVIRONMENT deployed exact commit $EXPECTED_SHA and public health is OK"
