# Character deployment safety runbook

Scope: hu-development Supabase project `qmuydxryodysobrmwxor`, Worker `hu-api-development`, Static Assets Worker `hu-web`. Commands below describe later authorized rollout phases. Use a fresh operator shell, with tracing disabled. Verify Cloudflare account and Supabase project in the dashboards before any write. Use the exact approved bundle commits. Use Node 24, pnpm 10.34.9, Supabase CLI 3.4.0, Wrangler 4.168.0 and PostgreSQL client tools compatible with 17.

## Admission model

GoTrue signup policy controls creation of accounts via the Discord signup guard. Sign-in and OAuth callbacks remain separate. The `recette.allowed_users` table lists explicitly approved Auth subjects. Admission applies equally to authenticated Hono traffic and direct calls to the five public feature RPC facades. Business functions still verify sessions, linked player, ownership, revision and HRP capabilities. The gate grants no capability. Review and reopening grants remain independent.

| Mode                            | Account context and bootstrap | Feature reads                 | Feature writes                            |
| ------------------------------- | ----------------------------- | ----------------------------- | ----------------------------------------- |
| Closed or missing configuration | Existing behavior             | Unavailable                   | Unavailable                               |
| Read only                       | Existing behavior             | Nominative allowance required | Unavailable                               |
| Staff                           | Existing behavior             | Nominative allowance required | Nominative allowance plus existing checks |

The gate classifies operations explicitly and holds a shared transaction lock. Changes to the mode and nominative allowlist take the exclusive counterpart before changing any rows. An emergency close or access revocation takes effect after admitted calls finish and the operator transaction commits. This preserves each in-flight transaction's integrity. Wait for the command to succeed and verify with a previously admitted session. If the lock times out, treat the system as still open and retry from the known state while investigating admitted transactions. There are no automatic grants, signup changes or Discord role changes in this rollout.

The temporary PostgREST hook protects the period before the permanent gate is installed. It permits only the existing account-context and bootstrap RPC shapes and returns 503 for other Data API requests. The old and new API Worker need no client configuration change to reach the hook. Prove that the live gateway recognizes the hook before applying any migration. A conflicting pre-request hook is a hard stop. Hosted configuration may have settings outside PostgreSQL, so the runtime probes are mandatory even when the database inspection passes.

## Read-only commands

Run in the approved backend checkout. Provision `PGSERVICE=hu-development` in a local service file and use the secure password mechanism of your operator environment. Provide `HU_DB_URL` as an explicit TLS database URL with credentials resolved by your local password file where supported. A session pooler is a fallback when the direct endpoint is unavailable. Verify permissions during a read-only connection. Keep command tracing and verbose CLI logs disabled. The dashboard may be used to obtain connection information. Do not paste any secret into this runbook or into chat.

```bash
cd "$HU_API_DIR"
pnpm install --frozen-lockfile
psql -X -v ON_ERROR_STOP=1 -f scripts/deployment/inventory.sql
pnpm exec supabase migration list --remote="$HU_DB_URL"
pnpm exec supabase db push --remote="$HU_DB_URL" --skip-vault --dry-run
```

Expected starting inventory is seven migration versions on 17.12 and six character migrations plus the new gate pending. Compare the seven names and exact order of the pending files with the approved release. Stop on a changed ledger, an unexpected pre-request setting, drift, denied access, a missing restore scope or an unverified target. In the Supabase Dashboard, inspect API exposed schemas, editor privileges, Auth provider and hook settings. Keep `recette`, `hu_transition` and implementation schemas outside Data API exposure. Review only aggregate counts and policy metadata. In Cloudflare, record the active versions, account, service names and CORS configuration without copying bindings or secret values.

## Backup and recovery evidence

