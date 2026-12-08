# DeepSeek onboarding harness — Go backend

Implementation and live acceptance have separate evidence. Real private
PostgreSQL and DeepSeek checks passed; remaining identity, native and endpoint
acceptance is listed in the [acceptance record](../qa/harness-ios-20261024/README.md).
The frozen wire contract lives in
[docs/architecture/deepseek-onboarding-harness.md](../architecture/deepseek-onboarding-harness.md);
this document records the concrete backend configuration, response shapes and
runtime contract that were implemented against it.

## Scope

- Code: `apps/api/internal/harness/**`, wired into `apps/api/main.go`.
- Travel research/action routes: `apps/api/internal/travel/**`, registered by
  `apps/api/internal/harness/travel.go` in the same server.
- Migrations: `apps/api/migrations/harness/**` (private `harness` schema,
  separate from `DATABASE_URL` / `reviews_extracted`).
- Runtime: `deploy/compose.harness.yml`, `deploy/harness.runtime-env.example`
  (the real file `deploy/harness.runtime-env` is git-ignored and must never be committed),
  `scripts/harness/**`.
- Persistent travel beta runtime and local publishing are separate from that
  disposable stack; see the [backend runbook](../operations/travel-beta-backend.md)
  and [local publisher](../operations/local-publishing.md).

## Disposable harness runtime contract

Project `roamorrow-harness-local` (`deploy/compose.harness.yml`):

| Property   | Value                                                                                                             |
| ---------- | ----------------------------------------------------------------------------------------------------------------- |
| API        | `http://127.0.0.1:4437` (loopback bind only)                                                                      |
| PostgreSQL | `postgres:18-alpine`, **no host ports**, compose network only                                                     |
| restart    | `no` on every service (test runtime, never a daemon)                                                              |
| Migrations | inside the runtime image (`/app/migrations/harness`), applied idempotently at startup or via `api-server migrate` |
| Secrets    | `deploy/harness.runtime-env` (never committed, provided outside source)                                           |

Lifecycle/probe commands: `scripts/harness/up.sh`, `status.sh`, `probe.sh`,
`migrate.sh`, `down.sh` (tears down volumes too). See
`scripts/harness/README.md`.

## Configuration (all optional sections degrade visibly, never silently)

| Variable                                                                                          | Missing behavior                                                                   |
| ------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| `SUPABASE_URL`, `SUPABASE_ANON_KEY`                                                               | `email_auth=false`; protected routes return 503 `auth not configured`              |
| `HARNESS_DATABASE_URL`                                                                            | `database=false`; DB-backed routes return 503                                      |
| `HARNESS_MIGRATIONS_DIR`                                                                          | default `migrations/harness` (compose sets `/app/migrations/harness`)              |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, `GOOGLE_REDIRECT_URI`                                 | `google=false`; `POST /google/start` returns 503                                   |
| `HARNESS_TOKEN_KEY` (base64, 32 bytes; `openssl rand -base64 32`)                                 | `google=false`; no Google tokens can be stored                                     |
| `DEEPSEEK_API_KEY`                                                                                | `deepseek=false`; `POST /chat` returns 503                                         |
| `DEEPSEEK_BASE_URL`                                                                               | default `https://api.deepseek.com/v1`                                              |
| `HARNESS_ALLOWED_ORIGINS` (comma separated)                                                       | `/mcp` rejects every `Origin` (fail closed); absent `Origin` (non-browser) allowed |
| `HARNESS_RATE_LIMIT_PER_MIN` / `HARNESS_MAX_CONCURRENT_PER_USER` / `HARNESS_MAX_CONCURRENT_TOTAL` | defaults `6` / `2` / `8`                                                           |

A malformed `HARNESS_TOKEN_KEY` is a hard startup error.

The Compose sample `HARNESS_DATABASE_URL` in
`deploy/harness.runtime-env.example` pins `?sslmode=disable`: the private
Compose Postgres has no TLS and lib/pq would otherwise default to
`sslmode=require`.

## Native account configuration

