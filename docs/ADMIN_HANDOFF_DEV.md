# Admin API handoff — DEV

Status: **DEV acceptance only**. STAGING remains untouched until DEV is accepted.

## Target topology

\`\`\`text
admin-dev.zetruv.com
        |
        v
api-dev.zetruv.com
        |
        v
zetruv_dev
\`\`\`

Temporary compatibility during frontend migration:

\`\`\`text
admin.zetruv.dualangka.com -> api-dev.zetruv.com
\`\`\`

## DEV contract

| Purpose | Value |
| --- | --- |
| Admin frontend primary origin | \`https://admin-dev.zetruv.com\` |
| Admin frontend legacy origin | \`https://admin.zetruv.dualangka.com\` |
| API base URL | \`https://api-dev.zetruv.com\` |
| Canonical CMS prefix | \`/api/v1/cms\` |
| Login | \`POST /api/v1/cms/auth/login\` |
| Logout | \`POST /api/v1/cms/auth/logout\` |
| Backend branch | \`dev\` |
| Database | \`zetruv_dev\` |
| Bootstrap admin email | \`admin-dev@zetruv.com\` |

The admin frontend only receives the API base URL, API contract, and a DEV test login shared separately. Do not expose the backend \`.env\`, PostgreSQL credentials, JWT signing key, webhook secrets, Docker, or VPS access to the frontend.

## Frontend environment

Use:

\`\`\`env
VITE_API_BASE_URL=https://api-dev.zetruv.com
\`\`\`

New DEV admin work must use the canonical \`/api/v1/cms\` routes. The old \`/api/v1/admin\` aliases are compatibility routes, not the target integration.

## Authentication

Login request:

\`\`\`http
POST /api/v1/cms/auth/login
Content-Type: application/json
\`\`\`

\`\`\`json
{
  "email": "admin-dev@zetruv.com",
  "password": "<shared separately>"
}
\`\`\`

Successful login sets the \`__Secure-zetruv-cms-session\` cookie with \`HttpOnly\`, \`Secure\`, \`SameSite=Lax\`, and \`Path=/api/v1/cms\`. The response body contains only \`expiresAt\`, \`email\`, and \`role\`; the JWT is never exposed to JavaScript or persisted in localStorage/sessionStorage.

The admin frontend must call CMS APIs with \`credentials: "include"\`. Do not send an \`Authorization: Bearer\` header. Browser-side session metadata is stored in sessionStorage only; it contains no credential. Logout calls \`POST /api/v1/cms/auth/logout\` and clears the cookie.

The API revalidates the admin account against the database on every CMS request. Deactivated accounts or changed roles are rejected immediately. Admin login is rate-limited to 5 attempts per 15 minutes per source IP. Admin JWT lifetime is 60 minutes.

## CORS

DEV accepts exactly these admin origins during migration and allows credentialed requests:

- \`https://admin-dev.zetruv.com\`
- \`https://admin.zetruv.dualangka.com\` (temporary legacy)

Wildcard CORS must not be used.

## Acceptance

After deploying DEV runtime configuration, run:

\`\`\`bash
bash scripts/smoke-admin-handoff-dev.sh
\`\`\`

PASS requires:

1. CORS accepts the new DEV admin origin and allows credentials.
2. A protected CMS request without a session cookie is rejected.
3. Canonical CMS login sets a Secure, HttpOnly session cookie and does not return a JWT in JSON.
4. The cookie can access \`GET /api/v1/cms/orders\` without a bearer header.
5. Logout clears the cookie and the next protected request is rejected.
6. The legacy admin origin remains accepted during cutover.

After this passes, backend Admin DEV is ready for the frontend/admin deployment to \`admin-dev.zetruv.com\`.
