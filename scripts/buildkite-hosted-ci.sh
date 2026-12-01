#!/usr/bin/env bash
# Hosted STAGING backend build. No deployment and no production credentials.
set -euo pipefail
export DOTNET_NOLOGO=1
export DOTNET_CLI_TELEMETRY_OPTOUT=1
export NUGET_XMLDOC_MODE=skip

echo "=== HOSTED RUNNER DIAGNOSTICS ==="
echo "Branch: $(printenv BUILDKITE_BRANCH || echo unknown)"
echo "Commit: $(printenv BUILDKITE_COMMIT || echo unknown)"
uname -a
df -h .
if ! command -v dotnet >/dev/null 2>&1 || ! dotnet --list-sdks | grep -Eq '^10\.'; then
  export DOTNET_ROOT="$HOME/.dotnet"
  export PATH="$DOTNET_ROOT:$PATH"
  mkdir -p "$DOTNET_ROOT"
  curl -fsSL --retry 3 --retry-delay 2 https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh
  bash /tmp/dotnet-install.sh --channel 10.0 --install-dir "$DOTNET_ROOT"
fi
dotnet --list-sdks
dotnet --version | grep -Eq '^10\.'
dotnet tool restore

echo "=== RESTORE + RELEASE BUILD ==="
dotnet restore src/Zetruv.Api/Zetruv.Api.csproj --runtime linux-x64
dotnet build src/Zetruv.Api/Zetruv.Api.csproj --configuration Release --no-restore --runtime linux-x64

echo "=== PRODUCTION MOCK-PROVIDER GUARD ==="
bash scripts/smoke-production-provider-guard.sh

echo "=== RID RESTORE + BUILD AFTER GUARD ==="
dotnet restore src/Zetruv.Api/Zetruv.Api.csproj --runtime linux-x64
dotnet build src/Zetruv.Api/Zetruv.Api.csproj --configuration Release --no-restore --runtime linux-x64

echo "=== EF MODEL MIGRATION CHECK ==="
ConnectionStrings__Postgres='Host=127.0.0.1;Port=1;Database=unused;Username=unused;Password=unused' \
  dotnet ef migrations has-pending-model-changes \
    --project src/Zetruv.Api/Zetruv.Api.csproj \
    --startup-project src/Zetruv.Api/Zetruv.Api.csproj \
    --configuration Release --runtime linux-x64 --no-build

echo "=== PUBLISH HOSTED STAGING ARTIFACT ==="
dotnet restore src/Zetruv.Api/Zetruv.Api.csproj --runtime linux-x64
mkdir -p artifacts
dotnet publish src/Zetruv.Api/Zetruv.Api.csproj \
  --configuration Release --no-build --no-restore \
  --runtime linux-x64 --self-contained false -p:UseAppHost=false \
  --output artifacts/backend-publish

test -s artifacts/backend-publish/Zetruv.Api.dll
test -s artifacts/backend-publish/Zetruv.Api.deps.json
test -s artifacts/backend-publish/Zetruv.Api.runtimeconfig.json
du -sh artifacts/backend-publish
echo "=== HOSTED STAGING BACKEND BUILD PASSED ==="