Set `SUPABASE_URL` and `SUPABASE_ANON_KEY` for the same project as the server,
and `SOLO_HARNESS_BASE_URL` to the accepted HTTPS origin. The origin cannot be
loopback HTTP or contain `/v1/harness`; the client adds endpoint paths itself.
Resolution is process environment, then bundled `Secrets.plist`, then generated
values from the repository-root private `.env`. Keep provider/model secrets on
the server; the native account flow does not need a DeepSeek key.

The earlier harness acceptance did not prove that these three account settings
were present in an uploaded archive. The
[GET-364 TestFlight beta](https://linear.app/getyak/issue/GET-364/build-travel-plans-from-shared-links-and-ship-the-beta)
must verify the selected HTTPS backend, archive configuration and installed
client separately. A successful build/upload alone does not establish them.
The external beta deployment procedure and its separate public HTTPS listener
are documented in [the travel beta runbook](../operations/travel-beta-backend.md).
The normal backend/TestFlight publisher now runs on this Mac; see
[local publishing](../operations/local-publishing.md). Read deployment and upload
results separately; this configuration description alone is not evidence that
an archive was uploaded or accepted by Apple.

`scripts/ios/account-acceptance.sh <registered-artifact>` builds the focused
`AccountAcceptance` scheme inside the shared iOS session, then executes the
account regression and onboarding UI tests. Reuse an existing matching
`.xctestrun` with `xcodebuild test-without-building` inside `dev-ios-session`
for follow-up runs; use a new result-bundle path in that registered directory.

## Local beta release record (2026-11-03)

The owner selected local deployment and made `getyak/roamorrow` private.
Travel data uses this Mac's dedicated resident PostgreSQL container; Supabase
remains the existing account identity provider. This choice does not migrate
accounts or move the travel database into Supabase.

The owner enabled the separate Funnel HTTPS listener on port `10000`, forwarding
to the loopback API. Source-gateway reading was verified through that HTTPS
origin from this Mac, and existing Serve handlers were preserved. This is local
HTTPS/runtime evidence, not an outside-network or installed-iPhone acceptance
result. Database ports and private runtime files remain outside the listener.

Backend updates and TestFlight publishing are now implemented as local commands
in `scripts/release`, documented in the [local publisher runbook](../operations/local-publishing.md).
Main pushes no longer trigger the hosted TestFlight uploader; its manual recovery
path remains available. No merge or TestFlight upload has been confirmed in this
record. A public source read does not establish account-plan or calendar access.

The default test account's two login attempts returned HTTP `400`. The public
key's `anon` role and project reference matched the existing project, and the
Auth settings request returned HTTP `200`; those configuration checks do not
prove a successful login or authenticated profile/plan readback. The current
full-native CI and Apple processing results must still be recorded separately in
[the implementation/release record](../superpowers/specs/2026-11-02-link-to-trip-implementation.md).

## Wire contract (as implemented)

The onboarding routes below use snake_case JSON. Protected routes require the project's Supabase bearer
token verified via `GET /auth/v1/user`; **anonymous and unverified-email
identities are rejected**. The verified subject (`sub`) is the only owner key —
no client-supplied id or metadata ever authorizes access (bodies containing
`user_id`/`email` are rejected as unknown fields).

| Route                             | Response fields                                                                                                                                    |
| --------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------- |
| `GET /v1/harness/capabilities`    | exactly `{email_auth,google,deepseek,database}` booleans                                                                                           |
| `GET /v1/harness/profile`         | `{user_id,email,display_name,home_city,interests,ai_context_consent,google:{connected,email,scopes}}`                                              |
| `PUT /v1/harness/profile`         | accepts only `{display_name,home_city,interests,ai_context_consent}` (all four required; full replacement), returns the profile                    |
| `POST /v1/harness/google/start`   | `{calendar,mail}` booleans, ≥1 true → `{authorization_url,expires_at}`; 503 when unconfigured                                                      |
| `GET /v1/harness/google/callback` | one-use expiring PKCE state → 302 to `solocompass://google-connected?status=connected\|error` (never tokens/PII)                                   |
| `DELETE /v1/harness/google`       | `{disconnected,provider_revocation_confirmed}` (local erasure first, provider revocation attempted, flag honest)                                   |
| `GET /v1/harness/context`         | `{items:[{kind,value,provenance,confirmed}]}` — manual/confirmed context + Google connection scopes; no raw mail or tokens                         |
| `POST /v1/harness/tools/call`     | `{name,arguments}` → `{name,status,result,error,provenance}` (`status` is `ok`\|`error`)                                                           |
| `POST /v1/harness/chat`           | `{message}` (1–4000 runes) → `{reply,tool_calls:[{name,status}],sources:[string]}` (`sources` = provenance labels, e.g. `google_calendar`)         |
| `POST /mcp`                       | MCP Streamable HTTP stateless JSON (2025-11-25): `initialize`, `ping`, `tools/list`, `tools/call`; notifications → 202 empty; `GET`/`DELETE` → 405 |

Tool trace `status` values in `/chat`: `ok`, `error`, `limit_reached`.

### MCP endpoint details

- `Content-Type: application/json` required (415 otherwise); `Accept` must
  include `application/json` (406 otherwise).
- `MCP-Protocol-Version` header, when present, must be `2025-11-25` (400).
- JSON-RPC errors: `-32700` parse, `-32600` invalid request (incl. rejected
  batches and bad `id` types), `-32601` method not found, `-32602` invalid
  params (unknown tool, bad arguments), `-32603` internal.
- `initialize` returns `protocolVersion:"2025-11-25"`,
  `capabilities:{tools:{listChanged:false}}`,
  `serverInfo:{name:"roamorrow-harness",version:"1.0.0"}`.
- `tools/list` returns exactly the three read tools with `inputSchema` and
  read-only annotations; no pagination (non-null `cursor` → `-32602`).
- `tools/call` execution failures return `{isError:true}` with a clear code
  (`consent_required`, `google_not_connected`, `google_not_configured`,
  `missing_scope`, `reauthorization_required`, `token_unavailable`,
  `store_unavailable`, `provider_unavailable`, `rate limit exceeded`) — never
  an invented empty success.
- Origin validated before auth against `HARNESS_ALLOWED_ORIGINS` on **every**
  method including `GET`/`DELETE` (validated before the 405); mismatch → 403
  (DNS-rebinding protection).
- Messages must be exactly one complete JSON value: a second `Decode` must
  return `io.EOF`, so trailing `]`/`}`, second objects and oversized tails
  are `-32700` parse errors. A notification gets 202 only as a valid complete
  single JSON-RPC message.

### Read tools and bounds (server-owned)

| Tool                   | Arguments                                                     | Bounds                                                                                                        |
| ---------------------- | ------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| `get_traveler_profile` | none (any field rejected)                                     | confirmed/manual fields only, **no email**                                                                    |
| `list_calendar_events` | none                                                          | primary calendar, ≤20 events, next 14 days                                                                    |
| `search_travel_mail`   | optional `query` (≤80 chars, `a-z0-9 ,.'@` only, lower-cased) | ≤10 messages, ≤10 metadata attempts, last 30 days, headers + snippet (≤300 chars) only; no bodies/attachments |

Arguments can never select a user, endpoint, date window or mailbox. Unknown
fields, non-object arguments, oversized or present-but-blank values fail.
Mail results carry an explicit `partial` flag: mixed metadata outcomes are
labelled incomplete and all-failed metadata fetches propagate an error — never
an invented empty success.

### Consent matrix

| Caller                      | `get_traveler_profile`        | Google tools                                                           |
| --------------------------- | ----------------------------- | ---------------------------------------------------------------------- |
| Direct (`/tools/call`, MCP) | allowed (own manual profile)  | requires `ai_context_consent` **and** connected **and** provider scope |
| Model (`/chat` tool loop)   | requires `ai_context_consent` | same as direct                                                         |

Without `ai_context_consent`, `/chat` offers the model **no tools at all** and
no account context reaches DeepSeek.

## Travel research and confirmed-action routes

`/v1/travel` is a separate domain contract. Its plan, source and operation fields
use camelCase; capabilities and OAuth responses retain their explicitly named
fields. These routes do not replace the onboarding `/chat` or `/mcp` catalog.

| Route                                                                                  | Behavior                                                                                                                                               |
| -------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `POST /v1/travel/public-source`                                                        | Anonymous, bounded public-source reading only; no account reads/writes or source credential forwarding.                                                |
| `GET /v1/travel/capabilities`                                                          | Verified caller's `source_read`, `account_plans`, `calendar_read`, `calendar_write`, and `activity_booking` booleans.                                  |
| `POST /v1/travel/source`                                                               | Verified caller's public-source reader.                                                                                                                |
| `POST /v1/travel/tools/call`                                                           | Dispatches `read_source` only; confirm/apply names are rejected.                                                                                       |
| `GET /v1/travel/plans`, `GET /v1/travel/plans/:id`                                     | Read the verified owner's versioned formal plans.                                                                                                      |
| `POST /v1/travel/plans/preview`, `POST /v1/travel/plans/preview-user-edit`             | Create immutable plan-change previews; the latter is the native user's explicit edit/unlock path, not a model tool.                                    |
| `POST /v1/travel/proposals/confirm`                                                    | Confirm the exact owned proposal/digest/version and atomically retain the plan and receipt.                                                            |
| `GET /v1/travel/proposals/:id/operation`                                               | Recover the original receipt when a confirmation response was lost.                                                                                    |
| `GET /v1/travel/operations`, `GET /v1/travel/operations/:id`                           | Read owned pending/recoverable operation summaries or a known operation.                                                                               |
| `POST /v1/travel/operations/:id/reconcile`                                             | Check the original operation's provider result without blindly creating it again.                                                                      |
| `POST /v1/travel/google/start`                                                         | Requires explicit `{calendarWrite:true}`; separately requests `calendar.events.owned` through the existing one-use OAuth flow.                         |
| `POST /v1/travel/calendar/availability`                                                | Read the authorized primary calendar through Google FreeBusy. Returns merged busy intervals within the requested range and a host-only grant revision. |
| `GET /v1/travel/calendar/availability-revision`                                        | Check the current availability grant before reusing busy intervals or delivering a reply based on them.                                                |
| `POST /v1/travel/calendar/list`                                                        | Read bounded primary-calendar event references and times with explicit partial coverage.                                                               |
| `POST /v1/travel/calendar/preview`, `POST /v1/travel/calendar/confirm`                 | Separately preview and confirm supported Google single-event changes, retaining per-item receipts.                                                     |
| `GET /v1/travel/calendar/bindings`, `POST /v1/travel/calendar/bindings/preview-delete` | Retain bindings after a draft is deleted and create a separate deletion preview; draft deletion does not delete an external event.                     |

Only `public-source` is anonymous. The other routes derive owner from verified
authentication and reject missing database/provider capabilities. Travel request
bodies are strict JSON with a 256 KiB cap; responses use `Cache-Control: no-store`.
`harness.travel_workspaces` retains owner-scoped plans, proposals, receipts and
bindings with transaction/version checks and row-level security.

### Activity booking approvals

Activity booking requires a host-configured, account-scoped provider. The
authenticated `POST /v1/travel/bookings/preview` returns the provider's exact
activity, date, headcount, currency, amount in minor units, and cancellation policy.
The host persists one `intentId` for the original booking request and reuses it
across quote refresh and recovery.
The user approves those terms through `POST /v1/travel/bookings/confirm` with
the proposal ID and digest. The model tool endpoint has no charge operation.

The host rechecks the quote before submitting. The provider must also compare
the approved version atomically and deduplicate the durable operation ID.
A changed quote needs a new preview and approval. A lost response keeps an
uncertain receipt that can be checked at
`GET /v1/travel/bookings/operations/:id` without submitting a second charge.
The host reports success after readback matches its operation ID and the approved
price, with a confirmed order and a settled payment. Competing proposals are
fenced while a purchase is unresolved. Owner invalidation shares the same lock
as provider dispatch.

### Coordinating two primary Google calendars

An authenticated host creates a request with `POST /v1/travel/calendar/coordination`.
It supplies the selected peer's verified account ID, a fixed time range and an
idempotency key. The returned coordination ID can be handed to that peer.
`GET /v1/travel/calendar/coordination/:id` returns the request only to its two
members. Verified users can issue a time-limited, opaque address with
`GET /v1/travel/calendar/coordination-address`. Creating a request with a
`peerAddress` pins the recipient without copying account identity into the
shared link. The host should show the range before asking each person to send
`POST .../:id/share` with `{"shareBusy":true}`.

The native Companion opens a draft from a request for common availability.
Users explicitly share the invitation in the recipient's trusted conversation.
Opening `solocompass://calendar-coordination/<id>` or pasting it into
Companion only opens the authenticated status. The host retains the creation
key in the originating account's Keychain until it reads back the request.
An exact retry can recover a committed request after the address expires.

`POST /v1/travel/calendar/coordination-connect` requests calendar read or write
scopes as selected in the native interface. It retains existing selected
Google scopes only while matching the original provider subject and epoch.

Sharing authorizes a busy-only lookup of that member's primary calendar and
revalidation of the chosen half hour before either booking. Individual busy
windows and credentials stay in the calendar service. Only the common slot
and each side's booking status travel between participants. Either member can
withdraw sharing with `DELETE .../:id`.

Each member separately requests `POST .../:id/preview-booking` with `{}` and
confirms that member's returned proposal and digest at
`POST .../:id/confirm-booking`. Activate the write only after user confirmation.
Show both booking statuses. Report both scheduled only when both are `booked`.
Use the existing owner-only receipt and reconcile routes for an uncertain
write. Renewable availability can revalidate the original slot after an
expired snapshot or connection change. An expired confirmation needs a new
preview.

### Checking one coordination from an Agent

In a deployment with Google Calendar configured, set
`HARNESS_CALENDAR_AGENT_ORIGIN` to the HTTPS origin that serves the Harness API
to enable A2A status. A member can create a per-request
connection from the native calendar sheet with
`POST /v1/travel/calendar/coordination/:id/agent-connection` and
`{"allowStatus":true}`. Enter the returned card URL and bearer code in the
trusted AgentRoom connection. Each participant issues their own code. Keep
it in the connection's credential field. A new connection rotates only
that member's code. It expires in at most 30 minutes and can be revoked
with `DELETE .../:id/agent-connection`. Ending the coordination revokes
both codes.

The connector is a read-only [A2A HTTP+JSON 1.0 endpoint](https://a2a-protocol.org/latest/specification/).
It uses the verified request bound to the code, returns the common
slot only while current sharing permits it, and describes the two booking
receipts separately. In an approved AgentRoom task team the second Agent
can receive the first Agent's projected result. Calendar approval stays
with each participant in Roamorrow.

The 14-tool research catalog belongs to the native foreground host: location
lookup/routes use its read-only adapters and research/drafts use its encrypted
workspace. Calendar model context also requires explicit consent. The host can
automatically save independent research/drafts, but model tools cannot confirm
formal-plan or calendar mutations. The old onboarding Google selection remains
read-only and cannot acquire write access from historical grants.

See the [tool contract](../superpowers/specs/2026-11-02-link-to-trip-tools.md),
[implementation/release record](../superpowers/specs/2026-11-02-link-to-trip-implementation.md)
and [layered eval runner](../../scripts/evals/link-to-trip/README.md).

## Security invariants

- **Auth**: Supabase `GET /auth/v1/user`, redirects disabled, bounded body,
  generic failures. Anonymous (`is_anonymous`, empty identities) and
  unverified-email users rejected. No synthetic-auth bypass exists.
- **Owner scoping**: every SQL statement filters on the verified subject or
  the unguessable one-use state; all values are bound parameters
  (`store_postgres_test.go` asserts both).
- **Token encryption**: Google tokens AES-256-GCM at rest (nonce-prefixed
  ciphertext), key in `HARNESS_TOKEN_KEY`, plaintext only in memory. Ciphertext
  is AAD-bound to owner + provider + purpose (`google-access`,
  `google-refresh`, `google-pkce-verifier`): cross-user or cross-slot swaps
  fail to decrypt.
- **OAuth**: PKCE S256, one-use state (atomic `used_at`), 10-minute expiry,
  replay/expiry/unknown all fail closed with an error redirect. A denied
  callback consumes its state exactly once. Stored scopes are intersected with
  **this** flow's `calendar`/`mail` selection, so historic grants returned via
  `include_granted_scopes=true` can never enable an unselected source.
- **Connection replacement and disconnect win**: all connection mutations use
  a transaction locking the same owner generation row with `FOR UPDATE`.
  `ReplaceConnection` compares the OAuth state's epoch, advances it, saves the
  new connection and cancels pending states. Disconnect advances that epoch and
  deletes tokens/states. Refresh only updates an existing row with the same
  epoch. Old callbacks or broad-scope/old-account refreshes cannot restore a
  revoked or replaced connection. This is enforced in PostgreSQL.
- **Token refresh**: expired access tokens are refreshed (bounded,
  no redirects) when a usable refresh token exists; rotation is persisted and
  the user's selected scope subset is preserved. A missing/rejected refresh
  (`invalid_grant`) surfaces `reauthorization_required` explicitly — never
  silent empty data. Refresh persistence re-checks the disconnect generation.
- **Upstream HTTP**: every token/code-bearing client (Supabase, Google
  token/revoke/userinfo/APIs, DeepSeek) aborts on redirects; bounded timeouts
  and response sizes.
- **Logging**: access log prints method + URL _path_ + status + duration only
  (never query strings, so OAuth `code`/`state` never leak); recovery logs
  method + path only (no request dump); codes, tokens, mail text and prompt
  text are never logged. Provider/model errors are sanitized.
- **Input**: strict JSON — bodies must be exactly one complete JSON value
  (second `Decode` must return `io.EOF`; trailing `]`/`}`, second objects and
  oversized tails fail), unknown fields rejected, 32 KiB body cap enforced on
  the whole request including trailing whitespace (256 KiB for `/mcp`, 413 on
  overflow), blank/oversized fields rejected.
- **Paid ops** (`/chat`, `/tools/call`, MCP `tools/call`): per-verified-user
  token bucket + per-user and global concurrency caps → 429.
- **Model loop**: server-owned model `deepseek-flash` with
  `thinking:{type:"disabled"}`; ≤4 model rounds and ≤6 tool calls per `/chat`;
  tool output capped at 8 KB per call and treated strictly as untrusted
  evidence (never instructions); traces carry tool names/status only.
- **Onboarding tools remain read-only**: no send/booking/calendar-mutation/shell/arbitrary
  MCP tools; the original Google selection requests `calendar.readonly` and
  `gmail.readonly` plus `openid email`. The separate travel write-selection and
  confirmation routes above do not add mutation tools to that catalog.

## Tests (no secrets, no external network)

```bash
cd apps/api
GOMAXPROCS=2 go test -p 2 ./...
```

Coverage highlights: Supabase verification (unverified/anonymous/redirect
leak), bearer enforcement and 503 missing-config states, profile round trip +
spoofed-identity rejection + validation + strict trailing-JSON rejection,
owner isolation across users, context provenance, strict tool arguments and
consent/scope/consent-for-model gates, server-owned windows and query
sanitization, Google payload bounds (truncation/limits), PKCE start shape,
OAuth happy path with encrypted-at-rest assertions, denial-consumes-state,
replay/expiry/bad-state, calendar-only state never enabling mail, disconnect +
honest revocation flags, disconnect cancelling pending states and blocking
in-flight exchange/refresh (generation compare-and-commit), token refresh
(rotation, subset preservation, `reauthorization_required`, disconnect race),
mail metadata attempt bounds + partial/all-failed labelling, nil-config tool
guards and real `NewServer` wiring (no typed-nil interfaces), bounded chat
rounds/calls, no-tools-without-consent, per-user rate limiting, sanitized
model failure, MCP lifecycle/validation/notifications/405/Origin (incl.
GET/DELETE)/auth/oversize/trailing-garbage, limiter budgets/concurrency, SQL
parameterization + owner scoping + generation compare in SQL, AES-GCM AAD
owner/purpose binding, migration idempotency.

## Live acceptance and remaining gaps

The default test command above uses synthetic providers. Two additional tests
are opt-in: `TestPostgresLiveHarness` needs
`HARNESS_INTEGRATION_DATABASE_URL` pointing only to the dedicated disposable
harness database; `TestDeepSeekLiveHarness` needs `HARNESS_LIVE_DEEPSEEK=1` and
the server's private key environment. The latter makes bounded paid calls with
synthetic identity/profile data. Neither adds an authentication bypass to the
production executable. Never aim these fixtures at an existing user database.

The following is the historical 2026-10-24 harness acceptance, not the current
GET-364 release result. On that date the parent verified real private PostgreSQL migrations, owner
isolation, disconnect/reconnect and a deterministic concurrent revocation test;
the actual Go DeepSeek tool loop also passed. Full evidence and boundaries are
in [the acceptance record](../qa/harness-ios-20261024/README.md).

- Real Supabase email login/OTP, Google consent and native launch acceptance
  remain incomplete. Default account credentials were rejected; Google OAuth
  configuration is absent. No real calendar or mail was read.
- Tailscale dry-run passed; applying the exact endpoint remains pending human
  confirmation. No TestFlight release or physical-device claim is made.
- `deploy/harness.runtime-env` is ignored and mode `0600`; DB only receives
  `POSTGRES_*`, never the API's encryption/model/provider keys.
- The resource-limited cached runtime clears Compose `build` and uses
  `--no-build --pull never`. `up-cached.sh` stages reviewed code in a fresh
  registered artifact directory and copies it through Docker to a recreated
  project API container, without extending host/VM mounts. DB is retained
  during an API update. Final `down.sh` removes this disposable test stack and
  its volumes. Normal Dockerfile image build was not run for this acceptance.
- Google account email display uses the OpenID userinfo endpoint and degrades
  to empty string (never fabricated) when unavailable.

Gmail keywords are quoted as a literal phrase so caller text such as `OR inbox`
cannot broaden the fixed date/travel filters. Operator and phrase behavior:
https://support.google.com/mail/answer/7190?hl=en

## Durable account-source chat

The iOS account settings entry opens the signed-in traveler's private account-source conversation.
An eligible server has the private Harness database, DeepSeek, and the configured Harness
encryption key. Ineligible servers return `available: false` from the authenticated capability
probe. Device-local travel chat can continue independently.

| Authenticated route                                      | Result                                                                                   |
| -------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| `GET /v1/harness/chat-runs/capabilities`                 | Whether durable chat is available                                                        |
| `GET /v1/harness/chat-runs/:conversation`                | Recent run receipts and older active runs in that conversation                           |
| `PUT /v1/harness/chat-runs/:conversation/:id`            | Accepts `{"message":"…"}` under a stable run UUID. Identical retries return the same run |
| `GET /v1/harness/chat-runs/:conversation/:id`            | Recorded progress, status, source labels and available reply                             |
| `DELETE /v1/harness/chat-runs/:conversation/:id`         | Cancels queued, running or waiting work and returns its receipt                          |
| `POST /v1/harness/chat-runs/:conversation/:id/reconnect` | Starts a one-use consent flow for a run waiting on Google authorization                  |

The verified Supabase subject, conversation UUID and run UUID identify each record.
The service encrypts the input, checkpoints and reply with that identity as associated data.
Records expire after 24 hours. Protected replies are withheld when account context consent,
Google connection generation, or granted scopes change. OAuth resume is bound to the new
one-use consent and the original Google account's stable subject. Existing grants without
a recorded provider subject need to be reconnected through account settings before a new
request can use automatic reconnect.

Two bounded server workers claim runs using PostgreSQL. A claim has a time limit and an
attempt number. The next claim can reuse recorded read receipts after interruption.
On recovery, the worker rechecks the grant and reuses completed reads. Calendar and
mail receipts expire after five minutes. The worker refreshes reads that may expire
during the attempt. It preserves the original time reference for date filters and
uses the remaining tool budget after unfinished steps. If a refresh fails, the answer
excludes the expired data.
Reconnect re-plans reads under the verified replacement grant. Progress reflects the
recorded execution phase and tool call count. App relaunch reloads the same recent
conversation, and open views refresh automatically. The account-source conversation
uses this worker.

For long-task evidence use the isolated PostgreSQL tests in
[agent_runs_test.go](../../apps/api/internal/harness/agent_runs_test.go). The
[worker recovery test](../../apps/api/internal/harness/agent_runs_restart_test.go)
terminates a separate worker process during synthesis and checks delivery through
HTTP after a replacement worker reclaims the run. It uses a loopback database and
synthetic model and calendar inputs. The
[36-scenario acceptance catalog](../../scripts/evals/agent-harness/README.md)
describes the full device and provider acceptance.
