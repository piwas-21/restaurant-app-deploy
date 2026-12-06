# RUMI + Sofra — Deployment & Rollback runbook

Canonical runbook for deploying and rolling back the restaurant app on the
production and staging hosts. Each Netcup host runs Docker Compose and pulls
CI-built images from GHCR. The app repositories link here.

> **Audience:** anyone promoting a release or responding to a bad deploy.
> **New or replacement box:** see [Box setup](#box-setup).

---

## Topology

```
merge to main ─► build-image.yml ─► GHCR (:latest, :sha-<commit>) ─► deploy.yml ─► SSH ─► box: deploy.sh
 (app repo)       (build + push)        (image registry)            (auto/manual)        (pull + up -d)

infra change on main ─► sync-to-box.yml (prod) + sync-to-staging.yml (staging) ─► rsync ─► /opt/rumi/deploy
```

- **Two app repos, one box.** `restaurant-app-backend` and `restaurant-app-frontend`
  each build their own image and each have their own `deploy.yml`. A deploy from
  one repo overrides only **that repo's image tag**. `deploy.sh` then runs Compose
  `pull` and `up -d` for the **whole legacy stack**; any service whose pinned image
  or configuration changed can also be recreated. Verify both app revisions.
- **This repo is the source of truth for infra files** (compose, Caddyfile,
  `deploy.sh`, scripts). The sync workflows copy infra changes on `main` to
  plain directories on the boxes. Changes limited to `README.md`,
  `DEPLOYMENT.md` and `.gitignore` do not trigger sync.
- **Image tags.** Every push to `main` publishes `latest` (moving) and
  `sha-<40-hex-commit>` (immutable). Rollbacks target the immutable `sha-` tag.
- **`.env` on the box pins what's running:** `BACKEND_TAG` / `FRONTEND_TAG`.
  `deploy.sh` persists whatever tag it deploys, so a rollback survives restarts
  and the next real release moves the service forward again.
- **Keep the box `.env` readable and writable by the deploy user (`rumi`).**
  `deploy.sh` reads it and updates the image tag before starting Compose. A
  root-owned mode-640 file can pass a root-side inspection but fail the normal
  CI SSH deploy before any container changes. After a root-side edit, restore
  `rumi:rumi` ownership and mode 600, then verify access as `rumi`.

### Box setup

On a new or replacement host, use [`provision.sh`](provision.sh) to set up
Docker, rsync and the deploy user, then populate `/opt/rumi/deploy`.
Treat the deploy account as a privileged operator identity. It has Docker
access and a passwordless `chown -h` sudo rule with a wildcard argument. Use
a dedicated CI SSH key with a verified host key.
See the [production sync workflow](.github/workflows/sync-to-box.yml) and
[staging sync workflow](.github/workflows/sync-to-staging.yml) for the CI SSH
settings each box uses.
For a fresh production stack, run [`gen-secrets.sh`](gen-secrets.sh) from the
deploy directory to scaffold the box-local settings from the production
templates. Fill the script's remaining configuration prompts. For a
replacement carrying tenant data, follow [Backups & restore](#backups--restore).
For the app staging templates and bring-up, see [Staging environment](#staging-environment-separate-box).

The box pulls CI-built images from GHCR. Use approved read-only registry access
for packages that require authentication. Keep the package's approved visibility.
Frontend `NEXT_PUBLIC_*` values are set at image build time.
When configuring Google sign-in, register the site's public HTTPS origin on the
web OAuth client. See [Google's web sign-in setup](https://developers.google.com/identity/gsi/web/guides/get-google-api-clientid).

For a fresh stack, verify migrations and admin login, then rotate bootstrap
credentials before opening the site. The commissioning checks also cover public
HTTPS, configured sign-in methods, upload and display, and live order updates.

---

## Staging environment (separate box)

A **second, independent Netcup box** (`159.195.34.105`, Netcup hostname
`v2202607374190477434.megasrv.de` — SSH/DNS only, **never a TLS name**) runs the
same stack as a staging/rehearsal environment, fully isolated from the client's
prod box. It is reached on the web as **`https://staging.fooderist.com`**.
Use this environment to validate app changes before promoting them to
production tenants.

**Recreate Caddy after changing the main Caddyfile.** Rsync replaces the inode of the
single-file bind mount. Use the locked recreation command under “Updating infra files”
and verify the applied policy with `curl -sI`. Tenant snippets use a separate directory
mount and apply through the locked tenant route update described below.

**How staging differs from prod — three files only:**
- `Caddyfile.staging` — same routing, different site address
  (`{$STAGING_DOMAIN}` = `staging.fooderist.com`, a zone we control and whose A
  record points at this box, so Caddy can answer the ACME HTTP-01 challenge).
  **Do not put the box's `*.megasrv.de` hostname here** — that zone is the
  provider's, no challenge can be served in it, so Caddy holds no certificate for
  it and every HTTPS handshake for that name is aborted with `tlsv1 alert internal
  error` (deploy #146). Selected via
  `CADDYFILE=./Caddyfile.staging` in the staging box's `.env` — the compose file
  (`docker-compose.prod.yml`) and `deploy.sh` are **shared, unchanged**.
- `.env.staging.example` → the box's `.env`: `FRONTEND_TAG=staging`,
  `BACKEND_TAG=staging`, fresh Postgres creds.
- `app-secrets.staging.example.json` → the box's `app-secrets.json`: staging URLs,
  CORS = the staging origin, and email via `onboarding@resend.dev` so staging
  **cannot dent rumirestaurant.ch's sending reputation**.

**Image model:** staging tracks `develop`; **both** services pin their repo's
moving **`:staging`** tag, published on every `develop` push. The **frontend**
`:staging` image differs from prod's (it bakes staging `NEXT_PUBLIC_*` at build
time); the **backend** image is domain-agnostic (URLs/CORS come from
`app-secrets.json`), so its `:staging` tag is just an alias for the same `develop`
build's `:sha-<commit>`. **Do not pin `BACKEND_TAG=latest`** — since 2026-07-16
`:latest` means `main` (prod), so it would roll staging back to prod code on
deploy (the `:latest` fix gated it to `main`; backend + frontend both publish
`:staging` from `develop`).

**First-time bring-up (once the box is provisioned):**
```bash
# 1. Provision as root. Before step 2, install the approved SSH public key
#    for the rumi deploy user and verify that user can connect.
ssh root@159.195.34.105 'bash -s' < provision.sh
# 2. Seed infra files manually for first bring-up:
rsync -az --exclude='.git/' --exclude='.env' --exclude='app-secrets.json' \
  ./ rumi@159.195.34.105:/opt/rumi/deploy/
# 3. On the box: scaffold .env + app-secrets.json FROM THE STAGING TEMPLATES with
#    fresh random secrets (gen-secrets skips files that already exist, so let it
#    create them — do NOT pre-copy):
ssh rumi@159.195.34.105
cd /opt/rumi/deploy
ENV_EXAMPLE=.env.staging.example SECRETS_EXAMPLE=app-secrets.staging.example.json ./gen-secrets.sh
#   then edit .env (DEV_PORTAL_AUTH_HASH) + app-secrets.json (ResendApiKey, AdminEmail).
#   CADDYFILE / STAGING_DOMAIN / FRONTEND_TAG=staging are already set by the template.
# 4. Dozzle login must exist BEFORE the stack starts, or Docker creates a directory at
#    the bind-mount path and dozzle fails to start:
docker run --rm amir20/dozzle:v10.6.6 generate admin --name 'RUMI Staging Ops' --password 'CHOOSE_ONE' > dozzle-users.yml
#    WARNING: that `>` truncates. To ADD a second operator later, never re-run this
#    line — append/merge instead (same recipe as prod: DEPLOYMENT.md §Viewing logs
#    in the browser (Dozzle) → "Adding another operator"). A lost password is
#    unrecoverable (bcrypt) and regenerating drops every other user.
# 5. Deploy. FIRST make sure STAGING_DOMAIN resolves to this box (A record in a zone
#    we control, ttl>=7200 — use ./domainio-dns.sh); Caddy needs it for ACME:
./deploy.sh
```
Verify that `https://staging.fooderist.com/api/health` returns 200 and that
`https://staging.fooderist.com/` serves the app. If the root returns 307, check
that its Location points to a canonical locale on the same origin and that
page returns 200.
The box's `*.megasrv.de` hostname serves **no** TLS and never will — see the
site-address note above.

**Auto-sync:** `sync-to-staging.yml` copies infra changes on `main` using the
`STAGING_*` repository secrets. Use `workflow_dispatch` for an explicit
re-sync.

### Classic staging hostname overlap

Use `app-staging.sofrapiwas.com` as a second address for Classic staging.
The staging control plane keeps `staging.sofrapiwas.com`. Before enabling the
alias, verify its authoritative and public DNS records point to the staging
box and that no tenant or control-plane site owns the name.

1. Sync the released configuration to the staging box. Keep
   `STAGING_DOMAIN=staging.fooderist.com` and set
   `STAGING_APP_ALIAS=app-staging.sofrapiwas.com` in the staging-box `.env`.
   Allow both exact HTTPS origins in the staging backend's CORS settings.
2. On the staging box, validate the Compose configuration and the candidate
   Caddyfile with the staging environment. Recreate Caddy to pick up the
   environment and replaced bind-mounted file. Keep the current frontend
   image and the existing staging provider routes in service during this step.

   ```sh
   docker compose -f docker-compose.prod.yml config --quiet
   docker compose -f docker-compose.prod.yml run --rm --no-deps caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
   ./recreate-caddy.sh
   ```

3. From outside the box, verify trusted TLS and health on both origins, and
   compare the frontend and backend commits from `/api/frontend/version`.
   Confirm the alias serves `X-Robots-Tag: noindex, nofollow, noarchive`.
   Check uploads and SSE, the `/dev-portal` authentication challenge, and that
   both the control-plane staging and Demo hosts still serve their workloads.

   ```sh
   ./verify-env.sh staging --dns-audit "$STAGING_IPV4" "$RESOLVER_ONE" "$RESOLVER_TWO"
   ./verify-env.sh https://app-staging.sofrapiwas.com --dns-audit "$STAGING_IPV4" "$RESOLVER_ONE" "$RESOLVER_TWO"
   ```

   Set `STAGING_IPV4` from the staging box inventory and use two independent recursive
   resolver IPv4 addresses with `dig` installed. The audit reports the address used by
   the local client, each resolver's A record, and HTTPS health at the expected box
   address with the original hostname and normal TLS verification. A DNS failure still
   fails the cutover check when the pinned HTTPS origin is healthy. Before enabling the
   alias, the DNS diagnostics can be used even if its HTTPS certificate is pending.

The overlap does not change the frontend build's primary origin. Before
changing `STAGING_PUBLIC_URL` and rebuilding the staging image, save the prior
image digest, add the Google OAuth authorized origin, and verify sign-in,
checkout callbacks, email links and E2E credentials on the new hostname.
Check existing Stripe or other provider deliveries before changing webhook
endpoints. Keep the old API route available during provider migration and
verify the printer staging connection before retiring the legacy hostname.

To roll back the alias before rebaking the frontend, clear `STAGING_APP_ALIAS`
and run `./recreate-caddy.sh` on staging. Re-run the legacy health check. Retain the
legacy DNS and provider endpoints throughout the overlap.

### Sofra marketing site (staging box only)

The staging box also serves the Sofra landing page (`https://sofrapiwas.com`,
image `ghcr.io/piwas-21/sofra`) — see the `sofra` service in
`docker-compose.prod.yml`. It is gated behind the `sofra` compose profile: the
staging box sets `COMPOSE_PROFILES=sofra` (plus `SOFRA_DOMAIN`,
`SOFRA_WWW_DOMAIN`, and the waitlist vars — see `.env.staging.example`) in its
`.env`; prod sets none of them, so nothing changes there. Before enabling/updating a
Sofra service, run `python3 ./verify-sofra-catalogue-env.py` on that box, then roll out
with `docker compose -f docker-compose.prod.yml up -d sofra` and remember a changed
`Caddyfile.staging` needs the locked Caddy recreation under “Updating infra files”.
Verify `https://sofrapiwas.com/en` (200) and the RUMI staging URL
still healthy.

#### Sofra control plane (partner program — DB + migrations)

The separate, opt-in Uber test-app receiver uses its own gateway container/database, not this control plane
or a tenant backend. See [channel sandbox webhook](docs/runbooks/channel-sandbox-webhook.md) for staging-only
deployment, signature verification, receipt readback and the primary webhook setup gate.

The sofra app has its own database (`sofra` DB + role) on the shared postgres
container (sofra ADR-008). One-time setup:

```bash
cd /opt/rumi/deploy
# role + database (password = SOFRA_DB_PASSWORD from .env)
docker compose -f docker-compose.prod.yml exec postgres \
  psql -U rumi -d postgres -c "CREATE ROLE sofra LOGIN PASSWORD '<SOFRA_DB_PASSWORD>'" \
                            -c "CREATE DATABASE sofra OWNER sofra"
```

**Every release that ships migrations** (founder-run — migrations never run on
container start):

```bash
docker pull ghcr.io/piwas-21/sofra:migrate
docker run --rm --network deploy_rumi \
  -e DATABASE_URL="postgresql://sofra:<SOFRA_DB_PASSWORD>@postgres:5432/sofra" \
  ghcr.io/piwas-21/sofra:migrate          # = prisma migrate deploy
python3 ./verify-sofra-catalogue-env.py
docker compose -f docker-compose.prod.yml up -d sofra
```

#### Shared curated catalogue (separate database and role)

Both `sofra` and `sofra-staging` read one Sofra-owned catalogue database through the
restricted `sofra_catalogue_reader` role. This database is separate from the control
plane's `sofra` and `sofra_staging` databases. The runtime role can select only the
published views; migrations and manifest synchronization use the owner role from a
one-off container. Set `SOFRA_CATALOGUE_READER_PASSWORD` and
`SOFRA_CATALOGUE_OWNER_PASSWORD` in the box `.env` (placeholders are in
`.env.staging.example`). Every box that enables either Sofra compose profile must set
`CATALOGUE_READ_RATE_LIMIT_MAX_REQUESTS` and
`CATALOGUE_READ_RATE_LIMIT_WINDOW_MS` to positive safe integers. The sample
configuration uses 300 requests per 900000 milliseconds. Run
`python3 ./verify-sofra-catalogue-env.py` on each box before a Sofra rollout; it checks
the resolved values passed to both services without printing secrets. It also checks
the database pool settings against the app's bounds and verifies both services match.
Pool tuning is optional: Compose supplies defaults of 5 connections, 2000 ms connection
timeout, and 30000 ms idle timeout. Overrides must keep connections within 1–10,
connection timeout within 100–60000 ms, and idle timeout within 1000–600000 ms.
Missing or invalid rate-limit values fail the preflight and make catalogue API reads
return 503; the app has no fallback rate limit. Invalid pool overrides also fail the
preflight. Both box `.env` files have the sample rate limits as of 2026-09-27;
`verify-sofra-catalogue-env.py` passed on each box after the deploy release synced.
The staging box also has the separate catalogue database and owner/reader roles.
The staging catalogue schema was migrated and its restricted reader was verified on
2026-09-27. The six starter manifests remain unpublished drafts pending restaurant
operator, editorial, rights, and locale review. A staging backup was restored into
a disposable Postgres container and verified on 2026-09-27.

Tenant backends discover/import through the Sofra public catalogue API. Set
`CATALOGUE_API_BASE_URL` in the box `.env` for the main RUMI backend and
`TENANT_CATALOGUE_API_BASE_URL` in each managed tenant's own `.env`; Compose maps
both to `Catalogue__ApiBaseUrl`. Use `https://sofrapiwas.com` for production
tenants and `https://staging.sofrapiwas.com` only for develop/demo tenants.
The tenant setting is intentionally independent of the box setting because
production tenants also run on the staging box. It is preserved on
re-provision. Leaving either value empty closes catalogue discovery/import for
that instance; existing menu and order routes continue to work.

Reusable option-set apply/update is a separate tenant rollout. The main backend
reads `OPTION_SET_MATERIALIZATION_ENABLED` from the box `.env`; managed tenants
read `TENANT_OPTION_SET_MATERIALIZATION_ENABLED` from their own `.env`. Both map
to `TenantFeatures__OptionSetMaterializationEnabled` and default to `false`.
Set `true` only for a verified pilot tenant, re-provision that tenant to render
its Compose file, then force-recreate its backend. Read back
`/api/tenant/features` and require `optionSetMaterializationEnabled: true`
before testing apply/update. The demo tenant on staging can be enabled without
enabling the production tenants on the same box. Set the value back to `false`
and recreate its backend to stop further apply/update jobs; existing guest
menu and order paths remain available.

Required-sauce validation has its own restaurant-scoped switch. The main backend
reads `ENFORCE_SAUCE_MINIMUM` from the box `.env`; managed tenants read
`TENANT_ENFORCE_SAUCE_MINIMUM` from their own `.env`. Both map to
`TenantFeatures__EnforceSauceMinimum` and default to `false`. Re-provision a
managed tenant after changing its value; provisioning recreates its backend.
For a direct `.env` edit outside provisioning, recreate that backend explicitly.
Read back `/api/tenant/features`. Enable this only after the restaurant's
legacy and current order clients have passed the sauce-choice checks.

One-time database and role setup on the Sofra box:

```bash
cd /opt/rumi/deploy
docker compose -f docker-compose.prod.yml exec postgres \
  psql -U rumi -d postgres \
    -c "CREATE ROLE sofra_catalogue_owner LOGIN PASSWORD '<SOFRA_CATALOGUE_OWNER_PASSWORD>'" \
    -c "CREATE ROLE sofra_catalogue_reader LOGIN PASSWORD '<SOFRA_CATALOGUE_READER_PASSWORD>'" \
    -c "CREATE DATABASE sofra_catalogue OWNER sofra_catalogue_owner" \
    -c "GRANT CONNECT ON DATABASE sofra_catalogue TO sofra_catalogue_reader"
```

Apply its handwritten migrations independently of the control-plane migration. Use the
image that contains the code being released; catalogue migrations are additive and the
runtime never runs them at startup.

```bash
docker pull ghcr.io/piwas-21/sofra:migrate
docker run --rm --network deploy_rumi \
  -e CATALOGUE_DATABASE_URL="postgresql://sofra_catalogue_owner:<SOFRA_CATALOGUE_OWNER_PASSWORD>@postgres:5432/sofra_catalogue" \
  ghcr.io/piwas-21/sofra:migrate \
  sh scripts/catalogue/migrate-deploy.sh
```

The checked-in manifest set is intentionally unpublished until operator/editorial review
is recorded. Validate the draft set without writing it to the catalogue database:

```bash
docker run --rm --network deploy_rumi \
  ghcr.io/piwas-21/sofra:migrate node scripts/catalogue/validate-manifests.mjs
```

The validator prints manifest counts, per-revision locale coverage and blockers. The
sync command leaves unpublished drafts in version-controlled source and does not insert
them. After restaurant-operator, editorial, rights and locale review, mark a manifest
reviewed and published and rerun sync. In one transaction it inserts the immutable
revision and appends the publication event; it rejects changed content at an existing
revision. Withdrawing a public revision requires an explicit withdrawal manifest.
After those checks pass, run the publisher with the owner credential:

```bash
docker run --rm --network deploy_rumi \
  -e CATALOGUE_DATABASE_URL="postgresql://sofra_catalogue_owner:<SOFRA_CATALOGUE_OWNER_PASSWORD>@postgres:5432/sofra_catalogue" \
  ghcr.io/piwas-21/sofra:migrate node scripts/catalogue/sync-manifests.mjs
```

For a develop release, use the `:migrate-staging` image for both one-off commands. Then start the
control-plane profiles with `docker compose -f docker-compose.prod.yml up -d sofra`
and, when opted in, `up -d sofra-staging`.

The admin-only `GET /api/admin/catalogue/health` probe reports catalogue view
availability and database latency. It is intentionally separate from public
`/api/health`, which remains dependency-free. If this database is unavailable, template
suggestions/imports return 503; existing menus, baskets and orders use tenant databases
and keep working.

The nightly box backup already includes the catalogue in the full `pg_dumpall`; when
the database exists, `backup-dump.sh` also writes a standalone custom-format
`dumps/catalogue-<ts>.dump`. The whole dumps directory is sent off-box by
`backup-offsite.sh`. Rehearse an artifact without connecting to the live server:

```bash
./verify-catalogue-backup.sh /opt/rumi/backups/dumps/catalogue-<ts>.dump
```

The check restores to a disposable `postgres:16` container and confirms the catalogue
schema, revision table, and published views exist. Zero stored revisions are valid while
the starter manifests remain source-only drafts. It checks that the runtime role can
read both published views and has no base-table access or write permissions. Exercise
both an empty catalogue and a synthetic one-revision archive locally with:

```bash
./tests/catalogue-backup-restore.sh
```

#### Sofra STAGING control plane (develop-tracking)

A second control plane at `staging.sofrapiwas.com`, on the same box and the same shared
postgres, with its **own database** — so the deployed control plane can be exercised
without touching production data. Opt in with `sofra-staging` in `COMPOSE_PROFILES`.

Why it exists: the sofra repo's own e2e suite is already unmocked (real build, real
Postgres, a real Mollie **test-key** payment), but it runs locally. It cannot see the
things that only exist once deployed — env wiring, the founder-run migrate one-off,
Caddy, and the actually-published image.

One-time setup:

```bash
cd /opt/rumi/deploy
# role + database (password = SOFRA_STAGING_DB_PASSWORD from .env)
docker compose -f docker-compose.prod.yml exec postgres \
  psql -U rumi -d postgres -c "CREATE ROLE sofra_staging LOGIN PASSWORD '<SOFRA_STAGING_DB_PASSWORD>'" \
                            -c "CREATE DATABASE sofra_staging OWNER sofra_staging"
```

Every develop merge that ships migrations (same founder-run rule as prod, against the
**`:migrate-staging`** image so the schema matches develop, not main):

```bash
docker pull ghcr.io/piwas-21/sofra:migrate-staging
docker run --rm --network deploy_rumi \
  -e DATABASE_URL="postgresql://sofra_staging:<SOFRA_STAGING_DB_PASSWORD>@postgres:5432/sofra_staging" \
  ghcr.io/piwas-21/sofra:migrate-staging
python3 ./verify-sofra-catalogue-env.py
docker compose -f docker-compose.prod.yml pull sofra-staging
docker compose -f docker-compose.prod.yml up -d sofra-staging
```

**Box `.env` keys** — `SOFRA_STAGING_DB_PASSWORD`, `SOFRA_STAGING_AUTH_SECRET` (its own,
never prod's — a shared secret would make a staging session valid on sofrapiwas.com),
`SOFRA_STAGING_DOMAIN=staging.sofrapiwas.com`, and `MOLLIE_API_KEY_TEST` (the **test**
key; the service maps it to `MOLLIE_API_KEY`).

**Left unset on purpose** — each is a live capability on prod that a staging copy would
aim at the real world: `PROVISION_GITHUB_TOKEN` (would open real registry PRs),
`RESEND_API_KEY` (would email real people), `PRINTER_TELEMETRY_SECRET`, `CRON_SECRET`
(the retention sweep is data-loss class). Do not copy the prod values across.

Not indexed: `robots.ts` disallows everything when the baked `NEXT_PUBLIC_SITE_URL` is
not the canonical host, and Caddy adds `X-Robots-Tag: noindex` for crawlers that skip
robots.txt. The staging image is its own bake for exactly this reason.

**Confirming what is actually deployed** (either sofra environment): `curl -s https://<host>/api/health`
returns the commit the running image was baked from —

```bash
curl -s https://staging.sofrapiwas.com/api/health
# {"status":"ok","service":"sofra-control-plane","version":"<sha>","builtAt":"…"}
```

Use it to confirm a rollout landed, or which build to roll back to. `status: "ok"` means the
process serves HTTP — it does **not** mean the database is reachable, by design.

Verify with the suite, not by hand — `npm run test:e2e:staging` in the sofra repo
(`tests/e2e/staging-live.spec.ts`). It checks the entry points serve, that staging is
noindex in **both** robots.txt and the header while production is still crawlable, that an
admin can sign in (which is what proves the box env reached the container and the migrate
one-off actually ran), that a Mollie key is wired in, and — asserted positively — that
provisioning is still DISARMED. It is read-only: no account, no payment, no row.

It needs `STAGING_ADMIN='{email: …, password: …}'` in the sofra repo's gitignored `.env`.
**The quotes are load-bearing**: `scripts/e2e-suite.sh` sources that file with
`set -a && . ./.env`, and bash reads an unquoted brace value as an assignment followed by a
command, which kills the whole local e2e suite under `set -euo pipefail`.

Do not run the rest of the Playwright directory against this host — those specs mutate
(real signups, real test-key payments). `playwright.config.ts` enforces the split both
ways, so an `E2E_REMOTE` run cannot reach them however it is invoked.

---

**One-time admin seed** (then use the site's "Forgot password" to set your own):

```bash
docker run --rm --network deploy_rumi \
  -e DATABASE_URL="postgresql://sofra:<SOFRA_DB_PASSWORD>@postgres:5432/sofra" \
  -e ADMIN_EMAIL=<founder email> -e ADMIN_NAME=Founder -e ADMIN_PASSWORD=<throwaway ≥12 chars> \
  ghcr.io/piwas-21/sofra:migrate node scripts/seed-admin.mjs
```

Verify: `https://sofrapiwas.com/login` 200, sign-in works, and the RUMI
staging URL still healthy. The sofra DB is covered by the nightly
cluster-wide `pg_dumpall` (see §Backups & restore).

---

## Tenant provisioning (S14 v1 — sofra ADR-001/003/007)

### Optional menu translation provider

The backend's translation workbench always supports manual review. Provider generation is disabled in both the main stack and tenant template by default. Once the provider's billing, processing region and tenant-data terms are approved, set the four `TRANSLATION_ASSISTANCE_*` values in the main box `.env`, or the four `TENANT_TRANSLATION_ASSISTANCE_*` values in that tenant's own `.env`: enable the switch, mark data approval, supply the HTTPS Responses API URL and a secret API key. Recreate only that backend container and read back its four resolved settings without printing the key. Existing tenants' `.env` files are preserved by re-provisioning; the Compose defaults keep any missing values disabled. Never copy one tenant's approval into another tenant's `.env`.

The workbench persists suggestion review separately from guest menu text. A failed or disabled provider leaves manual editing and Save available. Keep both switches false until the backend translation release and approval are in place.

Each tenant is its **own compose project** (backend + frontend + redis) behind
the box's shared Caddy and Postgres, stamped out by `provision-tenant.sh` from
the committed registry (`tenants/registry.yml`). Founder-operated; the control
plane later calls the same scripts (ADR-003 — no parallel mechanism).

**Provision a tenant (in order):**

1. **Registry**: add the tenant to `tenants/registry.yml` (slug, domain, db,
   tags, currency/languages/modules, `city` for the seeded RestaurantInfo
   identity), PR → merge → sync to the box.

   **`locale`** (optional): the BCP-47 tag that formats prices — absent = `de-CH`.
   Say it for any tenant outside Switzerland: `currency: EUR` alone renders
   `EUR 8.00`, and `locale: fr-FR` renders `8,00 €`. It is baked into the bundle,
   so it is set at **build** time and changing it later is an image rebuild.

   **`base_domain`** (optional, §D1): the zone a `domain_mode: subdomain` tenant
   lives under. **Absent = `sofrapiwas.com`**, which is what every existing entry
   means — set it only when a reseller partner hosts the client under his own
   domain, and read the registry header's three caveats first (no wildcard; the
   host must be exactly `{slug}.{base_domain}`; it contradicts `domain_mode: byo`
   and provisioning refuses the pair). For an exact custom hostname whose first label
   differs from the existing tenant key, use `domain_mode: byo` without `base_domain`.
   This also covers partner-provided hostnames; keep the internal tenant key stable.

   **`template`** (optional, frontend ADR-006 / S15 T2): the tenant's UI
   template — `classic` (the current RUMI look) or `craft`; absent = `classic`.
   `provision-tenant.sh` validates it (any other value fails loudly) and renders
   it into the tenant `.env` as `NEXT_PUBLIC_TEMPLATE`. It is consumed at
   frontend **image build** via the `build-tenant-image.yml` `template` input +
   Dockerfile ARG (shipped 2026-07-10, frontend #165; `craft` is buildable
   since frontend #166 — its full T3 DoD is still in progress).

   **`pwa_theme_color` / `pwa_background_color`** (optional, quoted `"#rrggbb"`,
   frontend #644): the installed-app palette — the browser/OS chrome around the app
   on a phone home screen, and the splash colour while it boots. **Absent defaults to
   RUMI red `#c00000` and white**, the classic template's palette, so a tenant whose
   brand is not red and who leaves these unset ships another restaurant's red around
   their own app. Set **both** for any tenant with its own palette. They are baked at
   frontend **build** time like `template`, so changing them on a live tenant is a
   rebuild plus a re-provision, not a registry edit that applies itself. Quote the
   value or YAML reads `#...` as a comment. Their sibling — the home-screen **icons**
   — is not a registry field: it is the six-file branding archive/dir given to
   `build-tenant-image.yml`, and since frontend #644 an archive with `icon.svg` but
   without all three manifest PNGs **fails the build** instead of putting the platform
   icon on a tenant's customers' phones.
   For a bootstrap identity kept off the registry, use `admin_email_env` instead of
   `admin_email`, naming a box `.env` key prefixed `TENANT_BOOTSTRAP_`. Set one bare
   email address under that key before provisioning. Resolution rejects missing,
   duplicate or malformed settings before creating anything; it never evaluates
   dotenv text. Existing literal registry identities keep their current behavior.

2. **DNS**: subdomain tenants under **our** base domain ride the
   `*.sofrapiwas.com` wildcard A record (already points at the staging box, added
   2026-07-06 via `./domainio-dns.sh add-a sofrapiwas.com '*' 159.195.34.105`).
   BYO domains need their own A record + nothing else — the same script
   provisions them.

   **A tenant under a PARTNER's base domain** (`base_domain:` in the registry —
   `obresse.solutioneva.com`, SOFRA-PARTNER-FLEXIBILITY-PLAN §D1) has **no
   wildcard and cannot be given one**: domainio resells ResellerClub's
   nameservers and cannot host a zone it holds no order for, so a delegated
   subzone is impossible rather than merely unbuilt (O-D1). The partner
   publishes **one A record per client** — `<slug>` → the box IP, TTL ≥ 7200 —
   **before** you provision. `provision-tenant.sh` still only *warns* when it
   does not resolve (a fresh record may be propagating, Caddy retries issuance,
   and refusing would abort re-provisions of live tenants), but it prints the
   exact record to publish and repeats the whole block as the **last** thing the
   run says. Treat that block as a stop sign: a tenant with no A record is fully
   built, running, and answers every visit with a TLS error.
3. **Frontend image**: `NEXT_PUBLIC_*` are baked per domain, so build the
   tenant's image first (frontend repo):
   `gh workflow run build-tenant-image.yml -f tenant_domain=<domain> -f image_tag=tenant-<slug> -f restaurant_name="<registry name>" -f template=<registry template> -f currency=<registry currency> -f locale=<registry locale> -f pwa_theme_color=<registry pwa_theme_color> -f pwa_background_color=<registry pwa_background_color>`
   — `restaurant_name` bakes the page-metadata `<title>` (frontend #125 part 1);
   `template` bakes the UI template (ADR-006, default `classic`); `currency`
   bakes `NEXT_PUBLIC_TENANT_CURRENCY` for all displayed prices (frontend #169,
   default `CHF` — pair it with the registry `currency:` field, whose backend
   half `TENANT_CURRENCY` → `Localization__Currency` ships via the tenant
   compose template since #33); `locale` bakes `NEXT_PUBLIC_TENANT_LOCALE`, which
   decides where that currency's symbol goes and how the amount is punctuated
   (frontend #694, default `de-CH` — `EUR 8.00` under de-CH, `8,00 €` under
   fr-FR, so a non-Swiss tenant must pass it); the two `pwa_*` colours bake
   the web-app manifest
   palette, whose default is **RUMI red** (see the registry field above). All of them
   are optional (defaults preserve old dispatches) but every real tenant should pass
   the registry values — and a non-red tenant that omits the palette gets no error,
   just RUMI's colour on its customers' phones. The ADR-012 chain
   (`provision-on-registry-merge.yml`) forwards all of these from the registry for
   you; `tests/tenant-palette.sh` is what stops the palette being dropped there
   silently.
3b. **Languages** — the registry `languages:` list is not only the UI switcher: since
   GAP-2 S9 it also ships as `Localization__SupportedLanguages`, the set of languages
   this tenant's **email** may be written in (backend translates `en`, `fr`, `de`;
   anything else falls back to English). `provision-tenant.sh` refuses a code outside
   `ar de en es fr it nl ru tr zh`, lower-case primary subtag only — `fr`, never `FR`
   or `fr-CH`. An **empty** list means all ten, exactly as an empty `Modules__Enabled`
   means unrestricted; RUMI runs the main compose project and never receives the key
   at all.
   Mail with no guest to follow — the operator's own new-order and new-reservation
   alerts, and anything a background job sends — goes out in the **first** entry of
   that list. To split the two (staff who read German while guests are served French
   first), hand-write `TENANT_DEFAULT_LANGUAGE=<code>` in the tenant's `.env`: it is an
   operator control, never a registry field, so a re-provision leaves it alone, and it
   must be one of the tenant's own languages (provisioning refuses anything else).
   A guest's own mail is never affected by it — that follows the guest.
   Both keys are read at startup: changing either needs a re-provision **and** a
   container recreate, not just a restart of the script.
4. **Provision** (on the box):
   ```bash
   bash .ssh/staging.sh 'cd /opt/rumi/deploy && ./provision-tenant.sh <slug>'
   ```
   Idempotent: re-running re-pins image tags from the registry and re-applies
   compose/caddy, but never regenerates existing secrets or the DB password.
5. **Verify**: `./verify-env.sh https://<domain>` (200 + 200). The script has
   already smoke-checked that the seeded admin can log in — a **fresh random
   password per tenant** (backend #116), injected via `SeedSettings__*` env
   vars and stored only as `TENANT_ADMIN_PASSWORD` in the tenant `.env`
   (mode 600). Log in with it and **change it** before handing the tenant over.
   Tenant identity (deploy#16): `curl -s https://<domain>/api/restaurant-info`
   should return the registry name/city/admin_email (not RUMI values), the
   page `<title>` and footer © should show the tenant name, and a decoded
   access token should carry `tenant: <slug>` (backend #117).

### Changing an existing tenant's domain

Keep the registry key, database/role, compose project, frontend tag and printer credentials.
Use `domain_mode: byo` without `base_domain` when the new custom hostname differs from
`{slug}.{base_domain}`. Put all previous hostnames in `domain_aliases`; redirects use **308**
so printer POST requests retain their method and body.

`www` is a separate DNS hostname and must also be an explicit alias. For example,
`www.mcfood.solutioneva.com` needs a `www.mcfood` record in the `solutioneva.com` zone
(a CNAME to `mcfood.solutioneva.com` works), plus an entry in `domain_aliases`.

Before cutover, confirm the new hostname's authoritative DNS points to the existing box
and retain each old DNS record. Take a database backup, snapshot the tenant config and
generated Caddy block, and record the running image IDs and printer identity/configuration.
Rebuild only this tenant's frontend from the released frontend SHA, using the new hostname
and the existing tenant's locale, discovery, branding and template inputs.

Re-provisioning preserves `app-secrets.json`, so its domain values require a separate narrow
edit: `EmailSettings.FrontendBaseUrl`, `EmailSettings.BackendBaseUrl`,
`CorsSettings.AllowedOrigins`, and `LocalStorage.BaseUrl` (`https://<new-host>/uploads`).
Preserve all other values, ownership and permissions. Align the operator record
`TENANT_DOMAIN` in the tenant `.env`, then re-provision with the released registry/scripts
under the shared deploy lock. Confirm the container's effective settings; environment
overrides can take precedence over `app-secrets.json`.

Verify trusted HTTPS, localized home/menu, API health, frontend version, canonical URLs,
images and printer configuration. Check every old hostname redirects directly to the new
hostname with **308**, including paths and query strings, and compare safe printer POST
validation through the aliases with the canonical endpoint. Keep the snapshots and old
image available for rollback; do not restore a database over orders taken during cutover.

### Read-only candidate previews

Set `status: preview` with `box: staging` and `modules: [core]`. Use
`modules: [core, reservations]` to show a sample floor plan and available times.
Label the layout as a sample and explain that this preview cannot submit a booking.
Release the registry and preview Caddy template before running `provision-tenant.sh <slug>`.
Build the frontend with the restaurant's locale and `public_indexing=false`.
The registry merge chain skips preview entries, so provision them explicitly.

The generated site sends `X-Robots-Tag: noindex, nofollow` and returns HTTP 403
for methods other than GET, HEAD and OPTIONS. Load the catalogue and restaurant
profile through the tenant's internal backend from the staging box. Check a
public menu GET and a POST to the same API host before sharing the preview.

### Interactive Pide & Grill demo

`pidegrill-preview` is an interactive staging demo (`status: active`), not a
read-only `preview`. The latter rejects every POST/PUT/DELETE, including login
and basket writes. Keep `public_indexing: false` and rebuild its frontend from
the released frontend commit with the registry's Dutch/EUR/craft settings.
Re-provision this slug after the registry release to remove the write guard and
apply its staff modules. This does not make the restaurant a production tenant.

Before allowing public writes, capture its email transport on the staging box;
never use the restaurant's real inbox for demo notifications. Start the private sink
with `docker compose -f tenants/pidegrill-demo-mail.yml up -d`. In this tenant's
box-local `app-secrets.json`, set `EmailSettings.Provider=Smtp`,
`SmtpHost=pidegrill-demo-mail`, `SmtpPort=1025`, `EnableSsl=false`,
`UseAuthentication=false`, `EmailsEnabled=true`, and `LogEmailsOnly=false`.
Recreate its backend to load the transport settings. The sink has no published
ports; inspect its HTTP API on port 8025 from the private Docker network. Keep the existing
box-local secrets and rollback copies private. Enable the desired order types
through authenticated `PUT /api/OrderTypeConfiguration`, and replace the landing
copy saying orders/bookings are disabled with an explicit demonstration notice.
The floor plan remains illustrative. `online-payments` is absent: demonstrate
pay-at-restaurant checkout, never real card charges.

This demo uses the six staff/table workflow switches in §Table accounts,
amendments and individual payments: enable TableAccountV1, OrderAmendmentsV1,
TableGuestVisitsV1, TableAccountPaymentsV1, TableVisitReadinessV1 and
ServerAccountCollectionV1 in its box-local `.env`, validate, then recreate only
its backend. Keep TableGuestAccountPaymentsV1 off. Modules alone do not enable
the native kitchen board or table accounts. Reset the eight active sample tables
to Available before a demonstration; inactive tables remain closed. These choices
survive re-provisioning and apply only to this isolated demonstration tenant.

Verify the public origin, not just the internal backend: add a variant and a
simple product, edit quantities, reload the cart, submit a guest order, process
it through cashier/kitchen, and create/approve/cancel a sample reservation.
Check login/logout, table service, mobile cart, and noindex/robots policy. Use
clearly labelled demo records and cancel unfinished test orders/bookings.
Rollback to read-only mode by restoring `status: preview` with `[core,
reservations]`, releasing, and re-provisioning this slug; keep captured email
transport in place. Do not restore a database over subsequent demo activity.

### Tenant database isolation (`harden-tenant-db-access.sh`)

Every tenant gets its own database on the shared Postgres — there is no `TenantId`
column anywhere, so the database boundary IS the isolation. PostgreSQL, however,
grants `CONNECT` on a new database to `PUBLIC`, which means every role on the
cluster including every other tenant's. Measured on staging before this was closed:

```
$ psql -U tenant_demo -h 127.0.0.1 -d tenant_kebabdilhan -tAc 'SELECT current_database()'
tenant_kebabdilhan          <- succeeded
```

No data was exposed — table reads and schema writes both fail closed — so this was
defence in depth rather than an active leak (#155).

`provision-tenant.sh` now revokes it at creation, unconditionally, so a re-provision
also repairs an older database. For databases created before that, run the one-off:

```bash
cd /opt/rumi/deploy
./harden-tenant-db-access.sh            # dry run — reports what WOULD change
./harden-tenant-db-access.sh --apply
```

It reads `tenants/registry.yml` rather than matching `tenant_%`, because tenant 1's
database is `restaurantdb` and no prefix would have caught it, and it honours
`BOX_ROLE` so a tenant belonging to the other box is left alone — `restaurantdb`
exists on **both** boxes, so without that filter a prod entry would be applied here.
It also covers the two **control-plane** databases (`sofra`, `sofra_staging`), which
are not tenants and appear in no registry: leaving them out was the reciprocal hole,
since every tenant role could open a session on the database holding partner, billing
and CRM records.

`GRANT` runs **before** `REVOKE`, so a failed grant changes nothing. That order is what
makes "cannot lock anyone out" true in general rather than by luck: a database *owner*
keeps `CONNECT` through ownership, so the wrong order looks safe for every
scripts-provisioned tenant and strands any role that is not the owner.

Nothing operational is affected, and it is worth naming why rather than asserting it —
every non-superuser client on the box connects to its **own** database:

| client | role | database |
|---|---|---|
| base RUMI backend | `POSTGRES_USER` (superuser) | `restaurantdb` |
| tenant backends | `TENANT_DB_ROLE`, which is also the DB **owner** | its own |
| sofra / sofra-staging | `sofra` / `sofra_staging` | its own |
| `backup-dump.sh`, `backup-tenant.sh`, `restore-tenant.sh`, `deprovision-tenant.sh` | `POSTGRES_USER` (superuser) | any |
| postgres healthcheck | `pg_isready` — does not authenticate | — |
| restic / Dozzle / printer feed | no database client | — |

Reverse with `GRANT CONNECT ON DATABASE <db> TO PUBLIC`.

A `retired` tenant is **reported, not hardened**: `deprovision-tenant.sh` KEEPS the
database and its login role unless `--drop-db` was passed, so a retired slug can still
own exactly the loose database this closes. The script prints a `NOTE` line for any it
finds rather than filtering it out of sight.

**Applied to the staging box 2026-09-04** — three tenant databases plus both
control-plane databases. Verified after: a cross-tenant connect and a
tenant→control-plane connect both answer `FATAL: permission denied for database`, each
tenant still reaches its own, all five hosts answer `/api/health` 200, and the sofra
logs carry no permission or Prisma errors. A second run reports `0 database(s) would
change`.

**The prod box has not been run yet**; it holds one database whose only client is the
superuser, so there is no cross-tenant reach there to close, but running it keeps the
two boxes describable by the same sentence.

A **restore re-creates the database**, and a new database gets the loose default back —
so `restore-tenant.sh` re-applies the revoke on a real `--into` restore. Without that
the hardening looks permanent and quietly is not.

### Granting `online-payments` to a tenant that is already live

The self-serve buyer of `online-payments` is provisioned **without** it — sofra's generator
withholds the module when it has no `acct_` to pair it with, because
[`provision-tenant.sh:99`](provision-tenant.sh) refuses that combination **before the database**:
an entry with one half yields no tenant at all, not a tenant without card payment. Granting it
later is therefore a normal module upsell **plus** the account, in one registry commit:

```yaml
    modules: [core, cashier, online-payments]   # the id goes back in
    stripe_account: acct_1Example…              # and the account arrives with it
```

Then the usual upsell sequence — merging the registry PR does **not** touch a live tenant:

```bash
# The re-provision RECREATES the tenant's containers, which is what applies the change.
gh workflow run provision-tenant.yml --repo piwas-21/restaurant-app-deploy -f slug=<slug>
curl -s https://<domain>/api/payments/availability      # {"available": true}
```

> **⚠️ `docker compose restart` does NOT re-read `.env`. Measured 2026-08-18.** Compose fixes a
> container's environment at **create** time, so `restart` restarts the process inside a container
> still holding the OLD values. In the O7 P2 rehearsal a tenant's `.env` was edited to a broken
> Stripe key and `docker compose restart backend-<slug>` changed nothing; `docker compose up -d
> --force-recreate backend-<slug>` applied it at once. The sequence above works because the
> re-provision recreates — but **after a hand-edit of a tenant `.env`, `restart` is the wrong
> command.**

No image rebuild: the module set is served from the backend, not baked into the frontend image.
`availability` is ANDed from the module flag **and** a configured gateway, so it cannot go true on
half the work — which makes it the only check worth running. Expect the provision to `exit 1` at the
per-account TWINT flip until Stripe approves the platform's own `twint_payments` capability; that
refusal is deliberate. Full walk-through, including what the founder and the buyer should see
afterwards: workspace `docs/runbooks/signup-to-live-tenant.md` §2b.5.

### Runtime tenant footer branding

Partner publication is database-backed in Sofra. A partner saves and publishes once;
linked active tenants inherit the public name and website within 60 seconds. Active
tenants without a partner display Sofra, `https://sofrapiwas.com`, and `sofra@piwas.nl`
from Sofra's required `SOFRA_BRAND_NAME`, `SOFRA_BRAND_URL` and
`SOFRA_BRAND_EMAIL` runtime settings in the box `.env`. Both control-plane services
receive the same public defaults; unset/invalid settings make an unpartnered tenant
branding read return 503, without affecting tenant ordering. Private partner contact details are never
published. Restaurant opt-outs, unpublished partners, and ambiguous assignments suppress
the credit. Legacy registry `partner_attribution: false` remains an opt-out.

The main RUMI backend reads `PARTNER_RUNTIME_URL` and `PARTNER_TENANT_SLUG` from the box
`.env`; configure the production API prefix and slug `rumi` as shown in `.env.example`.
An absent runtime URL retains legacy behavior until the explicit activation step. Managed backends read
`TENANT_PARTNER_RUNTIME_URL` from each tenant's own `.env` and use their rendered registry
slug. Production tenants on the staging box must use the production Sofra URL. Demo or
staging RUMI can use `https://staging.sofrapiwas.com/api/public/tenant-branding` once the
staging control plane has their assignment records.

Refresh, maximum stale age and timeout defaults are 60, 300 and 3 seconds respectively.
On Sofra failure, a bounded cache keeps ordering independent; expired attribution disappears.
Legacy `Partner__Name`/`Partner__Url` are retained for compatibility only when the runtime
URL is absent. Dynamic mode never falls back to them.

Configure the three `SOFRA_BRAND_*` box `.env` values from `.env.example` before
rolling either Sofra control-plane service. Release Sofra and apply its `TenantBranding`
migration before activating tenant runtime reads. Release the matching backend/frontend, then sync this deploy release to both boxes.
For main RUMI, recreate only the backend from the synced Compose file. For other
managed tenants, the provisioning workflow's `--runtime-branding-only` mode
renders the exact runtime mappings from the template. It verifies all unrelated
Compose values and exits before normal provisioning. Omit `--runtime-url` for
production tenants to use the default branding API prefix.

For staging Demo, run the combined operator command as the tenant owner with its
file group. Supply the explicit HTTPS branding URL for the box's configured
`SOFRA_STAGING_DOMAIN`. This command refuses alternate Compose files, selection
overrides and ingress overlays. It takes the host deploy lock followed by the Demo
writer lock before rendering. It compares the effective Compose model before and
after rendering and accepts changes only to the backend runtime branding keys.
Every changed file must retain its metadata and have an exact renderer backup
before the backend can be recreated. The command keeps the pinned local image and
waits for readiness. Readback verifies the expected Compose model, the original
backend image and the original frontend container ID.

Sync `tenants/demo-runtime-branding-timeouts.json` with the operator scripts.
Its defaults are 30 seconds for the renderer, 180 seconds for the Compose health
wait and 210 seconds for the outer Compose process deadline. Each must be an
integer from 1 to 300 and the process deadline must exceed the health wait.
The wrapper validates the file before rendering and uses the same values for
any verified recovery attempt.

```bash
cd /opt/rumi/deploy
python3 tenants/apply_demo_runtime_branding.py \
  --runtime-url https://staging.sofrapiwas.com/api/public/tenant-branding
```

The renderer keeps the Compose and env backups when it changes those files.
If Compose returns a confirmed recreation or health error after exactly one file
changed, the command can restore that file atomically and attempt one backend
restart using the original image. It verifies the captured backup identity, both
currently installed files, the Compose selection, the effective model and the
frontend ID before recovery. It also checks the previous effective model after
restoring the file and before retrying. The apply command still reports failure
after confirming recovery. If the recovery restart fails, the restored file stays
in place for inspection.

For a renderer failure, an uncertain Compose timeout, two changed files, or a
refused recovery, enter a separate operator recovery window before retrying.
Hold the host deploy lock first and the Demo writer lock second. Confirm the
current frontend and the original backend image, the renderer backup suffix and
which installed files changed. Restore only verified backups after checking
for intervening writes. Compose and env are separate files and their two
replacements cannot be published atomically together. If the exact previous
configuration is uncertain, preserve the current files and backups for review
before recreating anything. Restart only the pinned Demo backend and read back
its identity and health before releasing the locks.

Read back `/api/tenant/partner` and `/api/frontend/version` from every active tenant.
Confirm the footer website/email in a browser, including a tenant linked to a published
partner. With a staging fixture, verify publication updates an open page after a refresh,
withdrawal and restaurant opt-out hide it, and an unknown slug yields no brand. Partner
edits after this initial rollout require no registry PR, provisioning, rebuild or restart.
Rollback restores the renderer's Compose and env backups and recreates only that
backend. For Demo, use a reserved host deploy and Demo writer window through
recovery and readback. The apply command preserves the backups for that recovery.
Restore the previous backend image separately if needed.

The older registry `partner_name` / `partner_url` fields are still validated and copied by
`provision-tenant.sh` for old images. They no longer publish new partner changes. Historical
URL validation is covered by `tests/partner-attribution.sh`.

### Tenant sending identity (`PLATFORM_MAIL_DOMAIN` — EMAIL-IDENTITY-PLAN)

A tenant's `FromEmail` is resolved at provision time, in precedence order:

| source | result |
|---|---|
| the registry entry's `mail_from:` | that address — the tenant brought its **own** Resend-verified domain |
| box `.env` `PLATFORM_MAIL_DOMAIN` | `<slug>@<domain>` — the shared platform domain, the normal case |
| neither | `onboarding@resend.dev` — **broken, see below** |

`FromName` is always the restaurant's registry `name`, so a guest reads
`Kebab House <kebabhouse@send.sofrapiwas.com>`. Only the envelope domain is shared.

**Reply-To is set only on the shared domain.** `<slug>@send.sofrapiwas.com` is an address
nobody reads, so provisioning renders `ReplyToEmail` = the tenant's `admin_email` (the same
value that seeds `RestaurantInfo.Email`) and a guest replying to an order confirmation
reaches the restaurant. A tenant with its own `mail_from:` gets **no** Reply-To — that
address is already a monitored mailbox. Empty means no header at all, and a malformed value
fails at **startup**, not at send time. RUMI is unaffected: it is `managed: legacy`, so these
scripts never touch it, and its `FromEmail` is already a real monitored address.

⚠️ **The fallback does not degrade, it fails.** Resend accepts `onboarding@resend.dev`
**only for the Resend account owner's own address** and answers **403** for every other
recipient. A tenant left on it serves its guests perfectly and emails none of them:
`/forgot-password` answers **HTTP 502** to the owner permanently, while verification,
welcome and order/reservation mail fail **silently** (they are swallowed so a dead mailer
cannot fail a booking). `provision-tenant.sh` **warns loudly** rather than refusing —
a tenant with broken mail still beats a funnel that cannot provision at all — but this is
not a state to hand a paying customer.

⚠️ **Setting `PLATFORM_MAIL_DOMAIN` does NOT fix an already-provisioned tenant.**
`app-secrets.json` is *kept* when it exists so JWT and printer secrets survive, so a
re-run shows a green provision and changes nothing. The script detects the mismatch and
prints the exact one-line hand-fix plus the compose restart. Treat that as a real step.

The shared Resend identity uses `send.sofrapiwas.com`. Use the zone-relative host `send`
for the SPF and MX records in the `sofrapiwas.com` zone. The workspace email identity plan
owns the current DKIM, sending and DMARC configuration.

**Removing an obsolete record.** Confirm the registrar list succeeds for the record type.
Record the exact type, zone-relative host and value from `./domainio-dns.sh list sofrapiwas.com`.
`./domainio-dns.sh delete <zone> <TYPE> <host> '<value>'` requires one exact match. Pass the
value as one shell argument, including any spaces in TXT records. Confirm the registrar list
no longer contains it. Check all authoritative nameservers and at least two recursive
resolvers, then verify the canonical mail records as a positive control. If the registrar list
is already clear and DNS still varies, keep the propagation check open and leave the live
records in place.

### Module runtime enforcement (S11 — backend #268, sofra ADR-010)

The registry's `modules:` list is **enforced at runtime**. Since 2026-08-01 a tenant
provisioned for the **first** time enforces by default — `tenants/templates/tenant.env.tpl`
renders `TENANT_MODULES_ENFORCE=true`, so a customer is held to what they bought from their
first boot. Everything below is about the tenants that default did **not** reach.

**Why the default moved.** `provision-tenant.sh` wrote `TENANT_MODULES` and not the enforce
flag, so every tenant the merge chain stood up served all eight modules whatever it paid for —
a customer on Core (€19) received the lot. The flip was a manual per-tenant step nothing in the
funnel performed, which made it a step that did not happen.

**It is still an OPERATOR control, not a registry field.** `provision-tenant.sh` only
*validates* the line on a re-provision and never rewrites or clears it, so a tenant you
deliberately un-enforce stays un-enforced across registry edits. The default is a birth value,
not a policy applied on every run.

**RUMI is never flipped, and cannot be.** It runs the main `deploy` compose project, not the
tenant template, so it never receives `Modules__*` at all — and an absent list means
*unrestricted*, deliberately. Its registry `modules:` line documents what tenant 1 has; it is
not a control.

**A missing list is safe; a WRONG list is not, and that asymmetry is the point.** An empty
`TENANT_MODULES` reads as unrestricted (the backend computes `IsEnforced = Enforce && known
.Length > 0`, so it reports `enforced:false` even with the flag on), and `core` is on
regardless. So the default cannot stand a tenant up with no app. But a **partial** list is
binding — `[core, cashier]` serves core and cashier and nothing else. That is exactly what
enforcement is for, and it means **the registry entry is now the thing to read carefully at
the merge checkpoint**: an id missing there is a feature the customer paid for and will not
get. `/api/tenant/modules` on the live tenant is the check.

**Turning it on for a tenant provisioned before the default** (roll out newest first, never
RUMI). First make sure the `.env` carries the list you think it does — before deploy #68,
`TENANT_MODULES` was written *only* on the fresh-render path, so a later registry edit never
reached a tenant that has not been re-provisioned since:

```bash
grep TENANT_MODULES= /opt/rumi/tenants/<slug>/.env     # must match the registry
cd /opt/rumi/deploy && ./provision-tenant.sh <slug>    # if it does not
```

Then set-or-replace, because a tenant turned off earlier already has the line and a presence
check would silently skip it:

```bash
cd /opt/rumi/tenants/<slug>
sed -i '/^TENANT_MODULES_ENFORCE=/d' .env && echo 'TENANT_MODULES_ENFORCE=true' >> .env
docker compose up -d --force-recreate backend-<slug>
```

The value must be exactly `true` or `false` — it binds to a bool the backend resolves at
startup, so `1`/`yes`/`on` crash-loop the container rather than meaning true.
`provision-tenant.sh` rejects them, but it only runs when you run it.

**Verify against the running instance, not the `.env`:**

```bash
curl -s https://<domain>/api/tenant/modules
```

`{"data":{"modules":[…],"enforced":true}}`. `enforced:false` has **two** causes — the flag did
not take, *or* it took and `TENANT_MODULES` is empty in that `.env` (an empty list means
unrestricted, deliberately). An unexpectedly *long* module list is the same signal, since
unrestricted reports the whole vocabulary. The backend also logs
`Module enforcement ON — enabled: …` once at startup.

**Changing what a tenant has** is: edit `modules:` in the registry → PR → merge → sync →
re-provision, which re-applies it to the `.env` **and recreates the containers** — that recreate is
what makes the new value visible, since compose bakes a container's environment at create time and
a bare `docker compose restart` re-reads nothing (measured 2026-08-18). **No image
rebuild** — the flags are served from the backend rather than baked as `NEXT_PUBLIC_*`,
precisely so an upsell is not a rebuild.

**Provisioning now reports the answer to this question itself.** `provision-tenant.sh` ends by
querying the tenant's own `/api/tenant/modules` over the internal docker network and printing
what the **running backend** says — enforced or not, and whether the effective ids are the
registry list. A run that could not reach the endpoint says so rather than staying quiet, so
"no warning" is never the same as "verified".

**Give the UI a second request before believing it.** The frontend reads the module set
server-side with a 30 s ISR cache, per path. After a flip the first request to each route
serves the *previously rendered* HTML and only then regenerates — so a nav that still offers a
module you just removed is the cache, not a broken gate. Reload once more before diagnosing.
Verified on `demo` 2026-07-29: pass 1 still showed the reservations nav and the home hero CTA,
pass 2 had dropped both.

**To turn it off**, set `TENANT_MODULES_ENFORCE=false` (or delete the line) and recreate the
backend. Nothing else is stateful.

### Table accounts, amendments and individual payments

These operator-controlled backend flags default to `false` in both Compose entry points
and every new env template. Re-provisioning preserves existing explicit choices. They are
independent from purchased modules; enabling a flag does not bypass role, module, custody,
visit-state or original-operation ownership checks.

| Box / tenant `.env` key | Backend `TenantFeatures` key | Scope |
|---|---|---|
| `TENANT_TABLE_ACCOUNT_V1` | `TableAccountV1` | One visit account across staff and guest rounds |
| `TENANT_ORDER_AMENDMENTS_V1` | `OrderAmendmentsV1` | Native order quote/commit and kitchen corrections |
| `TENANT_TABLE_GUEST_VISITS_V1` | `TableGuestVisitsV1` | Current-visit guest admission and rounds |
| `TENANT_TABLE_ACCOUNT_PAYMENTS_V1` | `TableAccountPaymentsV1` | Staff item, amount and equal-share collection |
| `TENANT_TABLE_GUEST_ACCOUNT_PAYMENTS_V1` | `TableGuestAccountPaymentsV1` | Guest online contribution checkout |
| `TENANT_TABLE_VISIT_READINESS_V1` | `TableVisitReadinessV1` | Explicit closed-table reset before the next party |
| `TENANT_SERVER_ACCOUNT_COLLECTION_V1` | `ServerAccountCollectionV1` | Opt-in collection authority for Server users |

Keep these off until compatible API, UI and printer builds pass the workspace
`TABLE-ACCOUNT-ORDER-AMENDMENTS-PLAN.md` acceptance matrix on an isolated staging tenant.
Cash collection additionally requires the accepted cash-rounding policy. Guest online
collection requires verified test-mode provider configuration and capture/recovery evidence.
Marketplace-held funds retain their provider custody and cannot be collected locally.
The Server collection choice applies to every Server user in that tenant; it is not a
per-person training grant. It also requires the `server` module and base account-payments
flag. Admin/Cashier authority remains governed by the existing role/module checks.

Before a rollout or rollback, save the current non-secret flag choices and verify image
versions against the approved release. Edit only the intended tenant's box-local `.env`.
Missing or empty flags use their Compose default; duplicates and malformed booleans are
refused. `deploy.sh` and re-provisioning share the validator, which also checks shell
overrides. For a manual Compose recreation, run it explicitly first:

```bash
# Run through the infra wrappers, from /opt/rumi/deploy; do not source a box .env.
bash tenant-feature-flags.sh /opt/rumi/tenants/<slug>/.env <slug>
cd /opt/rumi/tenants/<slug>
docker compose up -d --force-recreate backend-<slug>
curl -sS https://<domain>/api/tenant/features
```

For the main stack, use `/opt/rumi/deploy/.env` and recreate `backend` with
`docker compose -f docker-compose.prod.yml up -d --force-recreate backend`.
A restart does not reload environment values. These runtime flags do not require rebuilding
frontend images. Verify each intended boolean in the successful feature response, then
reload staff and guest views and exercise both permitted and refused actions; a healthy
`/api/health` response alone does not prove rollout correctness.

Rollback disables new actions by restoring the appropriate flags to `false`, validating,
recreating the backend and reloading clients. Use a compatible recovery-capable API/UI
release: original-owner operation lookup, replay and reconciliation must remain available
for previously accepted payments/refunds. Read back pending and completed operations and
confirm each still belongs to its original actor/visit before declaring rollback complete.
Do not delete recovery browser storage or roll database migrations down to undo a rollout;
immutable payment, refund, allocation and kitchen evidence must remain intact. Existing
pending financial work continues to block closure until authoritatively resolved.

Run `tests/table-account-rollout.sh`, the existing rollout tests, shellcheck and both
Compose configuration validations before releasing these mappings. Template/source checks
establish wiring, not real-device, payment-provider or printer acceptance.

### Server Workspace V2

The server redesign uses an operator-controlled, per-tenant feature flag. It is
not a commercial module, does not grant authorization, and is deliberately independent from
`TENANT_MODULES`. New tenant `.env` files contain:

```dotenv
TENANT_SERVER_WORKSPACE_V2=true
```

This is a tenant-wide switch: every server/admin user in that tenant receives the same
value. There is no per-user database override in this rollout. The value is read while the
server route subtree is rendered, so it does not make unrelated app routes dynamic.

The main RUMI stack uses the same `TENANT_SERVER_WORKSPACE_V2` variable in the box-level `.env`;
`docker-compose.prod.yml` maps it to the backend and supplies the frontend's bounded feature
lookup deadline. Recreate both services after changing it. Provisioned tenants use their own
tenant-directory `.env` and the template mapping described below.

The tenant compose template maps that value to the backend's
`TenantFeatures__ServerWorkspaceV2` configuration key. Compose defaults an absent key to `true`;
an explicit `false` in an existing tenant `.env` must be changed to enable V2.

To enable it for one tenant, edit that tenant's box-only `.env` and recreate the backend:

```bash
cd /opt/rumi/tenants/<slug>
sed -i '/^TENANT_SERVER_WORKSPACE_V2=/d' .env
echo 'TENANT_SERVER_WORKSPACE_V2=true' >> .env
docker compose up -d --force-recreate backend-<slug>
```

`provision-tenant.sh` does not overwrite this operator choice during re-provisioning. It validates
an existing value and refuses anything except `true` or `false`; fresh provisioning starts at
`true`. As with every environment change, a bare `docker compose restart` is insufficient because
Compose does not re-read `.env` into an existing container.

Verify both the running backend and the server entry seam:

```bash
curl -s https://<domain>/api/tenant/features
# expected: {"data":{"serverWorkspaceV2":true}, ...}
```

The frontend reads this endpoint server-side with `no-store`; a 404, malformed response, or
network failure fails closed to Server Workspace V1. Confirm `/server` after a fresh browser reload and
check that the redesigned floor and table routes load. An already-open tab keeps
the flag value it mounted with; staff must hard-reload or close and reopen `/server` to observe a
changed tenant value. The backend endpoint is
anonymous because the shell needs the answer before authentication; authorization remains the
existing `server` module and role checks.

To roll back immediately, set the same value to `false` and force-recreate the backend. No
database migration, registry edit, image rebuild, billing change, or printer-app update is
required:

```bash
cd /opt/rumi/tenants/<slug>
sed -i '/^TENANT_SERVER_WORKSPACE_V2=/d' .env
echo 'TENANT_SERVER_WORKSPACE_V2=false' >> .env
docker compose up -d --force-recreate backend-<slug>
curl -s https://<domain>/api/tenant/features
```

Rollback is not complete until every staff member hard-reloads the server page, or closes and
reopens the tab/app. Existing tabs retain their already-mounted tenant-wide flag until that
reload; require this step before treating a V2 cutover or rollback as real.

The deploy repository's `tests/tenant-server-workspace-v2.sh` covers the fresh true default,
explicit true/false preservation, and invalid-value refusal. Run it alongside `bash -n`,
`shellcheck`, and `docker compose config -q` before releasing the template.

**Proven on `demo` 2026-07-29** — the first tenant ever flipped, so this is the only evidence
that the gates gate rather than that the unrestricted path works:

| Check | Result |
|---|---|
| `/api/tenant/modules` | `enforced: true`, exactly the six bought ids (not the whole vocabulary) |
| startup log | `Module enforcement ON — enabled: core, kitchen-board, cashier, server, reservations, loyalty` |
| `printing` **not bought** — `GET /api/orders/printer-feed` with a **valid** `X-Api-Key` | **404 `ModuleNotEnabled`** (the module gate is controller-scope, so it wins over the key check) |
| `printing` bought — `PrinterSettings:ApiKey` **blank** | **401** on every printer endpoint since backend #475. It used to serve EVERYONE: the filter failed open, and the order feed carries customer names, phones and addresses. Provisioning always generates a key, so this is the hand-edited case; the backend logs it once at startup. |
| `printing` **not bought** — `GET /api/devices` with an **admin JWT** | **404 `ModuleNotEnabled`** |
| the six bought surfaces (`/api/Events/kitchen`, `/api/Events/service`, `/api/Orders/z-report`, `/api/Reservations`, `/api/admin/PointRules`, `/api/UserGroup`) | all serve |
| UI, module temporarily narrowed | `/reservations` renders a themed *"Not available here"*; the nav entry, the home hero CTA and all four loyalty admin links disappear |

Two traps that cost time proving it, worth knowing before the next flip:

- **A bare 404 is not evidence of a gate.** A wrong path 404s with an *empty body*; the gate
  404s with `errorCode: ModuleNotEnabled`. Assert on the body, never the status alone.
- **A 401 is not evidence either.** `[Authorize]` is consumed by middleware that runs *ahead*
  of the module filter, so on an authenticated endpoint an unauthenticated caller gets 401
  whether or not the module is enabled. `/api/devices` answers 401 anonymously and only reveals
  the 404 once a real token is attached.

### BYO custom domain (ADR-002 path 2 — S10)

A tenant who owns `bistronova.nl` keeps it. The registry entry changes in three
places and nothing else does:

```yaml
  bistronova:
    domain: bistronova.nl
    domain_mode: byo
    domain_aliases: [www.bistronova.nl]   # optional; 308s to the canonical domain
```

Order matters, because a certificate cannot be issued before DNS resolves here:

1. **The tenant creates the records at their registrar** — `A bistronova.nl → <box IP>`
   (TTL ≥ 7200), plus one per alias. No CNAME at the apex; that is why these are A
   records. `provision-tenant.sh` prints the exact record it expected when a lookup
   disagrees, and warns rather than fails so a propagating record doesn't block a re-run.
2. **Build the tenant frontend image with the real domain** (`-f tenant_domain=bistronova.nl`).
   `NEXT_PUBLIC_*` are baked per origin — an image built for the subdomain will make
   cross-origin API calls from the custom domain. Moving an existing tenant to a custom
   domain therefore means a **rebuild**, not just a registry edit.
3. **Provision** as usual. Caddy issues the certificate on the first request (~30 s).
4. **Verify** `./verify-env.sh https://bistronova.nl` and that the alias returns 308 with the canonical Location.

Aliases **redirect**, they do not serve — same baked-origin reason. Two hostnames both
serving the app is a CORS bug waiting for its first order.

Buying a domain *through* Sofra (ADR-002 path 3) is not built: it needs the domainio
org API key + prepaid balance (ROADMAP S10 prereqs).

### Provisioning from the control plane (ADR-012 chain)

The steps above are the founder-operated path and stay the fallback. The control
plane drives the same scripts through a git-native chain — no box credential ever
reaches the public container (ADR-012 invariant 2):

```
/admin/provision  ──PR──▶  deploy repo (develop)  ──merge──▶  sync-registry-to-staging
                                                                      │
                                                     workflow_run     ▼
                                        provision-on-registry-merge.yml (this repo)
                                                    │              │
       build-tenant-image.yml (frontend repo) ◀──────┘              │
                                                                    ▼
                                                    ./provision-tenant.sh <slug>  (SSH)
```

**A merge now stands up infrastructure** (SOFRA-ONBOARDING-PLAN §2, option B, since
O3). It did not before, and several places used to say so — this section included.
The human checkpoint did not disappear, it *is* the merge: the founder still reads
the proposed YAML, and that was always where the checkpoint's value lay. What went
away is the founder copying two `gh workflow run` commands out of the PR body.

1. **Propose** — `/admin/provision` (admin-only) computes the registry entry and
   opens a PR on this repo via `PROVISION_GITHUB_TOKEN`. Unset → the page shows a
   "not configured" banner and nothing else happens. The token is **fine-grained,
   scoped to this repo, Contents + Pull requests: write** — it can propose a
   tenant, never provision one.
2. **Review + merge** the PR. This is the human checkpoint; the entry is plain YAML.
3. **Sync** — merging to `develop` fires `sync-registry-to-staging.yml`, which
   copies **only** `tenants/registry.yml` to the box. (`sync-to-staging.yml` still
   ships everything else from `main` — the templates in `tenants/` included.)
4. **Build + provision — automatic.** The sync's success chains
   `provision-on-registry-merge.yml`, which builds the per-tenant frontend image
   (`build-tenant-image.yml` on the frontend repo, ~3 min — `NEXT_PUBLIC_*` are baked
   per domain, so it must finish before provisioning or the pull fails on an image
   nobody published), waits for it, then SSHes to the box and runs the same
   idempotent `provision-tenant.sh`.

   **What it acts on, and why it is safe to leave unattended:**

   | | |
   |---|---|
   | eligible slug | the entry says `managed: scripts` + `box: staging` + `status: provisioning`, and the chain has not already finished it |
   | idempotency key | `/opt/rumi/tenants/<slug>/.provisioned`, written by **`provision-tenant.sh` itself** as its last act, whichever route ran it — the chain, or a `provision-tenant.yml` dispatch. Box state, not the push diff, so a re-merge, a re-run of the sync and a **revert-and-remerge** all skip. Cleared at the start of every run and by `deprovision-tenant.sh` (with or without `--purge`), so it never outlives the thing it asserts. (Before 2026-08-01 the *chain* wrote `.chain-provisioned` over ssh, so a tenant stood up **by hand** carried no marker at all and was re-provisioned on every later registry merge — see below. The old name is still accepted.) |
   | **not** the tenant's `.env` | `provision-tenant.sh` renders `.env` early and then keeps going through `docker compose pull`, `up -d` and a 5-minute health wait, so `.env` means "the script started". Keying on it would make a provision that died at `pull` invisible: the retry would skip and report green |
   | `.env` but no marker | **completed**, not skipped — the script is idempotent, so the chain finishes an interrupted run and says so in its report |
   | first provisioning only | a tenant the chain has finished is never re-applied automatically. Module upsells and corrections stay a manual `provision-tenant.yml` dispatch (below) |
   | `box: prod` entries | reported — on the PR, not just in the run log — and never provisioned. This chain reaches the staging box only, like the sync it follows |
   | batch cap | refuses more than 2 tenants in one run and provisions none of them |
   | reporting | a comment on the merged registry PR, plus an issue on this repo if anything failed — **including a failed registry sync**, which is checked in a step rather than the job's `if:` precisely so the reporter still runs |
   | trigger provenance | asserted before the checkout: the upstream run must be **this repo's `develop`**. `workflow_run` is the classic confused-deputy trigger — it carries this repo's secrets against a ref someone else chose — and this job holds the box SSH key plus a cross-repo dispatch token. A fork cannot cause it today (the sync only triggers on a `develop` push), but that is an assumption about another file, so it fails closed rather than trusting it |

   Needs the repo secret **`FRONTEND_DISPATCH_TOKEN`** (fine-grained PAT, repo access
   `piwas-21/restaurant-app-frontend` only, **Actions: read and write**).
   Provisioning smoke dispatches the no-op `token-probe.yml` on frontend `main`.
   It reads the completed run by its returned ID and pins the smoke build to that
   run's SHA. The tenant build also uses its own returned run ID for verification.
   The workflow uses REST version `2022-11-28` with boolean `return_run_details: true`.
   GitHub returns the run ID and URLs in the HTTP 200 response.
   Smoke verifies the running image's full source revision under the provisioning lock.
   Its public guest checks request English explicitly and require a single 307 to
   each exact same-origin locale route, then a direct 200 at that route. The health
   API must return a direct 200 and identify the backend.
   After changing the secret, run `token-check.yml` and `provisioning-smoke.yml`
   from `main` while both repositories are private and confirm both succeed.
   Absent ⇒ the chain fails loudly and opens the issue
   rather than going quietly green — the failure mode `PROVISION_GITHUB_TOKEN` taught
   us. Calendar its expiry alongside that one.
5. **Provision by hand** — still supported and still the fallback:
   `gh workflow run provision-tenant.yml -f slug=<slug>` (or the control plane's
   `repository_dispatch`). This is the route for **re-provisioning** a live tenant
   after a registry edit, which the chain deliberately will not do. Both paths share
   the `provision-tenant` concurrency group, so they cannot collide on the box.
6. **Verify** — step 5 of the manual runbook (`./verify-env.sh https://<domain>`),
   then flip the registry `status` to `active` in git. The chain does not flip it
   (ADR-007: no script edits the registry).

   **This paragraph used to add "and it does not need to — a provisioned tenant is
   skipped on `.env` presence whatever its `status` says". That was false, and the
   falsehood is why the following went unnoticed for as long as it did.** The chain
   skips on the **marker**, never on `.env`: `.env` present + no marker is `partial`,
   which the chain *provisions*. So before 2026-08-01, when only the chain wrote a
   marker, a tenant stood up **by hand** (step 5 — every re-provision, module upsell
   and BYO domain) sat at `partial` for as long as its entry read
   `status: provisioning`, and each later registry merge re-ran provisioning against
   it: containers of a **live** tenant recreated by an unrelated edit, and one of the
   two `MAX_PER_RUN` slots gone for good. Three such tenants and the cap refuses the
   whole batch, so a new customer is not provisioned at all.

   `provision-tenant.sh` now writes the marker itself, which removes that entirely.
   The `status` flip is still yours, and it is now only about keeping the registry
   honest — nothing behavioural hangs on it.

**Tear down:**

```bash
bash .ssh/staging.sh 'cd /opt/rumi/deploy && ./deprovision-tenant.sh <slug>'            # traffic + containers only
bash .ssh/staging.sh 'cd /opt/rumi/deploy && ./deprovision-tenant.sh <slug> --drop-db --purge'  # + DB (after pg_dump to /opt/rumi/tenant-backups/) + volumes + files
```

Then flip the tenant's `status` in `tenants/registry.yml` in git — scripts
never edit the registry.

For an Actions teardown on the staging box, dispatch `deprovision-tenant.yml`
from `develop` and provide the slug, the same slug as `confirm`, and the mode
(`teardown`, `drop-db`, or `purge`). Sync the registry before dispatching. The
standalone workflow was verified in `teardown` mode against the retired `smoke`
fixture, with the database-preserving path confirmed in its log.
[Staging teardown run](https://github.com/piwas-21/restaurant-app-deploy/actions/runs/45724765818)

**Layout on the box:** `/opt/rumi/tenants/<slug>/{.env,app-secrets.json,docker-compose.yml,uploads/}`
(generated, never synced) · `caddy-tenants/<slug>.caddy` (generated, gitignored;
dir-mounted into Caddy so a plain `caddy reload` applies changes — the
single-file inode gotcha does not apply here).

Provisioning and teardown hold an exclusive `flock` on the box's `caddy-tenants`
directory during route validation, publication, reload and rollback. The helper
validates a shadow copy of the complete imported configuration before changing an
imported fragment. A failed reload restores the prior fragment and checks the
rollback before reporting the original failure. Teardown stops before changing
containers or data if route removal fails. Keep the directory inode in place so
every writer takes the same lock.

A managed handover caller can supply paired candidate and rollback serving
checks to `update_tenant_caddy_route`. Both checks run under the Caddy gate and
before the activation record is cleared. A failed candidate readback restores
the previous fragment and checks the previous service. If that rollback readback
fails, the activation record stays in place and blocks further route writes.
The loopback Caddy fixture in `tests/staging-caddy-alias.sh` exercises both
readbacks, verifies that the old immutable asset remains available after a
healthy handover, and checks that an unverified rollback retains the record.

Whole-stack deployment holds this gate during Compose startup. A command that also
needs `/tmp/rumi-deploy.lock` acquires that lock first, then the Caddy gate. A lock
timeout means that the requested Caddy operation did not start. A hard interruption
can leave a hidden transaction directory with an `activating` record. Further route
writes and controlled Caddy startup through `deploy.sh` or `recreate-caddy.sh` stop
at that record. Under the Caddy lifecycle lock, compare the effective API
and frontend routes with the current fragment and the saved `previous` file, then
move the transaction directory outside `caddy-tenants` before using the guarded
update command to restore or complete the change. A Docker or host-initiated
restart does not take this lock. The transaction validated the fragment against the
base mounted at the time. A cold start can pick up a separately synced base, so
validate the selected on-disk Caddyfile and recovered fragments together before
recreating Caddy, then verify effective routing before resuming releases.

### Refresh only the managed Demo Caddy route

On staging, use an exclusive maintenance window for the Demo HSTS adoption.
Pause tenant provisioning, image refresh, Caddy changes and any manual sync
outside the shared locks for the window. Wait for in-flight automatic syncs
before generating the plan. The installed release must include this command
and the reviewed tenant template and registry.

```bash
cd /opt/rumi/deploy
./refresh-demo-caddy-route.sh --plan
./refresh-demo-caddy-route.sh --apply <digest-from-plan>
```

The read-only plan accepts only the existing Demo fragment that matches the
canonical render with the HSTS line removed. An older fragment may also omit
its generated preview marker comment. The digest binds the action, candidate,
both bases, Caddy identity, active and cold portal authentication inputs, and
existing imports. Plan generation does not validate
Caddy configuration. Apply rechecks the digest,
validates the complete shadow import set with both the mounted and cold-start
bases, and reloads the running Caddy. It retains the exact previous fragment
under `caddy-tenants/.demo-hsts-rollback`. Keep the prior file through acceptance.
The operation only covers an already provisioned active Demo using legacy
ingress. It takes the host deploy lock, then the Demo writer lease, then the
Caddy lifecycle lock. Leave the staging Demo canary selectors unset and confirm
Caddy has detached from the canary bridge before running this command. Apply
rechecks the saved selectors and running Caddy attachment after validation.
It does not provision Demo or restart any container.

Before and after apply, record Caddy and Demo container IDs, start times and
served app revisions. Check the existing HTTP redirect with a query string, the
locale redirect, the frontend, menu, `/api/health`, both version endpoints and a
known public upload. Require normal TLS verification, unchanged revisions and
upload checksum, and exactly one intended HSTS header on the applicable HTTPS
responses. Check Classic staging and Sofra health before ending the window.
If acceptance fails, run `./refresh-demo-caddy-route.sh --plan-rollback`, then
`./refresh-demo-caddy-route.sh --rollback <digest-from-plan>` in the same window
and repeat the baseline checks. Investigate pending activation records through
the recovery procedure above before any retry.

**Login throttle per tenant.** The backend allows 5 login attempts per 15-minute
window **per client IP** (`RateLimiterSettings.AuthPermitLimit`) and that is the
only active brute-force throttle on the login path, so production tenants keep
it. A develop-tracking **staging surface** may raise it by setting
`TENANT_AUTH_PERMIT_LIMIT` in its own `/opt/rumi/tenants/<slug>/.env` (demo runs
20): a showcase people are invited to poke at otherwise locks its single admin
out for a quarter of an hour after five fumbled logins. The knob is plumbed in
`templates/docker-compose.tenant.yml.tpl` and defaults to the production 5, so
existing tenants are unaffected. Note the 429 is **per IP**, not per account —
two people behind one NAT share the bucket, which is what makes a mysterious
"Too many requests" during a demo usually be someone else's attempts.

**v1 limitations (tracked):** Google login is off per tenant (OAuth origins); tenant
email sends via `onboarding@resend.dev`. The bootstrap password no longer has to be
handed over — since the frontend release of 2026-07-30 a freshly provisioned tenant
serves `/forgot-password` and `/reset-password`, so the owner sets their own password
and the generated one stays on the box as break-glass. `currency/languages/modules`
**are** enforced at runtime as of S11/O5 — see §"Module runtime enforcement" above.
Every tenant provisioned since 2026-08-01 enforces from its first boot; older ones are
gated only if an operator flipped them (`demo` is the one such tenant).

---

## Normal deployment (automatic)

1. Merge your PR into `develop`; validate on the test environment.
2. Promote `develop` → `main` (the release PR).
3. The push to `main` triggers `build-image` → publishes `:latest` + `:sha-<commit>`.
4. On success, `deploy.yml` fires automatically (`workflow_run`) and deploys
   `latest` for that repo's service. **No manual step.**

### Releasing the deploy repository

After merging the `develop` → `main` release PR, fetch both branches and check their trees.

```bash
git fetch origin main develop
git diff --stat origin/develop origin/main
git diff --name-only --diff-filter=A origin/develop origin/main
```

When both commands have empty output and `main` is ahead, open an ancestry-only
back-merge PR to `develop`. Use a temporary branch at `origin/main` so it can be
deleted safely after the merge gate preserves `main` as a parent. If either
diff has output, review and reconcile the changes before back-merging.

### Tenants on moving tags (`refresh-tenant-images.sh`)

A tenant pinned to a moving tag (the demo tenant rides `backend_tag: staging`)
only tracks it if something rolls it. The RUMI stack has `deploy-staging.yml`
and the demo frontend has `deploy-demo-staging.yml`, but a **backend-only**
develop build used to leave tenant backends behind — demo sat 44h stale with
the fleet endpoints missing while its registry config was already correct
(deploy #52). `refresh-tenant-images.sh` closes that:

```bash
./refresh-tenant-images.sh backend staging      # every managed:scripts tenant on
./refresh-tenant-images.sh frontend tenant-demo # this box pinned to that tag
```

It reads `tenants/registry.yml`, so a second develop-tracking tenant is covered
the day it is registered — no workflow edit, no hardcoded slug. Nothing matched
is a clean exit 0; a tenant that fails to roll is reported and exits non-zero
(the point is to stop being silent).

**It survives a flaky GHCR, and never lies about it.** The box's link to ghcr.io is
intermittently bad — measured 2026-09-02, 2 of 5 TLS handshakes hung past 25s while 3
finished under a second, with DNS, load and disk clean; a frontend release reached prod and
then failed to roll kebabdilhan twice, including on a re-run. So the pull is retried three
times (linear backoff, `PULL_BACKOFF_BASE=10` by default and overridable from the shell),
and then falls back to a plain `docker pull`: **`docker compose pull` re-resolves the
manifest against the registry even when the tag is already local**, so it fails where a
direct pull of the same image succeeds. Both revision reporting and the fallback
read `services.<name>.image` from Compose JSON. A missing image prevents the
direct pull, and the service is rolled only after a successful pull.

If it still cannot fetch, do it by hand and **confirm by image id, not by exit code**:

```bash
for i in 1 2 3 4 5; do docker pull -q <image> && break; sleep 10; done
docker compose -p tenant-<slug> -f /opt/rumi/tenants/<slug>/docker-compose.yml \
  up -d --no-deps --force-recreate --pull never frontend-<slug>
docker inspect tenant-<slug>-frontend-<slug>-1 --format '{{.Image}}'   # must equal…
docker images --no-trunc --format '{{.ID}}' <image>                    # …this
```

**Both callers live in the backend repo, and both run on the STAGING box** —
that is where every `managed: scripts` tenant lives, because it is where the
control plane runs:

| Caller | When | Refreshes |
|---|---|---|
| `deploy-staging.yml` | every merge to backend `develop` | tenants on `backend_tag: staging` |
| `refresh-tenants.yml` | every backend **release** to `main` | tenants on `backend_tag: latest` |

Both share `/tmp/rumi-deploy.lock` with the RUMI rolls.

### A FRONTEND release: rebuild, then roll (`list-release-tenants.sh`)

**Public search policy is also a build input.** `public_default_locale` is the language of the
stable public URLs; it is independent from `locale`, which formats prices. `public_home_locales`
and `public_menu_locales` are audited candidate lists, narrowed by the frontend's current menu
translation coverage. `public_indexing` defaults to false until that audit is explicit. Demo and
staging always build with indexing disabled. Canonicals use the registry `domain`; `domain_aliases`
keep redirecting to it.

Provisioning and release readers share `public_discovery_policy.py`, so a typo refuses the build
plan rather than silently publishing another language. Existing tenants need a frontend image
rebuild when these registry fields change. The release builder forwards them automatically.
Release the frontend's new `build-tenant-image.yml` inputs **before** the provisioning workflow
forwards them: GitHub rejects an undeclared dispatch input instead of ignoring it. Validate the
result with the workspace [public-discovery runbook](../docs/runbooks/public-search-discovery.md).

Production frontend images use per-tenant build inputs. `NEXT_PUBLIC_*` is baked into
Next.js, so each active release-tracking tenant needs a build before its container is refreshed.
RUMI rolls through the frontend `deploy.yml` workflow. Demo follows `develop` through
`build-demo-tenant.yml`.

#### Staging Demo frontend handover

Install the Demo selector once during the approved shared-edge maintenance
window. The plan binds the canonical Demo route, the reviewed selector render
and the current Caddy configuration. Installation reloads shared Caddy and
verifies the previously serving Demo frontend and backend before completing.
Run public checks for all sites on the edge throughout this operation.

```bash
cd /opt/rumi/deploy
./handover-demo-frontend.sh --plan-selector
./handover-demo-frontend.sh --install-selector <plan-digest>
```

To remove the selector while no handover is active, use
`--plan-remove-selector` and `--remove-selector <plan-digest>` in an approved
shared-edge window. Full Demo reprovisioning, teardown and HSTS route changes
require the selector to be removed first. Ordinary image refresh continues to
use the incumbent whenever no handover is active. Before syncing a later
release that changes the Demo selector render, remove the existing selector
using its installed release. Then install the new render in the approved
edge window.

For each staging canary, stage the reviewed Demo frontend image locally under
its immutable GHCR digest. Both frontends must have distinct OCI revision
prefixes for served readback. The candidate must be baked for the canonical
Demo host. Leave the Demo ingress overlays and alias phase unset. Confirm there
is room for an extra 512 MiB frontend and two temporary static exports.

```bash
./handover-demo-frontend.sh --apply <image-sha256-digest> <full-source-revision>
./handover-demo-frontend.sh --rollback
```

Apply takes the host deploy lock, Demo writer lease and Caddy lifecycle lock
in that order. It records both exact image identities before starting the
alternate frontend. It verifies the loaded Caddy configuration, the healthy
incumbent and the candidate’s revision, health, menu canonical and crawler
policy before selecting the candidate. The canary switch and rollback use an
atomic file selector. They do not reload Caddy. Only Demo frontend routes use
the selector. The backend, uploads, aliases and other hosted sites keep their
existing routing. The container-local readiness address and asset readback
budget come from `tenants/demo-frontend-handover-probes.json`.

A candidate 404 for an approved immutable URL can serve the exact old-only asset
from the Demo archive for up to one hour. Retention ends on a 100-second UTC
boundary, rounded down from the one-hour deadline. The edge stops resolving
expired buckets even if the files have not yet been collected. The command
verifies both served revisions and the bytes and cache policy of all retained
assets. During the public canary, observe Demo’s homepage, menu, backend
version, a browser tab opened on the old frontend and traffic to sibling sites.

Rollback removes the selection, verifies the incumbent is serving, and waits
for the exact standby upstream to stay idle before removing the standby and
archive. If the drain or identity readback fails, leave both slots and the
handover state in place. Retry rollback after resolving the failure. Use
rollback after a refused candidate if it left handover state. The state blocks
ordinary Demo writers and controlled Caddy recreation until rollback completes.
For an interrupted selector installation with a Caddy activation record, use
the Caddy recovery procedure before retrying. This canary ends with rollback.
Use the ordinary release workflow for a permanent rollout.

```text
frontend build-image (main) → frontend release-tenant-images.yml
  → list-release-tenants.sh from deploy/develop
  → build-tenant-image.yml per eligible tenant
  → refresh-tenant-images.sh frontend <tag> on that tenant's box
```

The plan selects `managed: scripts`, `status: active`, `backend_tag: latest` and requires
resolving canonical DNS. The frontend needs its own repository's Actions secret
`DEPLOY_REGISTRY_READ_TOKEN` to read `piwas-21/restaurant-app-deploy` while it is private.
See [credential scope and verification](docs/runbooks/rotate-secrets.md#github-actions-cross-repository-credentials).

Inspect the plan from the exact `develop` commit that owns the current registry:

```bash
./list-release-tenants.sh > release-plan.json
```

The selector reports exclusions and refused entries separately. Investigate an
unacknowledged refusal before continuing. `frontend_refresh_blocked:` records the specific
reason an acknowledged tenant is held. A build uses the canonical `domain` for its API,
image and public URLs, so never substitute a responding alias for an unresolved domain.

#### Frontend release when the registry checkout fails

1. Confirm `build-image` succeeded on the exact frontend `main` release commit and confirm
   RUMI serves that revision. When the change needs a backend contract, verify that revision
   on every affected host before frontend rollout.
2. Generate the selection above from the private deploy repository. Use only the eligible
   rows and keep a record of the registry SHA. Dispatch frontend `build-tenant-image.yml` on
   `main` for each eligible tenant. Set `source_ref` to the full released frontend SHA and
   copy `domain` to `tenant_domain` and `name` to `restaurant_name`. Also forward `image_tag`,
   `template`, `currency`, `locale`, `public_default_locale`, `public_home_locales`,
   `public_menu_locales`, `public_indexing`, `pwa_theme_color` and `pwa_background_color`
   from that row so template, discovery and branding stay attached to the tenant.
3. Check the exact dispatch run for each tag and confirm its build published both `<tag>`
   and `<tag>-sha-<full release SHA>` on the same digest. If the workflow partially built
   the fleet, reuse each already verified image and dispatch the missing ones only.
4. Rerun the selector before rolling and compare the complete build input row with the
   original plan. A changed row needs a new build. On the registered box, compare the synced
   registry with those inputs, check the canonical domain in its active Caddy route, and
   confirm the Compose frontend service resolves to the intended repository and tag. Wait
   for competing publishers of the same tag to finish. Pass the verified immutable image
   digest to the refresh under the normal deploy lock. It checks for exactly one Compose
   project, then checks the actual pulled digest before recreating the service. Verify the
   box has synced the deploy release containing this support. Set `expected_digest` to the
   verified `sha256:…` value and `tenant_tag` to the selector row's image tag.

   ```bash
   cd /opt/rumi/deploy
   grep -Fq 'EXPECTED_IMAGE_DIGEST must be a full sha256 digest' ./refresh-tenant-images.sh &&
     EXPECTED_IMAGE_DIGEST="$expected_digest" flock -w 300 -E 99 /tmp/rumi-deploy.lock \
       ./refresh-tenant-images.sh frontend "$tenant_tag"
   ```

5. Read `/api/frontend/version` and `/api/health` from each canonical host. Check the
   frontend revision against the released SHA or its reported prefix. Confirm the expected
   manifest, home/menu locales and indexing behavior. Preserve the tenant's modules and
   feature flags and keep all production verification read-only.

The automatic release and provisioning checks use different credentials. Track restoration
of the unattended frontend path in [frontend #1068](https://github.com/piwas-21/restaurant-app-frontend/issues/1068).

**Release tracks.** `backend_tag: latest` follows `main`. `backend_tag: staging` follows
`develop` and receives its EF migrations. Moving the image back leaves any already applied
migrations in the tenant's database.

## Manual deploy / redeploy (no rollback)

In the app repo: **Actions → deploy → Run workflow** → leave `image_tag = latest`.
Identical to the automatic path; use it to re-run a deploy without a new merge.

---

## Rollback

Changes the selected app's tag to an **already-published** image — builds nothing.
The workflow still calls `deploy.sh`, which pulls and reconciles the whole legacy
Compose stack. Other services can also be recreated if their pinned images or
configuration changed; verify both app revisions after the rollback.

1. **Find the last-good `sha-` tag.** From the app repo: `git log --oneline main`
   → copy the full 40-char SHA of the known-good commit → the tag is `sha-<sha>`.
   (Or browse the GHCR package's **Tags** and pick the `sha-…` before the bad one.)
2. **Run it.** In the affected app repo: **Actions → deploy → Run workflow** →
   `image_tag = sha-<40hex>` → Run. Sets `BACKEND_TAG` / `FRONTEND_TAG` in the box
   `.env`, then pulls and reconciles the legacy stack as described above.
3. **Confirm** (see below).

**Roll forward again:** merge+promote a fix (auto-deploys `latest`), or run the
workflow with `image_tag = latest` to clear the pin.

> ⚠️ **Backend schema caveat.** The backend auto-runs EF migrations on startup, so
> rolling the **backend** image back does **not** revert migrations the bad build
> already applied. Prefer rolling *forward* with a fix for schema problems; only
> hard-rollback the backend when the bad build added no migration.

> ⚠️ **A backend rollback does NOT roll tenants back.** The release that just went
> bad also refreshed every `backend_tag: latest` tenant on the staging box (the
> backend repo's `refresh-tenants.yml`), so they are running the bad build too. The
> dispatch rollback above re-points **prod's** container and does **not** move the
> `:latest` tag, so it reaches no tenant.
>
> **Which tenants are affected** — read the registry, do not run the refresh script
> to find out: it *pulls and recreates*, and while `:latest` still resolves to the
> bad build that would re-apply it (and re-run its migrations) to every tenant.
>
> ```bash
> grep -B25 'backend_tag: latest' /opt/rumi/deploy/tenants/registry.yml
> ```
>
> **Step 4 — repair them.** Two paths; the first is preferred:
>
> 1. **Roll forward.** Merge the fix and release. That moves `:latest` and
>    `refresh-tenants.yml` picks the tenants up automatically. Nothing manual.
> 2. **Break-glass retag**, when a forward release is not available fast enough.
>    Backend repo → Actions → **retag-mutable-tags** → the last-good 40-char SHA.
>    That re-points `:latest` server-side at the good build. Then, because
>    `retag-mutable-tags` is `workflow_dispatch`-only and therefore does not chain
>    `refresh-tenants.yml`, finish by hand: re-run the prod `deploy` dispatch with
>    `image_tag = latest`, and on the **staging** box run the tenant refresh under the deploy
>    lock from `/opt/rumi/deploy`:
>
>    ```bash
>    flock -w 300 -E 99 /tmp/rumi-deploy.lock ./refresh-tenant-images.sh backend latest
>    ```
>
> Verify the currently active `latest` tenants from the registry, including their box,
> before and after recovery. On each affected box, inspect the actual container, image
> ID and start time, then read `/api/health` and `/api/frontend/version` from the tenant's
> canonical domain. Compare `backend.commit` to the intended restored SHA or its reported
> prefix. The rollback workflow's success covers the RUMI stack only.

---

## Verifying a deploy

```bash
# from a machine with box SSH access (see .ssh/box.sh — runs as root):
bash .ssh/box.sh 'cd /opt/rumi/deploy && grep -E "^(BACKEND|FRONTEND)_TAG=" .env && docker compose -f docker-compose.prod.yml ps'
```
```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://www.rumirestaurant.ch/          # frontend -> 200
curl -sS -o /dev/null -w '%{http_code}\n' https://www.rumirestaurant.ch/api/health  # backend  -> 200
```
Backend startup / migration logs:
```bash
bash .ssh/box.sh 'cd /opt/rumi/deploy && docker compose -f docker-compose.prod.yml logs --tail=80 backend'
```

**Do not verify a data-repair migration from the log. Pre-measure instead.**

Grepping for a migration's `RAISE NOTICE` text is a **false positive**: EF logs each migration's SQL
*body* as it executes it, and the body contains the notice string as a literal, so the text is in the
log whether or not the notice ever fired. Measured on the 2026-07-28 release (§9.5,
`AddUniquePrimaryProductCategoryIndex`): `grep -iE "9\.5|demoted"` returned **8 hits on a prod
database that had nothing to repair** — the migration body has 4 matching lines (`DECLARE demoted
integer;`, `GET DIAGNOSTICS demoted = ROW_COUNT;`, `IF demoted > 0 THEN`, and the `RAISE NOTICE` line
itself) and the body is echoed **twice** on a boot, once under `Command execution completed` and once
bare. Not a log-level artefact: that box logs `Executed DbCommand` (Information) 262 times and
`Executing DbCommand` (Debug) zero times.

⚠️ **The obvious fix — grepping the substituted form — is NOT known to work, so do not rely on it.**
Two reasons it may be structurally blind, neither yet tested against a notice that actually fired:

- Migrations run through the **app**, not `psql`, so the familiar `NOTICE:` prefix never appears —
  Npgsql renders a notice as `Received notice: <text>`. A grep for `NOTICE:` is dead text here.
- Whether Npgsql's notice line reaches the container log at the configured level is unverified.
  `appsettings.json` sets `Logging:LogLevel:Default = Information` with no Npgsql override, and
  `docker-compose.prod.yml` passes an explicit env **allowlist** with no `Logging__*` entry, so a box
  `.env` cannot raise it either.

A detector that is blind and a true negative produce identical output, and the 2026-07-28 run only
ever exercised the negative case. Until someone fires one deliberately on staging and records what
the log actually shows, treat the log as **evidence of nothing** in either direction.

**What to do instead — run the migration's own predicate against the database BEFORE releasing**, so
the answer is known going in and the deploy log is never load-bearing:
```bash
# example: the §9.5 demotion predicate, run against prod while the release PR is still open
bash .ssh/box.sh 'cd /opt/rumi/deploy && docker compose -f docker-compose.prod.yml exec -T postgres \
  psql -U "$(grep -E "^POSTGRES_USER=" .env | cut -d= -f2)" -d "$(grep -E "^POSTGRES_DB=" .env | cut -d= -f2)" \
  -c "SELECT count(*) FROM product_categories pc WHERE pc.is_primary AND pc.id <> (SELECT k.id FROM product_categories k WHERE k.product_id=pc.product_id AND k.is_primary ORDER BY k.display_order, k.id LIMIT 1);"'
```
Then confirm the *effect* afterwards (here: the index exists and duplicates are zero), which is
observable in the schema rather than in log text.

This is the **mirror** of the E2E-fixture trap under *E2E menu fixture (staging only)* further down
this file, which fails the other way — a false **negative** on every re-roll. On this box, "the log
said so" has now been wrong in both directions.

**What's actually deployed** — one URL shows both services' build identity (commit
+ build time), reflecting the *running* containers rather than `.env`:
```bash
curl -sS https://www.rumirestaurant.ch/api/version          # { frontend:{commit,buildTime,...}, backend:{...} }
```
Richer, admin-only diagnostics (full SHA, .NET version, DB status, last applied
migration) — requires an Admin bearer token:
```bash
curl -sS https://www.rumirestaurant.ch/api/diagnostics -H "Authorization: Bearer <admin-jwt>"
```

---

## Viewing logs in the browser (Dozzle)

Live container logs are available at **https://www.rumirestaurant.ch/logs** behind a
login (Dozzle simple auth). This complements the SSH `docker compose logs` commands
above — no shell access needed for read-only log viewing.

**One-time setup on the box** (the credentials file is gitignored + excluded from CI
sync; it lives only on the server, like `app-secrets.json`):
```bash
ssh rumi@159.195.137.101
cd /opt/rumi/deploy
# Generate the login (bcrypt-hashed); pick a strong password:
docker run --rm amir20/dozzle:v10.6.6 generate admin \
  --name 'RUMI Ops' --password 'STRONG_PASSWORD_HERE' > dozzle-users.yml
./deploy.sh                                                   # brings up the dozzle service
# Caddyfile change (the /logs route) needs the caddy container recreated, NOT
# just reloaded — see the warning under "Updating infra files" below for why.
./recreate-caddy.sh
```
The `dozzle-users.yml` file **must exist before** the stack starts — otherwise Docker
creates a directory at that bind-mount path and Dozzle fails to read users. See
`dozzle-users.example.yml` for the schema.

### Application log rotation

Primary and managed tenant apps use `json-file` for both Docker logs and Dozzle.
Budget about 3 GB per backend (`128m` × `24`) and 30 MB per frontend (`10m` × `3`).
Size-based rotation evicts the oldest files as each container reaches its limit.
Use the tenant count and these budgets to check the Docker filesystem's available
space before rolling out. Retained time varies with log volume and container replacement.
[Docker logging driver documentation](https://docs.docker.com/engine/logging/drivers/json-file/)

Schedule the first staging rollout before the next full-stack app deployment.
After the config sync, use the normal pinned-image procedure and deployment lock
to recreate a single staging app service, then verify its served revision and
health. Docker applies logging options when it creates a container. A full-stack
run of `deploy.sh` can apply both changed app service definitions.

Check the current container's logging metadata after the rollout. For a managed
tenant, use its Compose project, generated file and slug-suffixed service name.

```bash
container=$(docker compose -f docker-compose.prod.yml ps -q backend)
docker inspect --format '{{.HostConfig.LogConfig.Type}} {{index .HostConfig.LogConfig.Config "max-size"}} {{index .HostConfig.LogConfig.Config "max-file"}}' "$container"
# Backend should report json-file 128m 24, frontend json-file 10m 3.
```

The managed template applies during provisioning. Schedule existing tenants
individually through the approved tenant reprovision procedure so their generated
Compose files receive the policy. Image refreshes use the already generated files.
Confirm effective logging options, served revision and health before proceeding
to another tenant.

For existing staging Demo, Pide & Grill Preview and Kebab Dilhan, the
provisioner can apply the managed template's Compose logging policy. The
tenant must be active and scripts-managed on the staging box. This mode
refuses changes outside the two logging sections in both the raw YAML and
the resolved Compose model. The checked-in template and running service and
image identities must match the plan at apply time.
The mode takes the existing `/tmp/rumi-deploy.lock` nonblocking. It verifies the
trusted sticky parent and the ownership and identity of the regular, single-link
lock file, opens the file read-only without following links and rechecks the
same inode before publishing. For Demo, it then takes the Demo writer lock on
the Deploy checkout's `tenants/` directory and rechecks that directory at
publication. Pide & Grill Preview and Kebab Dilhan take their respective writer
leases next. These locks use the tracked directories under `tenants/writer-leases/`
in the Deploy checkout so a tenant purge cannot replace the lock inode. The
lease requires real directories under the owned checkout and refuses symlinks,
group-writable or world-writable components, and a replaced inode.

Ordinary Demo provision, runtime branding, teardown and registry image refresh
take the same writer lock. They refuse a competing writer before changing the
Demo runtime. Retry after the other writer finishes. Refresh still processes
other matched tenants when Demo is busy. The compatible order is the existing
host deploy lock when the caller uses it, then the Demo writer lock, then the
Caddy lifecycle lock when needed. Demo Compose-only takes both locks internally.
The staging Frontend workflow directly runs Compose under the host deploy lock.
Direct Compose and Python render calls outside these entry points remain outside
the Demo writer lease.

Ordinary Pide & Grill Preview and Kebab Dilhan provision, runtime branding,
teardown and registry image refresh also take their own tenant lease before
writing. A busy Pide or Kebab lease stops only that tenant's operation. For direct
lifecycle commands, exit 75 means the selected tenant is busy. A refresh still
reports an aggregate failure after processing the other matching tenants. These
leases follow the same host deploy → tenant writer → Caddy order where those
locks apply. Sync the tracked lease directories with their owning scripts before
resuming the supported entry points. Raw Compose and direct renderer commands
require a separate operator writer window.

```bash
cd /opt/rumi/deploy
./provision-tenant.sh demo --compose-only --plan
./provision-tenant.sh demo --compose-only --apply <plan-digest>
python3 tenants/check-demo-log-rotation.py
```

For Pide & Grill Preview, use `pidegrill-preview` in both provisioner commands.
From `/opt/rumi/tenants/pidegrill-preview`, use `docker compose ps -q` for
`backend-pidegrill-preview` and `frontend-pidegrill-preview`, then use the
`docker inspect` format above to read their effective caps.

For Kebab Dilhan, use `kebabdilhan` in both provisioner commands. The plan
requires the reviewed historical Compose shape and inserts the template's
app logging policy while retaining the original bytes and Redis service.
Docker must report the approved Redis OCI index on the running image and the
approved Linux/amd64 manifest on its container. The mutable Compose reference
is preserved.
Plan again after any service or image change and investigate a manifest
mismatch before applying. Read back the app logging caps with the same
per-service commands after the normal app refresh.

This mode preserves the tenant's env, credentials, application data and Caddy
route. It updates only the generated Compose file and retains the exact previous
file in `.compose-only-logging-backup`. Use `--plan-rollback` followed by
`--rollback <plan-digest>` with the same provisioner mode to restore that file.

The Demo check compares the effective Compose model and running containers
with the managed template and prints only per-service status. Exit 2 means the
rendered policy or running limits are missing or different. Re-run the check
if the project changes during readback. After regeneration, use the next
independently approved [digest-verified app refresh](#tenants-on-moving-tags-refresh-tenant-imagessh)
for each service. Confirm its served revision, health and live logging caps.
Keep the backend restart in the normal release window for its startup migration
and seed checks. Preserve the previous observation interval before recreation.

For checkout retirement observations, record the container start and the retained
observation interval with the classified event counts. Close each interval before
container replacement and preserve only aggregate counts and timestamps.
[Backend checkout observation issue](https://github.com/piwas-21/restaurant-app-backend/issues/159)

### Adding another operator

The `generate` command above always emits a **complete** `users:` document for exactly
one user, and its `>` redirect **replaces the whole file**. Re-running it to "add" a
login silently locks out every existing operator (hit for real 2026-08-29 while adding
a second login to `/logs`). Adding a user is an append/merge, never a regenerate:

```bash
ssh rumi@159.195.137.101
cd /opt/rumi/deploy
# Rollback point first — this file is the only copy of every operator's login:
cp -a dozzle-users.yml "dozzle-users.yml.bak.$(date -u +%Y%m%dT%H%M%SZ)"
# Generate the NEW user into a scratch file, not over the live one:
docker run --rm amir20/dozzle:v10.6.6 generate <user> \
  --name '<Full Name>' --password 'STRONG_PASSWORD_HERE' > /tmp/new-user.yml
# Append the new user's block, skipping the `users:` header line generate emits:
tail -n +2 /tmp/new-user.yml >> dozzle-users.yml
rm -f /tmp/new-user.yml
docker compose -f docker-compose.prod.yml restart dozzle
```

Verify BOTH halves — a `200` alone proves nothing:

```bash
# positive control — the new user's real password must return 200 (sets a jwt cookie):
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://www.rumirestaurant.ch/logs/api/token \
  --data-urlencode 'username=<user>' --data-urlencode 'password=<the real password>'
# negative control — a wrong password must return 401:
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://www.rumirestaurant.ch/logs/api/token \
  --data-urlencode 'username=<user>' --data-urlencode 'password=WRONG'
```

Check the **pre-existing** user too: a bad password there must still return `401`
(not `500`) — that is the tell that the merged YAML still parses. With a valid session
cookie, `/logs/api/releases` and `/logs/api/events/stream` return `200` where an
anonymous request gets `401`.

**A lost Dozzle password is unrecoverable.** The file stores only a bcrypt hash, so
the only remedies are adding a user (above) or regenerating the account — and
regenerating `dozzle-users.yml` **discards every other user in the file**. The
password-rotation advice in the Security paragraph below means exactly that; never
reach for it while another operator still needs their own login.

The same trap exists on **staging**: its first-time setup above uses the same
`generate >` redirect, so a second staging operator needs the same append/merge
recipe (against `https://staging.fooderist.com/logs`).

Security: Dozzle mounts the docker socket **read-only** and is never published to a
host port — it is reachable only through Caddy at `/logs`, gated by its own login.
Logs can contain PII, so the login is mandatory; rotate the password by regenerating
`dozzle-users.yml` and restarting the `dozzle` service — regeneration **drops every
other user**, and a lost password is otherwise unrecoverable (bcrypt; see "Adding
another operator" above).

---

## Developer Portal (`/dev-portal`)

An internal ops dashboard (frontend repo: `src/app/dev-portal/page.tsx`) showing
combined frontend+backend version info, backend diagnostics (DB connectivity,
migrations), and a link to the Dozzle log viewer. It is **deliberately not part of
the tenant app** — no i18n, no tenant login — because RUMI is moving toward
multi-tenant SaaS and this tool must stay decoupled from any one tenant's auth/UI.

Access is gated by **Caddy Basic Auth** at the proxy layer (see `Caddyfile`'s
`/dev-portal` + `/dev-portal/*` block), independent of the restaurant's Admin/Staff
role system — same pattern as Dozzle above, just HTTP Basic Auth instead of Dozzle's
own login page.

**One-time setup / password rotation on the box:**
```bash
ssh rumi@159.195.137.101
cd /opt/rumi/deploy
docker run --rm caddy:2-alpine caddy hash-password --plaintext 'STRONG_PASSWORD_HERE'
# IMPORTANT: double every literal $ in the hash before pasting into .env — Compose
# interpolates .env values when substituting them into docker-compose.prod.yml, so
# a raw `$2a$14$abc...` gets partially swallowed (e.g. `$Gkg` silently resolves to
# "" if no such shell/compose variable exists), corrupting the hash. Escape as $$:
#   $2a$14$Gkg.abc...   ->   $$2a$$14$$Gkg.abc...
# Paste the ESCAPED hash into .env as DEV_PORTAL_AUTH_HASH=... (see .env.example)
./recreate-caddy.sh
# Verify the hash reached the container unmangled (compare byte-for-byte against
# what `caddy hash-password` printed — no warnings like `The "Xyz" variable is not
# set` should appear in the `up` output above; that warning means the escaping was
# missed):
docker compose -f docker-compose.prod.yml exec caddy printenv DEV_PORTAL_AUTH_HASH
```
The diagnostics card additionally requires the developer to be logged into the
restaurant's `/admin` UI as Admin in the same browser (it calls the backend's
admin-gated `/api/diagnostics` via the normal tenant auth token, unchanged) —
the page degrades gracefully if that token is absent.

The frontend's own `/api/frontend/version` route needs a matching exact-path
`handle` block in the Caddyfile. Caddy matches `handle` blocks by path specificity
(exact paths beat the `/api/*` wildcard) regardless of document order, so this
works even though the block also happens to be placed above the generic `/api/*`
block for readability. See the comment above that block in `Caddyfile`.

---

## Private repository CI runner

The five jobs in `ci.yml` use GitHub's hosted Linux runner by default. When
those jobs cannot start for the private repository, set the repository variable
`DEPLOY_CI_RUNNER_LABEL` to an online label assigned only to the deploy test
runner. Use a disposable Linux guest with a repository-scoped runner registration.
Keep its storage and Docker daemon inside the guest, away from tenant hosts,
host workspaces, and deployment credentials.

Prepare the runner with Git, Bash, GNU core utilities, util-linux, ShellCheck, jq,
Python 3 with PyYAML and venv, curl, tar, gzip, OpenSSL, and Docker Engine with
Compose v2.
Confirm the runner user can access Docker and create both a no-network container
and an internal Compose network. Preload the native `postgres:16`,
`postgres:16-alpine` and `caddy:2-alpine` fixtures when preparing a cold guest. The Gitleaks step
checks the release archive for either Linux ARM64 or x64. The configuration
scan runs without Actions cache storage when a dedicated runner is selected.

Record a UTC cutoff before opening or reopening a PR. Before registering a
runner, read the exact `ci.yml` run and attempt from the authenticated Actions
API. Require a run created after the cutoff with the expected event, PR,
head and base. GitHub can associate a historical run with a newer PR on the
same head and base, so the PR number and head alone are insufficient. Retain the
selected run ID and attempt for subsequent checks.

For a PR, record the current synthetic merge SHA only after checking that its
parents and tree match the reviewed head, base and candidate. The workflow run's
`head_sha` identifies the PR head and cannot confirm the runner's checkout SHA.
If the checkout changes or the API evidence is ambiguous, review the new
candidate and locate its fresh event before retrying.

Install [the job-start guard](.github/scripts/private-ci-require-job.sh) from
the released source in the disposable guest before registering the runner.
Set `ACTIONS_RUNNER_HOOK_JOB_STARTED` to the installed script's absolute path.
Write the operator-verified run ID, attempt, event and checkout SHA as four
space-delimited fields in `/etc/deploy-ci/job-receipt`, owned by the guest
administrator and read-only to the runner user. The guard checks the assigned
job before checkout and identifies mismatched fields without printing values.

Verify all five checks and the separate Sonar analysis before running the normal
merge gate. Keep the runner available for any subsequent release checks. Remove
the selector and retire the guest after the CI window. Box sync, tenant
provisioning, and scheduled checks keep their own workflows and credentials.

## Emergency manual deploy (CI/SSH-from-Actions unavailable)

Use an already-published `sha-<40-hex-commit>` tag available to the deploy user.
From the deploy checkout, replace the example tag before running the command.
The production wrapper connects as root, so run the deploy as `rumi` under
the same lock used by the Actions workflows.

```bash
bash .ssh/box.sh 'cd /opt/rumi/deploy && runuser -u rumi -- env BACKEND_TAG=sha-REPLACE_WITH_FULL_COMMIT flock -w 300 /tmp/rumi-deploy.lock ./deploy.sh'
```

Set `FRONTEND_TAG` instead for a frontend rollback. Omit the tag assignment to
redeploy the current pins. `deploy.sh` persists the selected tag in `.env`
before it pulls images. Check the saved pins if the pull fails. Verify both
app revisions and follow the database compatibility and tenant guidance in
[Rollback](#rollback).

---

## Updating infra files (compose / Caddyfile / deploy.sh)

Open a PR to `develop`, then release to `main`. Infra changes trigger the
production and staging sync workflows. They copy files without restarting
services, retain generated `caddy-tenants/<slug>.caddy` files and exclude
box-local settings. Their leftover-file reports use read-only rsync dry runs.
Review each reported file before removing it. An unavailable or incomplete
report emits a warning without blocking the static sync.

The full syncs and staging registry-only sync take `/tmp/rumi-deploy.lock`
first and the `caddy-tenants` lifecycle lock second, for the entire remote
transfer. They refuse a pending Caddy activation. The Actions wrapper uses the
box's Bash login shell, existing `caddy-lifecycle.sh` and `caddy-tenants` directory.
The receiver command also supports macOS openrsync for guarded operator transfers.
First-time setup still seeds those files through the [box setup](#box-setup)
before regular syncs begin.

- A `docker-compose.prod.yml` change takes effect on the next `./deploy.sh`.
- A `Caddyfile` change needs the **caddy container recreated**, not just reloaded:
  `bash .ssh/box.sh 'cd /opt/rumi/deploy && ./recreate-caddy.sh'`.
  This command uses the local Caddy image and leaves the application containers running.
  **Do not use `caddy reload`** — `sync-to-box.yml`'s rsync replaces `Caddyfile` via an
  atomic rename, which leaves the caddy container's single-file bind mount pinned to
  the *old* inode. `caddy reload` re-parses a file the container can no longer see as
  changed, so it silently no-ops on the new content. Verify the fix took with
  `bash .ssh/box.sh 'cd /opt/rumi/deploy && md5sum Caddyfile && docker compose -f docker-compose.prod.yml exec caddy md5sum /etc/caddy/Caddyfile'`
  — both hashes must match.

For the HSTS policy, check a frontend page, `/api/health`, a safe upload GET and
the existing redirects using ordinary trusted HTTPS. Confirm one HSTS header
where the edge supplies the default and preserve any upstream policy. Verify the
Classic staging names and Demo before the broader rollout. RUMI's site picks up
the main Caddyfile change at locked recreation. Existing managed site fragments
pick up the template through their approved route update and guarded reload.

`.env` and `app-secrets.json` are **never** synced (excluded) — edit those on the
box directly.

## Container resource limits (DEV-PHASES W0, since 2026-07-07)

Every service in `docker-compose.prod.yml` (and each tenant instance via
`tenants/templates/docker-compose.tenant.yml.tpl`) carries `mem_limit` + `cpus`:
backend **1g / 2 cpu**, postgres **2g / 2 cpu**, frontend/sofra **512m / 1 cpu**,
caddy/redis/dozzle **256m**. These are OOM/runaway *guardrails* (3–8× the peaks
observed in the 2026-07-07 `docker stats` sizing snapshot), not tight quotas — a
leaking container gets OOM-killed and restarted (`restart: unless-stopped`)
instead of taking the box down.

**Postgres connections (2026-07-09, workspace cost plan §5.2):** the shared
postgres runs `max_connections=300` (compose `command`), and every backend
connection string carries `Maximum Pool Size=20` (base compose + tenant tpl) so
N backends can't exhaust the server (Npgsql's default pool is 100 *per
backend*). Postgres `mem_limit` is 2g to match the higher ceiling. Already-
rendered tenant composes keep their old connection string until the tenant is
re-provisioned (idempotent re-run re-renders compose).

- Limit changes take effect on the next `up -d` (containers are recreated).
- If a service starts getting OOM-killed legitimately (check
  `docker inspect <ctr> --format '{{.State.OOMKilled}}'` / Dozzle), raise its
  limit in a PR — don't remove it.
- **Quarterly re-tune** (DEV-PHASES §4.6): snapshot
  `docker stats --no-stream` on both boxes, compare against the limits, adjust
  in a PR with the new numbers in the commit message.

### Snapshot 2026-07-09 (DEV-PHASES W3 — first quarterly re-tune) → **no change**

Read-only `docker stats --no-stream` + `docker inspect .State.OOMKilled` on both
boxes. **Every container is under 19 % of its limit; zero restarts, zero OOM
kills** — the guardrails hold with ~5–6× headroom, nothing to tune.

| Service | Limit | Prod (159.195.137.101) | Staging (159.195.34.105) |
|---|---|---|---|
| backend | 1g | 178 MiB (17 %) | 164 MiB (16 %) |
| frontend | 512m | 75 MiB (15 %) | 71 MiB (14 %) |
| sofra | 512m | — (staging-only) | 95 MiB (19 %) |
| postgres | 1g | 24 MiB (2 %) | 24 MiB (2 %) |
| redis | 256m | 8 MiB (3 %) | 8 MiB (3 %) |
| caddy | 256m | 25 MiB (10 %) | 22 MiB (9 %) |
| dozzle | 256m | 14 MiB (6 %) | 15 MiB (6 %) |

Prod box: 15 GiB RAM, ~14 GiB free at snapshot. (This also confirms a
*co-located* self-hosted Sentry is a non-starter — its ~16 GiB minimum would
starve the live client stack — so error tracking stays on Sentry SaaS EU.)

## Cron redundancy (`cron-fallback.sh`)

On 2026-08-24 GitHub began refusing to **start** every scheduled job on `piwas-21/sofra` —
an Actions billing block: `"steps": []`, a job that lived one second. All six scheduled
workflows were down for **six days** and nothing noticed. It was found because a release
coordinator happened to open the Actions tab (#165).

A watchdog *inside* Actions would have been killed by the same block. **A signal that only
reports when its own reporter is alive is not a signal.** So the second trigger runs from
the box's own crontab, on the box's own clock, needing nothing from GitHub.
Install these entries on the host serving `sofrapiwas.com` (currently the staging
box), where `SOFRA_CRON_SECRET` is configured. The separate RUMI production box
serves `rumirestaurant.ch`. If Sofra moves, transfer the entries with the control
plane and verify a scheduled `200` in `/opt/rumi/cron-fallback.log`:

```cron
# Redundant cron triggers (#165). Offset from the GitHub Actions schedule on purpose —
# these are a SECOND path, not a replacement, and either alone keeps the sweeps running.
 8 14 * * *   /opt/rumi/deploy/cron-fallback.sh trial-warnings >> /opt/rumi/cron-fallback.log 2>&1
 7,37 * * * * /opt/rumi/deploy/cron-fallback.sh go-live        >> /opt/rumi/cron-fallback.log 2>&1
47 9,19 * * * /opt/rumi/deploy/cron-fallback.sh backup-alerts  >> /opt/rumi/cron-fallback.log 2>&1
17 11 * * *   /opt/rumi/deploy/cron-fallback.sh retention      >> /opt/rumi/cron-fallback.log 2>&1
```

`go-live` runs half-hourly because a tenant waiting to be announced is waiting on it; the
other three are daily, offset by hours from the Actions runs.
Each sweep records one outcome when the crontab sends stdout to the configured log file.
Interactive runs write the outcome to both the terminal and the log.

### Is double-firing safe? Measured, not assumed

Each endpoint called twice back to back against the live control plane, 2026-09-04:

| endpoint | 1st | 2nd |
|---|---|---|
| `trial-warnings` | `{"considered":0,…}` | identical |
| `go-live` | `{"considered":0,"announced":0,…}` | identical |
| `retention` | `{"deleted":{…0,0,0}}` | identical |
| `backup-alerts` | `{"decision":"recovered","emailed":true}` | `{"decision":"healthy","emailed":false}` |

The first three are **send-once by audit marker** — firing again sends nothing. The fourth
is **edge-triggered**: it mails on a state *transition*, so a second call does not duplicate
a mail, but an extra call can notice a transition sooner than Actions would have. A
difference in timing, not in content — and the reason the schedule above is offset rather
than doubled up.

### It fails loudly, on purpose

The caller *workflows* warn-and-exit-0 when `CRON_SECRET` is absent, which is right for a CI
job nothing depends on. This script **refuses**, because it exists precisely because the
other path went quiet, and a fallback that silently does nothing is the same defect wearing
a different hat. Verified: a wrong secret logs `FAIL … 401` and exits 1; a missing one
refuses before making any request.

The fallback validates the sweep result before recording success. A backup alert
that could not send or a mail sweep with failed deliveries records a failure even
when the endpoint returned HTTP 200. An intentionally disabled retention sweep
is logged as `SKIP` and does not count as a successful run. The log records the
sweep, HTTP status and fixed outcome without copying the response body. Other
requested sweeps still run, and the command exits nonzero if any sweep failed.

The secret is the box `.env`'s `SOFRA_CRON_SECRET` (mapped to `CRON_SECRET` in the sofra
container). Rotating it means rotating the GitHub Actions secret too, or the two paths
disagree — see [rotate-secrets.md](docs/runbooks/rotate-secrets.md).

The companion is a **freshness readout** on the founder's `/admin`, so a reader can see when
each sweep last actually ran: piwas-21/sofra#209.

### Weekly provisioning and token-check evidence

`check-actions-freshness.py` runs outside GitHub Actions and reads the latest
completed **scheduled** run of `provisioning-smoke.yml` and `token-check.yml`.
A successful manual run can diagnose an incident. The monitor still waits for
a successful scheduled run to confirm recovery.

Use a separate fine-grained GitHub credential restricted to this repository
with **Actions: read**. Store it in `/opt/rumi/.deploy-actions-read-token`,
owned by the staging-box cron user with mode 0600. Redirect the file into
standard input and pass the HTTPS GitHub API origin explicitly. The checker
validates the origin before reading the credential and treats redirects as
unavailable evidence. An off-runner scheduler with a monitored alert channel
can also call the script.

```sh
python3 /opt/rumi/deploy/check-actions-freshness.py \
  --api-origin https://api.github.com < /opt/rumi/.deploy-actions-read-token
```

A fresh result requires the expected probe job and its verification steps to
have completed successfully within the last eight days. The checker reads jobs
from the specific run attempt and treats missing, incomplete or mismatched
job evidence as unavailable. `MISSED` means a recent scheduled run completed with
no runner steps. Check that run's annotations for billing or queue errors.
`FAILED` means runner steps executed and the workflow ended unsuccessfully.
`STALE` means there is no completed run within the window, and `UNAVAILABLE`
means the monitor could not verify the evidence. The checker exits nonzero
for all four conditions and prints the run link when one is available.

If the staging-box crontab has verified mail delivery, add a daily entry like
the one below. Healthy output goes to syslog and exceptions go to the
crontab's operator mailbox. Verify that mailbox receives a controlled failing
result before relying on the entry. If cron mail is unavailable, route its
nonzero result through an existing off-runner alert channel.

```cron
23 18 * * * snapshot=$(python3 /opt/rumi/deploy/check-actions-freshness.py --api-origin https://api.github.com 2>&1 < /opt/rumi/.deploy-actions-read-token) && logger -t deploy-actions-freshness "$snapshot" || echo "$snapshot"
```

<a name="backups"></a>

## Backups & restore

> **Rotating a secret?** [docs/runbooks/rotate-secrets.md](docs/runbooks/rotate-secrets.md)
> — one section per secret, written from a rotation actually rehearsed on staging.
> `RESTIC_PASSWORD` in particular is **re-key, not rotate**: changing the value orphans every
> existing snapshot, and no procedure in this file recovers from losing it.

**Design** (workspace cost plan §10.1 — box loss must not mean data loss): both
boxes dump nightly to a local dir; prod then ships everything off-box with
restic. Each box's data ends up **encrypted on the other box**:

| Script | Runs on | Produces |
|---|---|---|
| `backup-dump.sh` | both boxes, 02:15 box-local (cron) | `/opt/rumi/backups/dumps/`: `pg_dumpall` of the whole cluster (all DBs + roles), uploads-volume tar, `/opt/rumi/tenants` tar, box-config tar (`.env`, `app-secrets.json`, `dozzle-users.yml`); when present, a standalone `catalogue-<ts>.dump`; **plus `dumps/tenants/<slug>/<slug>-scheduled-<ts>.sql.gz`, one per managed tenant** (calls `backup-tenant.sh`); keeps 7 days locally, then prunes the archive on its own clock | <!-- pragma: allowlist secret -->
| `backup-tenant.sh <slug>` | both boxes, from the nightly loop or on demand | one tenant's `pg_dump` + a `.sha256` sidecar. **Complements, never replaces, the cluster dump** — see below |
| `backup-archive-tenant.sh <slug>` | both boxes, from `deprovision-tenant.sh` or by hand | `archive/<slug>/<ts>/{db.sql.gz,uploads.tar.gz,manifest.json}` — the **long-retention** copy of a departed tenant. `--prune` expires archives past the horizon |
| `restore-tenant.sh <slug>` | both boxes | **rehearses** a restore into a throwaway database (default), or performs a real one with `--into <db> --force` |
| `backup-erase-tenant.sh <slug>` | both boxes | deletes a tenant's artifacts and (on prod) rewrites them out of both restic repos — the GDPR reach-in |
| `backup-agent.sh` | both boxes, `*/5` (cron) | pushes the inventory to the sofra control plane and executes the jobs it hands back |
| `backup-offsite.sh` | **prod only**, 03:00 (cron, root) | restic **repo A** `sftp:rumi@staging:/opt/rumi/backups/restic-prod` ← prod dumps · restic **repo B** `/opt/rumi/backups/restic-staging` (on prod) ← staging dumps (rsync-pulled first) · **each repo now holds two tagged series with different retention** — `--tag prod-dumps`/`staging-dumps` at `--keep-daily 7 --keep-weekly 4 --keep-monthly 6`, and `--tag tenant-archive` at `--keep-within 24m` — then one `prune` + `check --read-data-subset=10%` per repo |

Key direction is deliberately one-way: **prod holds the only cross-box key**
(`/root/.ssh/rumi_backup_ed25519` → `rumi@staging`, `restrict,from=` pinned in
staging's `authorized_keys`). Staging never gets a key to prod — no
privilege-escalation path from the weaker box to the client box. Both repos are
restic-encrypted with the password in `/root/.rumi-backup-env` (prod, mode 600);
**escrow that password off-box** (owner's workspace-root `.env` + password
manager) — after a prod loss the staging-held repo A is unreadable without it.
On 2026-11-26 the workspace-root `.env` copy opened both repositories with a
read-only snapshot listing. Repeat this check after each re-key.

`/root/.rumi-backup-env` template (never in git):

```
RESTIC_PASSWORD=<generated once — escrowed>
# Optional overrides (defaults live in backup-offsite.sh):
# STAGING_HOST=159.195.34.105   STAGING_USER=rumi
# SSH_KEY=/root/.ssh/rumi_backup_ed25519
# REPO_PROD=sftp:rumi@159.195.34.105:/opt/rumi/backups/restic-prod
#   -> later, swap to an s3:/b2: URL for a third-party off-site tier
#      (true provider-level DR — cost plan §10.1's ~€4-6/mo upgrade).
```

**One-time setup** (done 2026-07-09; repeat only on a box rebuild):

1. prod: `apt-get install -y restic` · `ssh-keygen -t ed25519 -f /root/.ssh/rumi_backup_ed25519 -N '' -C rumi-backup-prod` · `ssh-keyscan 159.195.34.105 >> /root/.ssh/known_hosts`
2. staging: `install -d -m 700 /opt/rumi/backups` · append to `~rumi/.ssh/authorized_keys`: `restrict,from="159.195.137.101" <pubkey>`
3. prod: write `/root/.rumi-backup-env` (template above, `chmod 600`) · `restic init` on both repos — **repo A needs the same `-o "sftp.command=ssh -i /root/.ssh/rumi_backup_ed25519 -o IdentitiesOnly=yes rumi@159.195.34.105 -s sftp"` as backup-offsite.sh** (non-default key name; plain ssh won't offer it)
4. crontabs — staging (`crontab -e` as rumi): `15 2 * * * /opt/rumi/deploy/backup-dump.sh >> /opt/rumi/backups/backup.log 2>&1` · prod (root): the same at 02:15 → `/var/log/rumi-backup.log`, plus `0 3 * * * /opt/rumi/deploy/backup-offsite.sh >> /var/log/rumi-backup.log 2>&1`. **Since 2026-08-21, both boxes also run the control-plane agent** — `*/5 * * * * /opt/rumi/deploy/backup-agent.sh >> …/backup.log 2>&1` (it is a host cron job, not a container, and it is inert until `BACKUP_AGENT_SECRET` is set).
5. `restic >= 0.14` on prod — `backup-erase-tenant.sh` uses `restic rewrite --exclude … --forget`, which is what makes a deletion request reachable inside an existing snapshot. `restic version` on the box; `apt-get install -y restic` if it predates that.

**Verify backup production and shipment.** Find the most recent successful
nightly run in `/var/log/rumi-backup.log` on prod or
`/opt/rumi/backups/backup.log` on staging. For the base stack, match the
completed job to the same UTC timestamp on the nonempty cluster dump and
uploads archive. Check the uploads phase for a tar warning. The final dump
marker can precede a per-tenant failure summary, so check that separately.
The offsite job reports shipment and runs `check --read-data-subset=10%`.
For an authorized repository inventory, filter `restic snapshots` by
`prod-dumps` in repo A or `staging-dumps` in repo B. Both repositories also
hold the separately tagged `tenant-archive` series.

**Restore one database.** In an authorized recovery environment, record the
snapshot ID from the correct dump series and inspect the snapshot file paths
with `restic ls`. Select a specific cluster dump and extract only that file to
a private scratch directory using `restic -r <repo> restore <snapshot-id> --target
<scratch> --include <absolute-snapshot-file-path>`. Restic retains the absolute
path under the scratch root. Repo A's production files are under
`/opt/rumi/backups/dumps/` in the snapshot. Repo B's staging files are under
`/opt/rumi/backups/staging-mirror/`.

Repo A uses the SFTP options from [`backup-offsite.sh`](backup-offsite.sh).
The gzip contains cluster-wide SQL with roles and database creation and
cleanup statements. Initialize a disposable PostgreSQL 16 instance with a
bootstrap superuser name absent from the dump. Connect to its `postgres`
database with `psql -X` for the cluster load, then extract the required
database with `pg_dump`. See the [PostgreSQL cluster dump notes](https://www.postgresql.org/docs/16/app-pg-dumpall.html#APP-PG-DUMPALL-NOTES).

**Restore the whole box.** Provision the replacement, then select the exact
snapshot and intended dump timestamp from the surviving box's dump series.
Load the cluster dump into the fresh PostgreSQL instance. Restore the matching
uploads to the volume and the matching `deploy-config` and `tenants` archives
to their intended paths. Start the replacement stack and verify it before
re-pointing DNS. Drill this quarterly alongside the re-tune.

Preserve named volumes during redeployments. Redis, Data Protection keys and
Caddy state require separate preservation if the recovery plan depends on
them.

### Two retention regimes, and why (2026-08-21)

The rolling backups above answer **"the box burned down last night"**. They cannot answer
the question the owner actually asked — *"keep a tenant's data even if they are in trial,
in case they want to come back later on"* — because `--keep-monthly 6` tops out at about
six months, and a trial tenant who returns after eight has **nothing**. Stretching the
rolling series to two years would multiply the nightly cost of *every* tenant to serve the
one who left.

So there are two regimes with two clocks, on purpose:

| | Operational (`dumps/`) | Archive (`archive/<slug>/<ts>/`) |
|---|---|---|
| Answers | box loss, "yesterday's data" | "the tenant is back, months later" |
| Written | every night, every tenant | **once**, when a tenant departs |
| Contents | cluster dump, per-tenant dumps, volume tars, box config | that tenant's DB + uploads + a manifest |
| Kept | 7 days local · 7d/4w/6m off-box | **24 calendar months** (`ARCHIVE_KEEP_MONTHS`) |
| Pruned by | `find -mtime` + `restic forget --tag …-dumps` | the timestamp **in the name** + `restic forget --tag tenant-archive` |

**Why 24 months and not "forever".** It is the longest window this business already commits
to elsewhere — `docs/privacy/retention.md` sets 18 months for audit logs and 24 for
reservation contact PII — so the archive never outlives the policy that governs what is
inside it. Two years also covers the realistic return: a restaurant that closes for a
season, a partner who re-signs a client, an owner who changes their mind. "Forever" is not
a retention policy, it is the absence of one, and it is the thing a regulator asks about
first. Change it in one place (`ARCHIVE_KEEP_MONTHS`, box `.env`) and both the local prune
and the restic policy move together.

⚠️ **The `--tag` arguments in `backup-offsite.sh` are load-bearing.** `restic forget` with
no tag filter applies its policy to *every* snapshot in the repo — the moment archive
snapshots share a repo with dump snapshots, an untagged `forget --keep-monthly 6` silently
deletes the multi-year archive six months in. Every `forget` in that script is tag-scoped.

**Prune is anchored to the timestamp in the name, not to `mtime`.** An rsync, a restore or a
filesystem move rewrites `mtime`, which would silently reset a two-year retention (or
expire it early). A `.hold` file inside an archive directory pins it indefinitely — that is
the legal hold for an open dispute or a pending data-subject request.

### Per-tenant dumps: why they complement `pg_dumpall`, not replace it

`cluster-<ts>.sql.gz` is the **box-loss** path and it is the only artifact that carries the
**roles**, so a bag of per-database dumps can never replace it. What it cannot do is give
you *one* tenant without carving a customer out of an all-database file under pressure —
and it is not a shape any product feature ("back me up", "restore me") can be built on. So
both exist. The extra cost is bounded and was measured before it was accepted: tenant
databases are small (the entire staging restic repo is 18 MiB across 11 snapshots), and the
loop writes one gzip per tenant per night. It deliberately does **not** duplicate uploads —
those are the big bytes, they change rarely, and `tenants-<ts>.tar.gz` already covers them
box-wide. A tenant's files get their own copy exactly once: when they leave.

`managed: legacy` (RUMI, tenant 1, ADR-006) is excluded from the per-tenant dump
selector in `backup-lib.sh`. RUMI uses the base Compose project on prod. Its
`restaurantdb` is in `cluster-<ts>.sql.gz` and files from the base
`deploy_uploads` volume are in `uploads-<ts>.tar.gz` from the same nightly run.
These two files have no per-file checksum sidecars or tenant archive manifest.

### When a tenant leaves

`deprovision-tenant.sh <slug> --drop-db` (or `--purge`) now **archives before it destroys**:
the single `pg_dump` it always took is the seed of the archive rather than a lone file in
`/opt/rumi/tenant-backups/`, and the tenant's uploads go with it. It refuses to drop a
database it did not just archive. `--no-archive` exists for the `smoke` fixture only — a
robot torn down 52 times a year must not file 52 archives of synthetic data next to real
customers'. The smoke workflow invokes the staging controller. It creates a fresh database
and role in the reserved `rumi_ci_smoke_` namespace for each run attempt, records the
created PostgreSQL identities, and checks them again immediately before removal.
Teardown also checks its own lease, unchanged registry, and matching files and Docker
resources. The ordinary provision, teardown and restore paths reserve this namespace for CI.
Release and sync the controller and both lifecycle scripts before dispatching smoke. If
custody is refused, inspect the lease and private diagnostics under
`/opt/rumi/tenants/.provisioning-smoke` on the staging box before any manual recovery.
The lease records the temporary quarantine name if PostgreSQL cleanup is interrupted.
The route check uses the loopback `CADDY_ADMIN` listener declared in Compose. It checks that
the running Caddy container matches when the setting is explicit. The existing Caddy default
uses the same listener, so applying this change does not require a container recreate.

Pre-2026-08-21 teardowns left a bare dump in `/opt/rumi/tenant-backups/`. Those files are
still there and still valid; nothing deletes them.

```bash
# archive a lapsed trial WITHOUT tearing anything down (they may still come back)
./backup-archive-tenant.sh <slug> --reason trial-lapsed
# what is kept, and until when
cat /opt/rumi/backups/archive/<slug>/*/manifest.json
```

### Managed tenant database rehearsal

Rehearsal checks whether the selected database artifact loads. Use the tenant
restore script for managed tenant dumps and archived databases.

```bash
# REHEARSE (the default — it never touches the tenant's real database)
./restore-tenant.sh <slug>
./restore-tenant.sh <slug> --list                    # what is restorable, newest first
./restore-tenant.sh <slug> --from archive:latest     # rehearse the departed-tenant archive
```

The rehearsal checks gzip integrity and validates the recorded checksum when
present. A missing checksum produces a warning. The load into a throwaway
database checks for unexpected PostgreSQL errors and requires the resulting
table count to match the `CREATE TABLE` statements in the dump. It reports the
restored row count, then drops the scratch database and any placeholder role
created for the rehearsal.

`--from latest` selects the newest per-tenant dump by the UTC timestamp in its
filename, across scheduled and manual dumps. With no per-tenant dumps, it
selects the newest archive directory and requires a database dump inside it.
Use `--from archive:latest` to select an archive explicitly. The script prints
the chosen artifact and its age so the operator can spot a stale selection.

The [weekly backup rehearsal](.github/workflows/backup-rehearsal.yml) runs
Tuesdays at 05:23 UTC against the staging box. The automatic sweep selects
`managed: scripts` tenants assigned to that box in its registry, skipping the
temporary `smoke` fixture. Each rehearsal loads the selected tenant database
artifact. A retired tenant still selected by the sweep can exercise archive
fallback once its per-tenant dumps expire. Rehearsal covers the database only,
including when an archive is selected. A failure opens or updates a
`backup rehearsal failed` issue.

**Bringing a returning tenant back for real:**

1. `./restore-tenant.sh <slug> --list` → pick the archive ref.
2. `./restore-tenant.sh <slug> --from <ref>` → rehearse it first. Always.
3. Put the tenant back in `tenants/registry.yml` (status `provisioning`), sync, then
   `./provision-tenant.sh <slug>` — this recreates the role, the database, **fresh secrets**
   and the containers. The archive deliberately holds no `.env`/`app-secrets.json`: a
   two-year-old JWT signing key and printer API key in cold storage are liability with no
   restore value.
4. `./restore-tenant.sh <slug> --from <ref> --into <their db> --force` to load the data over
   the freshly migrated (empty) schema, then restart that tenant's containers.
5. Untar `uploads.tar.gz` from the archive into `/opt/rumi/tenants/<slug>/uploads`.

### Isolated restore proof for pilot table-service data

[Backend #694](https://github.com/piwas-21/restaurant-app-backend/issues/694)
requires a snapshot and restore proof for each database in the proposed
reset. Legacy RUMI and the app staging base database need separate rehearsals
outside the weekly managed-tenant job. The legacy RUMI evidence covers the
completed nightly job, matching cluster and uploads artifacts, reported
offsite shipment and a sampled repository check. An exact isolated restore
of the legacy pair remains open.

Before any approved reset, record the exact backup reference for each
affected tenant and prove the database loads in isolation. For RUMI,
identify the cluster dump and base uploads archive by one UTC dump stamp.
Record the snapshot ID if recovering from restic. Load the cluster dump into
a disposable PostgreSQL 16 instance and extract `restaurantdb`. Check that
the paired uploads archive extracts to private scratch storage and that the
restored application can read the expected uploads. Keep the rehearsal
isolated from tenant traffic, printer jobs and payment providers.

Attach exact aggregate counts for the data in the proposed reset and the
identities and financial history to preserve. Keep the restore result,
before/after counts for any approved reset, and connected workflow acceptance
as separate evidence. The reset scope and authorization are tracked in #694.

### Reading a backup to repair data, not to restore a box (`repair-order-ingredients.sh`)

The other use of these dumps: an **old** snapshot is the only remaining copy of something the live
database has already overwritten. That is a different job from "bring the box back", and it has a
different shape — read one table out of one old generation, and write a **narrow, reversible**
correction into the live database.

`repair-order-ingredients.sh` is the first instance, and the pattern is worth copying. Historic
order lines lost their ingredient text because every product save re-created the
`ProductIngredients` rows their id map points at (fixed in backend #422; the text is frozen at
checkout since #423). The names were recovered from the cluster dumps and the script backfills
them into `OrderItemIngredients`:

```bash
./backup-dump.sh                                                      # a fresh dump FIRST
scp <payload>.tsv root@<box>:/opt/rumi/order-ingredient-repair.tsv    # payload is NOT in this repo
./repair-order-ingredients.sh --data /opt/rumi/order-ingredient-repair.tsv            # DRY RUN (default)
./repair-order-ingredients.sh --data /opt/rumi/order-ingredient-repair.tsv --apply --confirm
shred -u /opt/rumi/order-ingredient-repair.tsv                        # it is customer data
./repair-order-ingredients.sh --rollback --confirm                    # the exact undo
```

Five properties make it safe to run against a live client database, and each is pinned by
`tests/repair-order-ingredients.sh` against a throwaway postgres:

* **Insert only.** No `UPDATE`, no `DELETE` in the apply path. It cannot rewrite a receipt.
* **Per-line gate.** A line that already carries a snapshot is skipped, so a row written by the
  live checkout path is unreachable — which is also what makes a second run insert nothing.
* **An age bound**, because the per-line gate alone is not enough: a MODERN line placed by a guest
  who customised nothing has no snapshot rows either, so a stray recent order id in the payload
  would *fabricate* ingredients rather than give a dead line its words back. Only lines whose order
  predates `--before` (default `2026-08-28`) are eligible.
* **The dry run is the real statement**, executed inside a transaction it then rolls back — pinned
  by a payload postgres rejects, which must fail identically in both modes. A dry run that only
  counts rows is a different query from the one that writes.
* **Stamped, therefore reversible.** Every inserted row carries
  `created_by = order-ingredient-text-repair`, so `--rollback` is exact rather than a guess.

Both directions need `--confirm`: `--apply` writes into a live client database and `--rollback`
deletes out of one, and gating only the second would be an asymmetry waiting for a tired operator.

**The payload lives outside this repo on purpose** — this repository is public and the payload is
one restaurant's order contents. It sits with its dry-run report in the private workspace repo
(`docs/plans/_research/s0r-repair-dry-run.md`), which also holds the recovery measurement, the
coverage table and the exact rows.

Reading one table out of an old generation needs **no restore at all**: `restic dump <snap>
<abs-path> | gzip -dc` streams a single dump file, and its `COPY` block can be read directly. Do the
verification restore in a **throwaway `postgres:16` container** (`docker run --rm --network none`),
never in the box's own postgres — the one in `docker-compose.prod.yml` is the client's.

### Privacy — what an archive contains and how a deletion request reaches it

**It contains personal data**: the restaurant's own customers' order and reservation contact
snapshots, accounts, addresses. The tenant is the controller of that data; we are the
processor. This is stated in each archive's `manifest.json` so nobody has to guess, and the
manifest itself deliberately carries **no** personal data (not even `admin_email`) so it can
be pasted into a ticket when the data beside it cannot.

**Lawful basis / purpose.** Keeping a departed tenant's data is *not* open-ended storage
"just in case": it is (a) the ability to hand a former customer their data back or to
restore them if they return, and (b) our own record of what we processed for them. That
purpose is what bounds the window to **24 months** rather than indefinitely, and it is why
the window sits inside — not beyond — the windows in `docs/privacy/retention.md`.
⚠️ **Contractual follow-up, not a code task:** the tenant agreement should state that on
termination we keep one encrypted archive for up to 24 months and delete it on request. It
does not say so today.

**How an erasure request reaches it** (`docs/privacy/dsr.md` routes the request; this is the
mechanical half):

```bash
# on the box where the tenant lives (staging holds every managed tenant)
./backup-erase-tenant.sh <slug> --confirm <slug> --dry-run   # see it first
./backup-erase-tenant.sh <slug> --confirm <slug>
# then, AFTER the next 03:00 offsite run has rsync --delete'd the mirror, on PROD:
./backup-erase-tenant.sh <slug> --confirm <slug>             # rewrites both restic repos
```

What that reaches, honestly: this tenant's per-tenant dumps and their archive, locally; and
on prod, `restic rewrite --exclude … --forget` + `prune`, which strips those paths out of
existing snapshots and reclaims the blobs. What it does **not** reach: `cluster-*.sql.gz` and
`tenants-*.tar.gz`, which are single objects covering the whole box — surgically editing
every historical dump would mean the backup is no longer the backup that was taken. Those
residuals age out on the ordinary schedule (**7 days locally, at most ~6 months off-box**)
and that is the documented, defensible position for backup media: erasure is immediate in
live systems and in long-term storage, residual copies in time-boxed rolling backups expire
on a stated schedule, and **an old cluster dump is never restored into production without
re-applying the erasure afterwards.** Every deletion leaves a tombstone in
`/opt/rumi/backups/erasures.log` (slug + ref + time — never a name, an email or content).

Individual **end-customer** erasure inside a live tenant remains the backend's job
(`AccountCleanupService`, `ReservationRetentionService`); this section is about the copies
we hold *of the tenant*.

### Owner visibility — the box → control plane contract

The owner cannot manage what they cannot see, so each box **pushes an inventory** and
**pulls jobs**. `backup-agent.sh`, host cron `*/5`:

```
POST /api/telemetry/backups          the whole-box inventory (idempotent upsert)
GET  /api/backups/jobs?box=<role>    pending work for this box
POST /api/backups/jobs/<id>/result   what happened
```

**Every credential points BOX → SOFRA. The control plane never holds a credential that can
reach a box.** That preserves ADR-012 invariant 2 (a compromised public sofra container can
propose a tenant but never provision one) and it is why the obvious alternative is rejected:
giving sofra a GitHub `Actions: write` token to dispatch a backup workflow would work, but
**`Actions: write` cannot be narrowed to one workflow** (runbook §0b) — the same token could
dispatch `deprovision-tenant.yml --drop-db`. A backup feature must not hand anyone a
tenant-destruction primitive. The cost is latency: a job is picked up on the next poll, ≤5
minutes. A backup is not interactive.

`BACKUP_AGENT_SECRET` is the bearer the agent presents, same posture as
`PRINTER_TELEMETRY_SECRET`/`CRON_SECRET`. **The agent runs on the box HOST from cron**, not in
a container, so it reads the box `.env` directly. The **sofra container** needs the matching
value to verify the bearer, and for that it is declared in `docker-compose.prod.yml` — a
`.env` variable does not reach a container unless it is named there. Unset on either side =
inert (the agent exits silently; the routes stay off), so this ships safely before the secret
exists.

**ONE CREDENTIAL PER BOX** (sofra ADR-014 D1a). A single shared value is one credential for
two principals, and the inventory push **PRUNES what it stops listing** — so a compromise of
the weaker (staging) box yielded a bearer that could erase the control plane's whole record of
**prod's** backups and lease away its jobs. That is the very privilege-escalation path the
backup SSH keys are arranged to prevent ("Staging never gets a key to prod"). The control
plane therefore reads a per-box name:

| Where | Variable | Value |
|---|---|---|
| **each box** `.env` (unchanged) | `BACKUP_AGENT_SECRET` | that box's own secret |
| **sofra box** `.env` | `BACKUP_AGENT_SECRET_PROD` | the prod box's value |
| **sofra box** `.env` | `BACKUP_AGENT_SECRET_STAGING` | the staging box's value |

The box side changes nothing — per-box secrets are just *different values under the same
name* there. A bearer that authenticates as one box and claims another gets **403** (**404**
on a job result: a box may not learn that another box's job exists).

The old shared value was **retired on 2026-08-21**, the same day, on evidence rather than on a
date: both agents were observed pushing with their own bearer and a cross-box call was refused
**403 from both directions** against production. It could not be left in place — the retired
value is the one value BOTH boxes hold, so while it authenticated as any box the hole stayed
open behind a closed door. **Consequence for a NEW box:** add its
`BACKUP_AGENT_SECRET_<BOX>` to the sofra box's `.env` and recreate `sofra`, or its agent gets
401, the box goes quiet, and the backup alarm mails about it.

`BACKUP_AGENT_ALLOW_DELETE` is **false unless it is exactly `true`**, per box. With it false,
the worst a compromise of the public control plane can do through this channel is ask for
*more* backups. Whole-tenant erasure is never a job at all — it is a deliberate on-box run
of `backup-erase-tenant.sh`.

**One-time setup for the agent** (per box):

```bash
openssl rand -hex 32                       # the same value on both sides
# box .env:   BACKUP_AGENT_SECRET=…        (+ BACKUP_AGENT_URL if not sofrapiwas.com)
# sofra box:  BACKUP_AGENT_SECRET=…  then  docker compose -f docker-compose.prod.yml up -d sofra
./backup-agent.sh --dry-run                # prints what it WOULD push; posts nothing
crontab -e   # */5 * * * * /opt/rumi/deploy/backup-agent.sh >> /opt/rumi/backups/backup.log 2>&1
```

**Off-box copies — set on ONE box, and it is not the one you expect.** By default the agent
reports what it finds by walking its own filesystem, so every artifact it reports is
`location: local`, always. Set `BACKUP_AGENT_RESTIC_REPO` on the box that physically holds a
restic repository AND its password, and the agent additionally enumerates the newest snapshot
per tag and reports those copies as `restic`.

Measured 2026-08-21, and it decides who can do this: **only prod qualifies.** Staging has no
`restic` binary and no `RESTIC_PASSWORD`, and the repository directory it hosts
(`restic-prod`) is prod's — encrypted and opaque to it. Prod holds `restic-staging`, which is
where the **staging** box's per-tenant dumps land. So the box reporting a tenant's off-box
copy is *not* the box that runs the tenant; that is expected and safe, because the ingest's
natural key is `(box, location, ref)` and the control plane groups artifacts by tenant.

```bash
# PROD box .env only:
BACKUP_AGENT_RESTIC_REPO=/opt/rumi/backups/restic-staging
# BACKUP_AGENT_RESTIC_TAGS defaults to "staging-dumps tenant-archive"
# RESTIC_PASSWORD is read from /root/.rumi-backup-env — never copied into .env
./backup-agent.sh --dry-run     # count should jump from 0 to the tenant dumps in the repo
```

⚠️ **A failure here pushes NOTHING, on purpose.** The ingest is a whole-box upsert that
**prunes what a push stops listing**, so an inventory missing its restic rows does not read as
*"we could not look"* — it reads as *"those copies are gone"*. Every failure (missing key file,
unreadable repo, a tag with no snapshot) therefore aborts the whole push for that tick. The
box then stops reporting, goes `quiet` after six hours, and the twice-daily alarm mails about
it by name. Silence that is alarmed beats a confident wrong answer that is not.

### What the inventory is FOR — the alarm (sofra ADR-014 D5)

Since 2026-08-21 the control plane does not merely render the inventory, it **sweeps
it twice a day and mails the founder** when a tenant is not protected
(`backup-alert-cron.yml` → `POST /api/cron/backup-alerts` → `WAITLIST_TO`). Nothing
new is needed on a box — it reads what this agent already pushed — but two box-side
facts now have a consequence they did not have before:

- **`SOFRA_CRON_SECRET` is what makes the alarm able to speak.** It is shared by all
  four sweeps (retention, go-live, trial-warnings, backup-alerts). Clearing it to
  "turn off the retention purge" also silences the backup alarm; `RETENTION_ENABLED`
  is the switch for that, not this bearer.
- **A box that stops pushing is now an alert, not a gap.** `backup-agent.sh` missing
  six hourly pushes makes its box `quiet`, which the control plane reports as
  UNKNOWN — not protected — for every tenant on it. So an agent left un-cronned after
  a box rebuild will now mail, which is the intended behaviour.

When the `backup-alert-cron` workflow itself goes **red**, that is the alarm for the
alarm: the sweep ran and could not do its job (registry unreadable inside the
container, `WAITLIST_TO` unset, or the send failed). It is never a backup failure by
itself — read the job's JSON body, which names which of the three it was.


## Error tracking (Sentry — DEV-PHASES W3)

Sentry is wired into the apps but **inert until a DSN is set** (the SDK is a
no-op with no DSN, so merging the code changed nothing live):

- **sofra** — full capture (server + browser + root React errors). Browser
  capture needs `NEXT_PUBLIC_SENTRY_DSN` at **image build** time (a build arg in
  the sofra repo's `build-image.yml`) plus the CSP allow it already derives.
- **frontend** (RUMI) — **server-side only** (SSR / route handlers / RSC).
  Browser capture is deferred: it needs a CSP `connect-src` change in the
  frontend `next.config.ts`, a §9 explicit-instruction-only edit.
- **backend** (.NET) — **errors only** (`Sentry.AspNetCore`, env-gated on
  `SENTRY_DSN` in `Program.cs`): no PII, no request bodies, tracing/performance
  off. `SENTRY_ENVIRONMENT` labels the box (both boxes run
  `ASPNETCORE_ENVIRONMENT=Production`); it falls back to the ASP.NET
  environment name when unset.

**Enable server-side capture** (no image rebuild — just env + recreate):

1. Add to the box `.env` (both boxes; value is the Sentry **SaaS EU** DSN —
   low-sensitivity, but config lives on the box, never committed):
   ```
   SENTRY_DSN=https://<key>@<org>.ingest.de.sentry.io/<project>
   SENTRY_ENVIRONMENT=prod   # or "staging" on the staging box
   ```
2. Recreate the services that read it:
   `docker compose -f docker-compose.prod.yml up -d frontend backend` (+ `sofra`
   on staging). Same image, one added env var — Sentry just starts reporting.
3. Verify: trigger a server error and confirm it lands in the Sentry EU
   dashboard; check `docker logs` shows no Sentry init error.

**Self-host later?** The provided DSN is Sentry SaaS EU (EU data residency).
Going self-hosted is just **swapping the DSN value** — no code change — but it
needs its own box (Sentry self-hosted ≈ 16 GiB RAM / ~20 containers; don't
co-locate on a live app box).

## Fleet observability (Track S — printer-app → backend → sofra `/admin/fleet`)

Each tenant backend runs a `FleetSummaryPushService` that POSTs its device roster +
missed-order/error counts to the sofra control plane's `/api/telemetry/fleet` route;
`/admin/fleet` renders them. See
`docs/plans/PRINTER-APP-FLEET-OBSERVABILITY-PLAN.md` in the workspace.

**One shared secret per box, set once — then it's automatic for every tenant:**

1. Generate one secret and put the **same value** on the sofra box **and** every box
   that runs tenant backends:
   ```
   PRINTER_TELEMETRY_SECRET=<openssl rand -hex 32>
   ```
   (staging box `.env` — sofra reads it for the ingest route; prod box `.env` — tenant
   backends read it. Both boxes must carry the identical value.)
2. **New tenants: nothing else to do.** `provision-tenant.sh` flows `PRINTER_TELEMETRY_SECRET`
   + `SENTRY_DSN` from the box `.env` into each tenant `.env`, and the tenant compose wires
   `FleetPush__*` + `SENTRY_DSN` into the backend. The backend auto-migrates the fleet tables
   on startup. So a freshly provisioned tenant reports to `/admin/fleet` automatically. Until
   the secret is set the pusher is **inert** (self-guards on an empty secret) — safe to ship.
3. **Roll sofra** to pick up the ingest secret — `docker compose -f docker-compose.prod.yml up -d sofra`.
4. **RUMI (the main stack):** its `FleetPush__*` is now wired straight into `docker-compose.prod.yml`
   (`FleetPush__Enabled` defaults on; slug `rumi`). So once the backend fleet code is on the prod box
   (backend #199–#203, released to `main` + auto-deployed) and `PRINTER_TELEMETRY_SECRET` is set
   (step 1), just **roll the backend** to pick up the env: `docker compose -f docker-compose.prod.yml up -d backend`.
   The **staging** box must set `FLEET_PUSH_ENABLED=false` in its `.env` — otherwise the staging RUMI
   backend would push as `rumi` too and clobber prod's fleet rows in the single sofra control plane.

**Printer-app onboarding for a tenant** who buys the printer service: they enter three values
in the app's Settings — **API Base URL** (the canonical `https://<registry-domain>`), **Tenant Slug**, and
**Printer Key** (`PrinterSettings.ApiKey`, auto-generated per tenant). `provision-tenant.sh`
prints the base URL and tenant slug in its summary; the key stays in `/opt/rumi/tenants/<slug>/app-secrets.json`.
Admins can manage this access in `/admin/printers` once the host printer agent is configured.
Sofra stores printer-only keys encrypted (ADR-015); tenant servers initiate sync and renewal,
and the control plane still holds no SSH or Docker capability (ADR-012).
See [printer-access.md](docs/runbooks/printer-access.md) for migration, isolated staging setup,
private handover and renewal verification. Existing tokens are imported unchanged.

## E2E menu fixture (staging only) — `SEED_E2E_MENU_FIXTURES`

The printer-app E2E suite cannot assert kitchen routing without a bundle whose components resolve to
**different** kitchens, and staging ships no products at all (backend #238). `E2EMenuFixtureSeeder`
provides one — but it is the only seeder that inserts a **visible, orderable** product, so it is
opt-in and **defaults to false**.

`docker-compose.prod.yml` runs on **both** boxes, so the switch is deliberately the inverse of
`FLEET_PUSH_ENABLED` above: forgetting that one is loud, forgetting this one must be **safe**,
because the failure mode is "E2E Menu Deal" appearing on a paying tenant's menu. Env vars bind
**last** in `Program.cs`, so the compose default also outranks any `SeedSettings` block someone adds
to a box `app-secrets.json` — prod is pinned off, not merely un-enabled.

Per-tenant stacks deliberately have **no such lever**: `docker-compose.tenant.yml.tpl` does not
forward the variable and `provision-tenant.sh` harvests only `SENTRY_DSN` +
`PRINTER_TELEMETRY_SECRET` from the box `.env`, so the fixture cannot reach `demo.sofrapiwas.com`
or any provisioned tenant.

To enable it on **staging only**:

0. **Release this repo first.** A `docker-compose.prod.yml` change reaches a box only after a
   `develop` → `main` PR and the `sync-to-staging.yml` rsync. Skipping this makes steps 1-2 a
   **silent no-op**: without the passthrough the resolved container config is unchanged, so compose
   does not even recreate the container and nothing errors. Confirm first:
   ```
   grep SeedSettings__SeedE2EMenuFixtures /opt/rumi/deploy/docker-compose.prod.yml
   ```
1. Add to the **staging** box `.env` (never the prod box):
   ```
   SEED_E2E_MENU_FIXTURES=true
   ```
   The value must be literally `true` or `false`. Anything else — `0`, `1`, `yes`, `on` — fails
   bool binding, which throws out of the startup migration, so the backend never reaches
   `app.Run()` and restart-loops. (Same hazard the tenant template documents for
   `RateLimiter__AuthPermitLimit`.)
2. Roll the backend so it re-reads the environment and the seeder runs:
   ```
   docker compose -f docker-compose.prod.yml up -d backend
   ```
3. Verify against what the E2E suite actually reads, not the log:
   ```
   curl -s https://staging.fooderist.com/api/products | grep "E2E Menu Deal"
   ```
   The seeder logs at **warning** level on the boot that inserts, but the idempotent path logs
   "E2E menu fixture already present — skipping." at information level — so a log grep returns
   empty on every re-roll after the first and reads as "it never fired". Use
   `grep -i "E2E menu fixture"` if you do want the log, since that matches both paths.

**There is no un-seed.** Turning the flag back off stops future boots inserting; it does not remove
what a previous boot inserted. That is deliberate — production's code path stays a pure early return
with no delete logic in it. To clear a staging tenant, delete these four fixed ids by hand:

```
e2e00000-0000-0000-0000-000000000001   -- combo product ("E2E Menu Deal")
e2e00000-0000-0000-0000-000000000002   -- component ("E2E Beef Burger", FrontKitchen)
e2e00000-0000-0000-0000-000000000003   -- component ("E2E Fries", BackKitchen)
e2e00000-0000-0000-0000-000000000010   -- the MenuDefinition (also the idempotency sentinel)
```

## Sign in with Apple (both boxes) — `Authentication__Apple__ClientIds__0`

The mobile app's Apple button posts an Apple **identity token** to `POST /api/Auth/apple-login`.
Since backend **#406** that token is **verified** rather than decoded, and one of the checks is its
`aud`, which must match a **configured client id**. `appsettings.json` ships
`Authentication:Apple:ClientIds: []`, and the handler **fails CLOSED**: with nothing configured the
endpoint refuses every call with **`503 AppleLoginUnavailable`** and logs an error. That is
deliberate — the old code skipped the audience check when configuration was missing, which is how an
**unsigned** JWT carrying any `email` claim could take over a password account.

So the box has to name the audience, and the audience is the app's **iOS bundle id**:

```
Authentication__Apple__ClientIds__0 = com.rumirestaurant.app
```

(`rumi-mobile/app.json` → `expo.ios.bundleIdentifier`; `expo.android.package` is the same string.)

**It is not a secret and it is not in the secret store.** A bundle id is public — it ships inside
every copy of the app binary and is visible in the App Store listing — so it follows the same rule as
`FleetPush__SofraIngestUrl` and `FLEET_TENANT_SLUG`: tracked config, wired straight into
`docker-compose.prod.yml`, **not** `app-secrets.json`. Two consequences worth knowing:

- The compose default **is the working value**, unlike every other optional backend setting in that
  file, which defaults empty/false. Here "unset" is the broken state, not the neutral one, so
  **neither box needs a `.env` line** and there is nothing to type on a box by hand.
- A box `.env` **cannot** blank it by accident. Measured on compose v2: `${APPLE_IOS_BUNDLE_ID:-…}`
  substitutes the default for an **empty** variable as well as an unset one, so a stray
  `APPLE_IOS_BUNDLE_ID=` line changes nothing. The realistic way a box ends up with no audience is an
  **older `docker-compose.prod.yml` on the box** — a release of this repo that was never rsynced.
  That failure is invisible from outside (the stack is healthy, `/api/health` is 200, only the Apple
  button is dead), so `deploy.sh`'s preflight reads the **resolved** config back and prints a **WARN**
  when no client id comes out of it. `tests/apple-client-id.sh` keeps that guard honest in CI.

**Staging and prod take the identical value** — a tester's phone carries one bundle id whichever box
it is pointed at. `Authentication__Apple__ClientIds__1` is wired to `APPLE_WEB_SERVICE_ID` and left
empty, reserved for the Apple **web** Service ID for the day Sign in with Apple ships on the website;
blank entries are dropped by `AppleAuthSettings.AllClientIds()`, so it is inert until someone fills it.

### Operator step

A compose change reaches a box only after a `develop` → `main` release PR (`sync-to-box.yml` /
`sync-to-staging.yml` rsync the files), and **the rsync restarts nothing** — the running backend keeps
the environment it was started with. So after the release lands, on **each** box:

```
# 1. confirm the file actually arrived (skipping this makes step 2 a silent no-op)
grep Authentication__Apple /opt/rumi/deploy/docker-compose.prod.yml

# 2. recreate the backend so it re-reads the environment
cd /opt/rumi/deploy && docker compose -f docker-compose.prod.yml up -d backend

# 3. verify what the container actually got
docker compose -f docker-compose.prod.yml exec backend printenv Authentication__Apple__ClientIds__0
#   -> com.rumirestaurant.app
```

From the workspace: `bash .ssh/box.sh '<step>'` for prod, `bash .ssh/staging.sh '<step>'` for staging.

Ordering is free: this env var is **inert on the old backend image**, which reads
`Authentication:Apple:ClientId` (singular, a different key) into an audience check whose failure
branch is commented out. So this repo can ship before, with, or after backend #406 — nothing changes
on a box until the new image is there, and Apple login is only *verified* once both are.

An outside-in check exists and costs a login attempt: a POST with a junk `idToken` answers **400**
(`InvalidAppleToken`) when the client id is configured and **503** (`AppleLoginUnavailable`) when it is
not. The `auth` rate-limit policy allows **5 requests / 15 min per IP**, so use it once, not in a loop:

```
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://www.rumirestaurant.ch/api/Auth/apple-login \
  -H 'Content-Type: application/json' -d '{"idToken":"not.a.token"}'
```

**Per-tenant stacks deliberately have no such key.** `docker-compose.tenant.yml.tpl` does not forward
it, so a provisioned tenant's backend refuses Apple sign-in — correct, because the bundle id is RUMI's
own app and handing another tenant that `aud` would make its backend accept identity tokens minted for
a different product. A tenant that ships its own app gets its own client id in its own `.env`.

## Reservation quick-action links (both boxes) — `ReservationQuickActions__LegacyLinkCutoffUtc`

The restaurant's new-booking alert mail carries two buttons, `GET /api/reservations/{id}/quick-approve`
and `.../quick-reject`. They are opened from an inbox, so they carry no session and stay
`[AllowAnonymous]`. Until backend **#410** the bare reservation id **was** the whole authorisation — and
`POST /api/Reservations` is anonymous and hands that id back to whoever made the booking, so **a guest
could approve their own table** (backend **#402**). Since #410 the link must carry a signed, expiring
`?token=`.

Breaking every mail already in the restaurant's inbox on release day would strand whatever bookings
were still undecided, so a **token-less** link is still honoured while its own booking is younger than
`ReservationQuickActions:LegacyLinkGraceDays` (**14** days, measured from that reservation's
`CreatedAt`). That window is anchored per booking, which is what lets it close by itself — but on its
own it also covers bookings made **after** the release, i.e. it leaves #402 reachable for two more
weeks. The cutoff closes that on day one:

```
ReservationQuickActions__LegacyLinkCutoffUtc = 2026-08-25T00:52:24Z
ReservationQuickActions__LegacyLinkGraceDays = 14      # the backend's own default; see the follow-up
```

No reservation created **at or after** that instant may ever take the token-less path. Mails sent
before it keep working for their own 14 days.

### Why that exact second

It is a **measurement, not a round number**, and it is wrong in both directions:

- **later** — every booking made in the gap can still be approved with the id alone: #402, still open;
- **earlier** — the last alert mails the **old** image sent carry no token, and their buttons would be
  dead in a real restaurant's inbox.

The instant is when the release image began serving on prod: `docker inspect deploy-backend-1` →
`StartedAt 2026-08-25T00:52:22.197507985Z`, first request accepted at *"Now listening on:
http://[::]:8080"* `2026-08-25T00:52:24.772025841Z` (backend PR **#412**, comment `5403547658`),
truncated **down** to the whole second so it can only sit at or before the first served request.

### It is not a secret, and the shape matters

A release timestamp is public — the git log says the same thing — so it follows
`Authentication__Apple__ClientIds__0` and `FleetPush__SofraIngestUrl`: **tracked config**, wired
straight into `docker-compose.prod.yml`, **not** `app-secrets.json`, and **no `.env` line on either
box**. Env vars bind last, so this also outranks a `ReservationQuickActions` block in a box
`app-secrets.json`.

Measured against the .NET binder on 2026-08-25 (`Configure<ReservationQuickActionSettings>`), because
none of it is guessable from the outside:

| Value | Binds to | Consequence |
|---|---|---|
| `2026-08-25T00:52:24Z` | `Kind=Local`, converted back by `AsUtc()` | correct **whatever TZ the container runs in** — keep the `Z` |
| `2026-08-25T00:52:24` (no `Z`) | `Kind=Unspecified`, read **as** UTC | correct, but only because the string happens to be UTC |
| absent or `""` | `null` | window only — #402 reachable for a booking made today |
| `"   "` (whitespace) | `DateTime.MinValue` | **every** token-less link refused — dead buttons in mails already sent |
| `not-a-date` | throws | **not** a startup failure: `Configure<T>(section)` binds lazily, so it throws the first time a person opens a link |

Because the last three are invisible from outside (stack up, `/api/health` 200), `deploy.sh`'s
preflight reads the **resolved** config back and prints a **WARN** for each of them.
`tests/reservation-quick-action-cutoff.sh` keeps that guard honest in CI, freezes the value, and
asserts it stays in the past.

### The one follow-up — retire the legacy path, ~2 weeks after the release

The cutoff closes the hole for **new** bookings; the pre-release mails still work for their own 14
days. Once they are drained — no `Accepted a LEGACY unsigned quick-…` **warning** in the backend log
for a few days — close the path entirely. Check first, then set it, **per box**:

```
# has anybody still used a token-less link?
bash .ssh/box.sh 'cd /opt/rumi/deploy && docker compose -f docker-compose.prod.yml logs --since 168h backend | grep -c "Accepted a LEGACY unsigned quick-"'

# 0 for several days -> retire it (box .env, no release of this repo)
echo 'RESERVATION_QUICK_ACTIONS_LEGACY_GRACE_DAYS=0' >> /opt/rumi/deploy/.env
cd /opt/rumi/deploy && docker compose -f docker-compose.prod.yml up -d backend
docker compose -f docker-compose.prod.yml exec -T backend printenv ReservationQuickActions__LegacyLinkGraceDays   # -> 0
```

Every token-less link then lands on the *"This link can no longer be used"* page, which links to the
reservations dashboard. That is why the day count is wired to a variable at all: without it, closing
the window would cost a release of this repo. **Do not "unset" either variable by leaving an empty
line** — compose's `:-` substitutes the default on an empty value as well as an unset one, so the line
is simply inert (and for the day count that is a mercy: an empty integer does **not** fall back to the
C# default, it throws and takes the links down).

### Operator step

A compose change reaches a box only after a `develop` → `main` release PR (`sync-to-box.yml` /
`sync-to-staging.yml` rsync the files), and **the rsync restarts nothing** — the running backend keeps
the environment it was started with. So after the release lands, on **each** box:

```
# 1. confirm the file actually arrived (skipping this makes step 2 a silent no-op)
grep ReservationQuickActions /opt/rumi/deploy/docker-compose.prod.yml

# 2. recreate the backend so it re-reads the environment  (pull_policy: always — it PULLS)
cd /opt/rumi/deploy && docker compose -f docker-compose.prod.yml up -d backend

# 3. verify what the container actually got
docker compose -f docker-compose.prod.yml exec -T backend printenv ReservationQuickActions__LegacyLinkCutoffUtc
#   -> 2026-08-25T00:52:24Z
```

From the workspace: `bash .ssh/box.sh '<step>'` for prod, `bash .ssh/staging.sh '<step>'` for staging.

An outside-in check that creates no data: a **random** GUID with no token must render the refusal page
— **HTTP 200, no stack trace** — byte-identical to the same call with a junk token, because the route
is not an existence oracle:

```
curl -s -o /dev/null -w '%{http_code}
' 'https://www.rumirestaurant.ch/api/reservations/<random-guid>/quick-approve'
```

Never use a real reservation id for this: on a **Pending** booking still inside the grace window, a
token-less call would **approve** it.

**Per-tenant stacks deliberately have no cutoff.** `docker-compose.tenant.yml.tpl` forwards none of
these keys, and that is correct: a tenant's backend is refreshed on its **own** schedule
(`refresh-tenant-images.sh`), so RUMI's release instant is the wrong cutoff there — it would refuse
token-less links for bookings whose mail that tenant's *old* image sent after this instant. A tenant
keeps the per-booking window, which still closes by itself; give it a cutoff only by measuring the
instant **its** container started the signed build.
