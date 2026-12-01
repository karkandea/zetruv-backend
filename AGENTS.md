# Zetruv Backend — agent instructions

- Use Buildkite hosted CI (zetruv-backend-build) for branch dev; keep feature work on isolated branches.
- Never run dotnet build, dotnet publish, or docker compose --build on the VPS for DEV.
- DEV deployment must consume a successful Buildkite publish artifact for the exact current dev commit, with all artifact checksums verified.
- The DEV runtime uses the official .NET 10 ASP.NET runtime image and a read-only bind mount of the hosted publish output; docker compose up must use --no-build.
- Keep main → staging separate until its hosted build and artifact delivery are verified.
- Preserve environment validation, isolated Postgres/media volumes, localhost-only API binding, health checks, and rollback.
- Do not add secrets, .env files, customer data, or local build output to Git.
