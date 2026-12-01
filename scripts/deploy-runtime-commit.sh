#!/usr/bin/env bash
set -euo pipefail

ENVIRONMENT="${1:-}"
EXPECTED_SHA="${2:-}"

case "$ENVIRONMENT" in
  dev)
    REPO_DIR=/opt/zetruv-backend-dev
    BRANCH=dev
    PUBLIC_HEALTH=https://api-dev.zetruv.dualangka.com/health
    ;;
  staging)
    REPO_DIR=/opt/zetruv-backend-staging
    BRANCH=main
    PUBLIC_HEALTH=https://api-staging.zetruv.dualangka.com/health
    ;;
  *)
    echo 'Usage: deploy-runtime-commit.sh <dev|staging> <40-char-commit-sha>' >&2
    exit 2
    ;;
esac

[[ "$EXPECTED_SHA" =~ ^[0-9a-f]{40}$ ]] || {
  echo 'Expected a full 40-character commit SHA.' >&2
  exit 2
}

[[ $EUID -eq 0 ]] || {
  echo 'This deployment entrypoint must run as root.' >&2
  exit 1
}

[[ -d "$REPO_DIR/.git" ]] || {
  echo "Runtime clone missing: $REPO_DIR" >&2
  exit 1
}

exec 9>"/run/lock/zetruv-backend-${ENVIRONMENT}.lock"
flock -x 9

cd "$REPO_DIR"

CURRENT_BRANCH=$(git branch --show-current)
[[ "$CURRENT_BRANCH" == "$BRANCH" ]] || {
  echo "Unexpected runtime branch in $REPO_DIR: $CURRENT_BRANCH (expected $BRANCH)" >&2
  exit 1
}

PREVIOUS_SHA="${DEPLOY_PREVIOUS_SHA:-$(git rev-parse HEAD)}"
ROLLBACK_ENV_SCRIPT=$(mktemp /tmp/zetruv-runtime-env.XXXXXX)
cp scripts/deploy-runtime-env.sh "$ROLLBACK_ENV_SCRIPT"
PUBLISH_ROOT=/var/lib/zetruv/dev/publish
PREVIOUS_PUBLISH_PATH=""
if [[ "$ENVIRONMENT" == dev ]]; then
  PREVIOUS_PUBLISH_PATH="$(readlink -f "$PUBLISH_ROOT/current" 2>/dev/null || true)"
  if [[ -z "${HOSTED_PUBLISH_PATH:-}" ]]; then
    HOSTED_PUBLISH_PATH="$PREVIOUS_PUBLISH_PATH"
  fi
  [[ -n "$HOSTED_PUBLISH_PATH" && -s "$HOSTED_PUBLISH_PATH/Zetruv.Api.dll" ]] || {
    echo "No verified hosted DEV publish artifact is staged; refusing VPS build." >&2
    exit 1
  }
  python3 - "$HOSTED_PUBLISH_PATH/.buildkite-artifact.json" "$EXPECTED_SHA" <<'PYMETA'
import json,sys
p,sha=sys.argv[1:]
try:
    data=json.load(open(p))
except Exception as e:
    raise SystemExit("Invalid hosted artifact metadata: "+str(e))
if data.get("commit") != sha or data.get("pipeline") != "zetruv-backend-build":
    raise SystemExit("Hosted artifact commit/pipeline does not match deployment commit")
PYMETA
  export HOSTED_PUBLISH_PATH
fi

echo "Fetching origin/$BRANCH..."
git fetch origin "$BRANCH"
REMOTE_SHA=$(git rev-parse FETCH_HEAD)

if [[ "$REMOTE_SHA" != "$EXPECTED_SHA" ]]; then
  echo "Skipping stale deployment: event=$EXPECTED_SHA current-origin/$BRANCH=$REMOTE_SHA"
  exit 0
fi

rollback() {
  local failed_status=$?
  trap - ERR
  echo "Deployment failed; rolling $ENVIRONMENT back to $PREVIOUS_SHA" >&2
  git reset --hard "$PREVIOUS_SHA"
  if [[ "$ENVIRONMENT" == dev ]]; then
    if [[ -n "$PREVIOUS_PUBLISH_PATH" && -s "$PREVIOUS_PUBLISH_PATH/Zetruv.Api.dll" ]]; then
      ZETRUV_RUNTIME_DIR="$REPO_DIR" HOSTED_PUBLISH_PATH="$PREVIOUS_PUBLISH_PATH" bash "$ROLLBACK_ENV_SCRIPT" dev || echo "WARNING: hosted artifact rollback failed." >&2
    else
      ZETRUV_RUNTIME_DIR="$REPO_DIR" LEGACY_IMAGE_ROLLBACK=true bash "$ROLLBACK_ENV_SCRIPT" dev || echo "WARNING: legacy image rollback failed." >&2
    fi
  elif ! ZETRUV_RUNTIME_DIR="$REPO_DIR" bash "$ROLLBACK_ENV_SCRIPT" "$ENVIRONMENT"; then
    echo "WARNING: automatic rollback deployment also failed." >&2
  fi
  rm -f "$ROLLBACK_ENV_SCRIPT"
  exit "$failed_status"
}
trap rollback ERR

git reset --hard "$EXPECTED_SHA"
bash scripts/deploy-runtime-env.sh "$ENVIRONMENT"
curl -fsS "$PUBLIC_HEALTH" >/dev/null
if [[ "$ENVIRONMENT" == dev ]]; then
  mkdir -p "$PUBLISH_ROOT"
  ln -sfn "$HOSTED_PUBLISH_PATH" "$PUBLISH_ROOT/current"
fi

trap - ERR
rm -f "$ROLLBACK_ENV_SCRIPT"
echo "PASS: $ENVIRONMENT deployed exact commit $EXPECTED_SHA and public health is OK"
