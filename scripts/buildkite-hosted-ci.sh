#!/usr/bin/env bash
# Buildkite Hosted Agents pilot for Zetruv Backend.
# Build/test/publish artifact only. Never deploy and never access production secrets.
set -euo pipefail

echo "=== HOSTED RUNNER DIAGNOSTICS ==="
echo "Branch: ${BUILDKITE_BRANCH:-unknown}"
echo "Commit: ${BUILDKITE_COMMIT:-unknown}"
echo "Workspace: $PWD"
uname -a
df -h .
echo "curl: $(command -v curl || echo not-installed)"
echo "dotnet: $(command -v dotnet || echo not-installed)"

if ! command -v dotnet >/dev/null 2>&1 || ! dotnet --list-sdks | grep -Eq '^10\.'; then
  echo "=== INSTALL .NET 10 SDK ==="
  export DOTNET_ROOT="$HOME/.dotnet"
  export PATH="$DOTNET_ROOT:$PATH"
  mkdir -p "$DOTNET_ROOT"
  curl -fsSL --retry 3 --retry-delay 2 https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh
  bash /tmp/dotnet-install.sh --channel 10.0 --install-dir "$DOTNET_ROOT"
else
  echo "Using preinstalled .NET 10 SDK."
fi

dotnet --list-sdks
dotnet --version | grep -Eq '^10\.'
dotnet --info

echo "=== DOCKER AVAILABILITY ==="
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  docker --version
  docker compose version
  HAS_DOCKER=1
else
  echo "Docker daemon unavailable; Docker-backed runtime/integration checks stay on existing self-hosted CI."
  HAS_DOCKER=0
fi

echo "=== RESTORE ==="
dotnet restore src/Zetruv.Api/Zetruv.Api.csproj --runtime linux-x64
dotnet restore tests/XenditContractSmoke/XenditContractSmoke.csproj --runtime linux-x64
dotnet restore tests/MidtransContractSmoke/MidtransContractSmoke.csproj --runtime linux-x64
dotnet tool restore

echo "=== RELEASE BUILD ==="
dotnet build src/Zetruv.Api/Zetruv.Api.csproj --configuration Release --no-restore --runtime linux-x64

echo "=== XENDIT API V3 CONTRACT SMOKE (SYNTHETIC) ==="
dotnet run --project tests/XenditContractSmoke/XenditContractSmoke.csproj --configuration Release --no-restore --runtime linux-x64

echo "=== MIDTRANS SNAP CONTRACT SMOKE (SYNTHETIC) ==="
dotnet run --project tests/MidtransContractSmoke/MidtransContractSmoke.csproj --configuration Release --no-restore --runtime linux-x64

echo "=== EF MODEL MIGRATION CHECK ==="
ConnectionStrings__Postgres='Host=127.0.0.1;Port=1;Database=unused;Username=unused;Password=unused' \
  dotnet ef migrations has-pending-model-changes \
    --project src/Zetruv.Api/Zetruv.Api.csproj \
    --startup-project src/Zetruv.Api/Zetruv.Api.csproj \
    --configuration Release \
    --runtime linux-x64 \
    --no-build

echo "=== PRODUCTION PROVIDER / ENCRYPTION GUARDS ==="
bash scripts/smoke-production-provider-guard.sh

if [ "$HAS_DOCKER" -eq 1 ]; then
  echo "=== RUNTIME CONFIG / COMPOSE SMOKE ==="
  bash scripts/smoke-runtime-config.sh
fi

echo "=== PUBLISH HOSTED ARTIFACT ==="
mkdir -p artifacts
dotnet publish src/Zetruv.Api/Zetruv.Api.csproj \
  --configuration Release \
  --runtime linux-x64 \
  --self-contained false \
  -p:UseAppHost=false \
  --output artifacts/backend-publish
test -s artifacts/backend-publish/Zetruv.Api.dll

# docker-compose.hosted.yml bind-mounts this verified artifact at /app:ro,
# then mounts the persistent media volume at /app/media. Keep the mountpoint
# inside the artifact so Docker never has to mkdir inside a read-only bind.
mkdir -p artifacts/backend-publish/media
printf '%s\n' 'Reserved mountpoint for Zetruv persistent media volume.' > artifacts/backend-publish/media/MOUNTPOINT.txt
test -d artifacts/backend-publish/media
test -s artifacts/backend-publish/media/MOUNTPOINT.txt

du -sh artifacts/backend-publish
echo "=== HOSTED BACKEND PILOT PASSED ==="