Use a no-cost logical backup retained in approved encrypted local storage. Do not assume automatic backups or PITR. Capture a consistent database archive and inventory. A custom archive is inspectable but has no confidentiality on its own. Encrypt while writing. Check available space and dates. Follow [Supabase backup guidance](https://supabase.com/docs/guides/platform/backups) for platform-owned schemas, Auth and Storage. Roles, extensions, service configuration, replication and object contents have separate restoration requirements. Verify this plan on a disposable restoration before proceeding. If the hosted role cannot export a required scope, pause. A synthetic review snapshot restore tests evidence preservation, and a database recovery rehearsal must also verify the managed environment's actual scope.

```bash
# Read-only on the source. Use a local directory with access restricted to operators.
umask 077
set -o pipefail
pg_dump --format=custom --no-owner --no-acl | age -r "$HU_BACKUP_RECIPIENT" -o "$HU_BACKUP_DIR/hu-development.dump.age"
sha256sum "$HU_BACKUP_DIR/hu-development.dump.age" > "$HU_BACKUP_DIR/hu-development.dump.age.sha256"
age -d -i "$HU_BACKUP_IDENTITY" "$HU_BACKUP_DIR/hu-development.dump.age" | pg_restore --list > "$HU_BACKUP_DIR/archive-manifest.txt"
```

Confirm included tables and metadata, including characters, reviews and external evidence, reopening requests if present, player references, Auth identities/sessions within authorized backup scope, and the migration ledger. Replaying the encrypted archive writes only to an isolated local database. Prepare required roles and extensions according to the manifest and allow only loopback. Use an explicit test service and verify its server address and database name before restoring. Check row counts, owned relationships, House links, timestamps and evidence values. Create a key recovery and retention record. Do not upload dumps to the artifact location.

```bash
# Writes to the disposable restore only. Never point this command at hu-development.
age -d -i "$HU_BACKUP_IDENTITY" "$HU_BACKUP_DIR/hu-development.dump.age" |
  pg_restore --dbname='service=hu-deployment-restore-local' --single-transaction --exit-on-error --no-owner --no-acl
```

## HU-009G-B. Database transition, closed

The commands in this section alter hu-development and require separate rollout authorization. Confirm the read-only checks, both candidate CIs, finalized backup rehearsal and agreed maintenance window. Keep all three UI flags false. If another writer or API uses the Data API, confirm that stopping its non-account routes is acceptable.

```bash
cd "$HU_API_DIR"
psql -X -v ON_ERROR_STOP=1 -f scripts/deployment/install-transition.sql
```

In the same authorized window, probe the live Supabase PostgREST gateway. A known route that exists before the migrations, such as `/rest/v1/houses?select=id&limit=0`, must return 503 and the hook's generic error. Use only the public publishable key in the request. Verify that the current player context and OAuth callback still work with an existing authorized test account. Avoid sending or printing real JWTs in evidence. If reload does not take effect, keep the database on seven migrations and stop. Do not proceed based on an unconfirmed SQL setting.

```bash
# Hosted write, only after the live hook has been confirmed.
pnpm exec supabase db push --remote="$HU_DB_URL" --skip-vault
psql -X -v ON_ERROR_STOP=1 -f scripts/deployment/inventory.sql
```

Expect exactly fourteen migration versions. Verify that the temporary hook still denies Data API feature traffic, and that the permanent gate reports `closed` with an empty allowlist. Compare inventories and all expected RLS and constraints. A partially applied batch stays behind the hook. Check ledger and logs, resolve the failed migration in a new approved migration if required, and move forward under the barrier. Keep fields with false external attestation intact.

## HU-009G-C. Coordinated runtime upgrade

Deploy the validated pair with every flag false. Confirm the expected Cloudflare account, active versions and API bindings first. Preserve the API Worker variables and its narrow CORS allowlist. The exact public frontend build settings are drawn from the corresponding project owner configuration. Only Supabase's publishable key is used in the browser.

```bash
# Local preview commands. They do not publish code.
cd "$HU_API_DIR"
pnpm build
pnpm exec wrangler deploy --name hu-api-development --dry-run
cd "$HU_WEB_DIR"
VITE_CHARACTER_LIFECYCLE_ENABLED=false VITE_STAFF_REVIEWS_ENABLED=false VITE_CHARACTER_REOPENING_ENABLED=false pnpm build
test -f dist/_headers
"$HU_API_DIR/node_modules/.bin/wrangler" deploy --config wrangler.jsonc --dry-run
```

After explicit authorization, publish in the order below. The frontend target is Workers Static Assets. Keep GitHub Pages on its separately built prototype.

```bash
# Hosted deployment. Execute only in HU-009G-C with separate approval.
cd "$HU_API_DIR"
pnpm exec wrangler deploy --name hu-api-development
cd "$HU_WEB_DIR"
"$HU_API_DIR/node_modules/.bin/wrangler" deploy --config wrangler.jsonc
```

In Cloudflare, verify the active versions and bindings. Verify API health, account context, callback, modules, fonts, images, dark/light themes, enforced CSP and CORS from the actual hosted origin. Inspect `/account` and `/auth/callback` headers as SPA fallbacks. Verify the flags and test with a known existing authorized account. Lift the temporary hook only after the permanent gate is proven closed, then repeat the probes through HTTP and direct PostgREST. A direct feature RPC should return `{ "status": "unavailable" }` for an authenticated call, and the Worker maps it to 503.

```bash
# Hosted configuration change, only after the above checks.
cd "$HU_API_DIR"
psql -X -v ON_ERROR_STOP=1 -f scripts/deployment/remove-transition.sql
```

If the old backend or frontend is brought back after unattested corrections exist, use a version that understands `externalEvidence.attested = false`. A frontend older than HU-009F-D rejects that history. Use a corrected reader while the gate remains closed. Only then move to the staff validation phase.

## HU-009G-D. Nominative staff verification and emergency stop

Obtain explicit authorization for each named test account. Verify the permanent Auth subject and existing link, then record the scope internally. In a private operator shell, populate `HU_TEST_USER_ID` from the trusted account record. Resolve HRP permission separately in `private.staff_capabilities`, with independent approval for each capability. Product auth and anonymous registration settings require separate decisions.

```bash
# Hosted access changes, only after individual approval.
cd "$HU_API_DIR"
psql -X -v ON_ERROR_STOP=1 -v user_id="$HU_TEST_USER_ID" -f scripts/deployment/allow-user.sql
psql -X -v ON_ERROR_STOP=1 -v previous=closed -v next=read_only -f scripts/deployment/set-mode.sql
```

Verify rejected, admitted, revoked and both HRP-capability cases through the real target. Confirm all write paths return 503 even with a valid allowed JWT in read-only mode. CORS should allow only expected web origins and methods. Verify no-store on authenticated results and check hosting and Worker logs for secret, identifier and content handling. Only after explicit approval move the gate to staff and deploy a reviewed frontend build with the approved combination of flags. If in doubt keep the gate in read-only mode and the flags false.

```bash
# Hosted changes. The first command enables writes for the nominative set.
psql -X -v ON_ERROR_STOP=1 -v previous=read_only -v next=staff -f scripts/deployment/set-mode.sql
# Nominative revocation, independent of the current JWT and HRP grants.
psql -X -v ON_ERROR_STOP=1 -v user_id="$HU_TEST_USER_ID" -f scripts/deployment/revoke-user.sql
# Emergency close. Set previous to the actual observed mode.
psql -X -v ON_ERROR_STOP=1 -v previous=staff -v next=closed -f scripts/deployment/set-mode.sql
```

Verify the revocation and close after the database transaction commits. A user revocation leaves ordinary sign-in available and removes feature admission even on an existing JWT. HRP revocation only removes its corresponding capability. For compromise of an Auth account, follow the authorized Supabase session revocation procedure as a separate action. For recovery, close the gate before reverting assets, use a compatible reader, keep the ledger and histories and restore availability by rolling forward. Reopen only after fresh evidence, with an explicit change to read-only first. Remote restore is a last resort requiring authorization, reconciliation of writes after backup and an accepted recovery point.
