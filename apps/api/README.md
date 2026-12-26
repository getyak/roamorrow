# Roamorrow API

Go service for account context, travel planning, footprints, Daily Brief and the mobile Solo Score lookup.

For production and private installs, see the [deployment and API key guide](../../docs/operations/companion-deployment.md)
and the [hosted Compose runbook](../../docs/operations/travel-beta-backend.md).
The API owns search and route credentials. DSH model credentials belong to
the [Worker](../agent-worker/README.md).

## Purpose

- Authenticate first-party accounts and persist encrypted Companion tasks.
- Execute authorized nearby, web, social and route queries and deliver verified place cards.

- Compute aggregate Solo Scores from existing review records in PostgreSQL.
- Read public travel sources and retain versioned account plans with separate
  previews, confirmations and operation receipts (`internal/travel`).

## Endpoints

| Method | Path                             | Description                                                                                                        |
| ------ | -------------------------------- | ------------------------------------------------------------------------------------------------------------------ |
| GET    | `/healthz`                       | Process health and revision. Use `/readyz` to check database readiness.                                            |
| GET    | `/v1/experiences/:id/solo-score` | Returns the aggregate solo score and review count for an experience. Returns 503 when the database is unavailable. |

Authenticated `GET /v1/harness/companion-runs/capabilities` reports task
availability and tool names. `GET /v1/agent/daily-brief/capabilities` reports
scheduler, café, Worker and push configuration. A listed tool can still fail
if the provider is absent or unreachable.

## Account and Companion backend

Both deployments require a private DSH worker for new Companion runs.
Set `HARNESS_COMPANION_RUNTIME=dsh_openai` or `dsh_deepseek` with the
matching model adapter. Deploy the worker, then API, then the client.
Authenticated `GET /v1/harness/companion-runs/capabilities` reports catalog
version 2, runtime and provider-aware tools. The client declares supported
actions in `X-Roamorrow-Device-Tools`. A declaration never grants access.
Only submit a receipt for the pending call on the same authenticated run.
See [execution, consent and recovery](../../docs/architecture/agent-orchestration.md).

The same binary serves the onboarding harness (frozen wire contract):
`/v1/harness/*` and `/mcp` (MCP Streamable HTTP, 2025-11-25). It uses a
**separate private database** (`HARNESS_DATABASE_URL`, schema `harness`,
migrations in `migrations/harness`) and Roamorrow-issued bearer sessions.

- Backend config + runtime contract: [docs/development/harness-backend.md](../../docs/development/harness-backend.md)
- Historical disposable onboarding stack: `deploy/compose.harness.yml` (project
  `roamorrow-harness-local`, API `127.0.0.1:4437`, no DB host ports,
  `restart: no`) with `scripts/harness/{up,status,probe,migrate,down}.sh`
- `api-server migrate` applies the idempotent harness migrations and exits
  (they also run automatically at startup).

## Travel research and confirmed actions

The same binary also serves `/v1/travel/*`. `POST /v1/travel/public-source`
reads bounded public page/iframe content without an account bearer; it cannot
read or change account records. The remaining travel routes require the same
verified Roamorrow identity as the harness. Account plans, proposals, calendar
bindings and operation receipts use `HARNESS_DATABASE_URL`, including migrations
`0002_travel_plans.sql` and `0003_calendar_write_selection.sql`.

The native foreground research host exposes 14 domain tools. Its automatic
writes save research and independent drafts; existing plans and calendars need
the user's concrete preview confirmation. This does not expand the old `/mcp`
read-tool catalog: `/v1/travel/tools/call` only dispatches `read_source`, and
confirmation routes are not model tools.

