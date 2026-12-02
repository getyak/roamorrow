# Roamorrow API

Go service that provides the RAG (retrieval-augmented generation) pipeline for Roamorrow. It aggregates real user reviews into Solo Score calculations and exposes them to the mobile app.

## Purpose

- Persist and query per-experience reviews from a PostgreSQL database.
- Compute aggregate Solo Scores from real review data.
- Extract structured solo metrics from review text via DeepSeek's
  OpenAI-compatible chat/completions API (`internal/reviews/extractor.go`).
- Read public travel sources and retain versioned account plans with separate
  previews, confirmations and operation receipts (`internal/travel`).

## Endpoints

| Method | Path                             | Description                                                                                                        |
| ------ | -------------------------------- | ------------------------------------------------------------------------------------------------------------------ |
| GET    | `/healthz`                       | Health check — always returns `{"status":"ok"}`, no DB dependency.                                                 |
| GET    | `/v1/experiences/:id/solo-score` | Returns the aggregate solo score and review count for an experience. Returns 503 when the database is unavailable. |

## DeepSeek onboarding harness

The same binary serves the onboarding harness (frozen wire contract):
`/v1/harness/*` and `/mcp` (MCP Streamable HTTP, 2025-11-25). It uses a
**separate private database** (`HARNESS_DATABASE_URL`, schema `harness`,
migrations in `migrations/harness`) and verified Supabase bearer auth.

- Backend config + runtime contract: [docs/development/harness-backend.md](../../docs/development/harness-backend.md)
- Local private runtime: `deploy/compose.harness.yml` (project
  `roamorrow-harness-local`, API `127.0.0.1:4437`, no DB host ports,
  `restart: no`) with `scripts/harness/{up,status,probe,migrate,down}.sh`
- `api-server migrate` applies the idempotent harness migrations and exits
  (they also run automatically at startup).

## Travel research and confirmed actions

The same binary also serves `/v1/travel/*`. `POST /v1/travel/public-source`
reads bounded public page/iframe content without an account bearer; it cannot
read or change account records. The remaining travel routes require the same
verified Supabase identity as the harness. Account plans, proposals, calendar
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
| `HARNESS_DATABASE_URL` | _(none)_                      | Private harness database DSN. When absent, harness DB endpoints return 503 (`database` capability false).                                |
| `HARNESS_TOKEN_KEY`    | _(none)_                      | Base64 AES-256 key encrypting Google tokens at rest. Missing config disables the `google` capability.                                    |

## Running locally

```bash
# From the repo root:
make -C apps/api api-run

# Or from apps/api/:
make api-run
```

## Docker

```bash
docker build -t solo-compass-api apps/api
docker run -p 8080:8080 -e DATABASE_URL=postgres://... solo-compass-api
```

## Tests

```bash
cd apps/api
go test ./...
```

## Local Roamorrow Agent for AgentRoom

From `apps/api`, build the separate companion with
`go build -o <private-output>/roamorrow-a2a ./cmd/roamorrow-a2a`. Give the
process the project's existing `SUPABASE_URL`, `SUPABASE_ANON_KEY`,
`DEEPSEEK_API_KEY` and optional `DEEPSEEK_BASE_URL` through its private
configuration. Set `ROAMORROW_A2A_OWNER_ID` to the verified Supabase user ID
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
It sends the current question to the Roamorrow DeepSeek client. It opens no
travel-account database and offers no location, calendar, email, or write
tools. Walking times and site conditions in a reply are model estimates.
A grant expires after 24 hours and permits up to 60 tasks. Repeated message IDs
reuse the same task while the grant is active. Grants and results live in the
local process, so a restart requires a new grant. The separate executable
does not change the deployed Roamorrow API.