- [Travel routes and configuration](../../docs/development/harness-backend.md#travel-research-and-confirmed-action-routes)
- [Native flow and 14-tool contract](../../docs/superpowers/specs/2026-11-02-link-to-trip-tools.md)
- [Implementation and remaining release gates](../../docs/superpowers/specs/2026-11-02-link-to-trip-implementation.md)
- [Layered evals and reproducible commands](../../scripts/evals/link-to-trip/README.md)

[GET-364](https://linear.app/getyak/issue/GET-364/build-travel-plans-from-shared-links-and-ship-the-beta)
tracks the TestFlight beta. Source implementation and controlled tests do not
prove a deployed HTTPS backend, injected archive configuration, Apple processing
or physical-device acceptance.

## Environment variables

| Variable               | Default                       | Description                                                                                                                              |
| ---------------------- | ----------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `DATABASE_URL`         | _(none)_                      | Review PostgreSQL DSN (`postgres://user:pass@host/db`). When absent, the Solo Score route returns 503; Harness uses its independent DSN. |
| `PORT`                 | `8080`                        | TCP port the server listens on.                                                                                                          |
| `DEEPSEEK_API_KEY`     | _(none)_                      | DeepSeek key for review extraction. Without it, `Extract` returns an error and callers degrade gracefully.                               |
| `DEEPSEEK_BASE_URL`    | `https://api.deepseek.com/v1` | OpenAI-compatible base URL; the extractor appends `/chat/completions`.                                                                   |
| `DEEPSEEK_MODEL`       | `deepseek-flash`              | Model id. Legacy ids (`deepseek-chat`, `deepseek-reasoner`, `deepseek-v4-pro`, `deepseek-v4-flash`) normalize forward.                   |
| `HARNESS_DATABASE_URL` | _(none)_                      | Required first-party account database DSN. The current API exits on startup if absent.                                                   |
| `HARNESS_TOKEN_KEY`    | _(none)_                      | Standard Base64 encoding of 32 random bytes. Required for Companion task state and Google token encryption.                              |

`HARNESS_PERSONAL_SYNC_KEY` is a separate 32-byte key for personal sync.
`HARNESS_DAILY_BRIEF_OVERPASS_URL` enables Companion place search even when
the scheduler is off. An optional regional fallback requires both
`HARNESS_COMPANION_OVERPASS_REGION_URL` and `HARNESS_COMPANION_OVERPASS_BOUNDS`
(west,south,east,north). City names alone never authorize sending a device fix.
Use the authenticated `GET /v1/harness/companion-runs/capabilities` to inspect
tools for this account. See the [API template](../../deploy/travel.runtime-env.example)
for optional integrations and the separate encryption key injection.

## Running locally

Set `HARNESS_DATABASE_URL` to a dedicated development PostgreSQL database
before starting. Migrations run on startup. Use an isolated database for testing.

```bash
# From the repo root:
make -C apps/api api-run

# Or from apps/api/:
make api-run
```

## Docker

```bash
docker build -t solo-compass-api apps/api
docker run --rm -p 127.0.0.1:8080:8080 -e HARNESS_DATABASE_URL solo-compass-api
```

The container must be able to reach the database at that address. For the
full stack, use the Compose runbook above.

## Tests

```bash
cd apps/api
go test ./...
```

## Local Roamorrow Agent for AgentRoom

From `apps/api`, build the separate companion with
`go build -o <private-output>/roamorrow-a2a ./cmd/roamorrow-a2a`. Give the
process an authorized first-party `HARNESS_DATABASE_URL`,
`DEEPSEEK_API_KEY` and optional `DEEPSEEK_BASE_URL` through its private
configuration. Set `ROAMORROW_A2A_OWNER_ID` to the verified Roamorrow user ID
of the person connecting their Agent. The process listens on
`127.0.0.1:18856` by default. `PORT` can override the port.

Using that person's signed-in Roamorrow session, send
`POST /v1/harness/a2a/grant` with the session bearer. This issues a separate
`travel-chat` bearer, shown once. In AgentRoom, add the Agent Card at
`http://127.0.0.1:18856/.well-known/agent-card.json` and supply the returned
travel-chat bearer in the credential field. The Roamorrow sign-in remains on
the Roamorrow side. `DELETE /v1/harness/a2a/grant` from the owning session
revokes access and cancels outstanding tasks.

The gateway supports A2A 1.0 HTTP+JSON text chat, task polling and cancellation.
It checks the owner against the account database and sends the current
question to the configured model. It offers no location, calendar, email or
write tools. Walking times and site conditions in a reply are model estimates.
A grant expires after 24 hours and permits up to 60 tasks. Repeated message IDs
reuse the same task while the grant is active. Grants and results live in the
local process, so a restart requires a new grant. The separate executable
does not change the deployed Roamorrow API.

### Account conversation recovery

With first-party authentication the service hosts a browser client at
`/companion`. Serve it over HTTPS on the API origin. Tokens live only in the
open page. The browser supports text chat and pausing or resuming existing
checks. Device tools and permission prompts remain in the native clients.

Apply harness migration 0032 before updating clients. Authenticated
`POST /v1/harness/companion-conversations/sync` takes `{"cursor":0}` on first
login. It returns the stable home conversation, a page of account messages,
a cursor, a more flag and an active run count. Store the cursor atomically
with the rows and only reuse it for that owner and server. Use the original
conversation on edits to existing tasks. The authenticated checks feed
supports `scope=account` alongside the conversation parameter. Model tools
keep the narrower conversation scope.

Only previously stored account messages can be restored. No local attachments,
private journal replies, permissions or unsubmitted drafts are uploaded by this
read path. Clearing the local device snapshot does not delete server history.
The separate optional workspace copies and memory sync retain their consent
and deletion settings.
