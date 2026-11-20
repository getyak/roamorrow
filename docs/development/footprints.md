# Footprints

The nearby map opens Footprints. A traveler can enable background recording and
favorite-photo import, review a calendar day, name a stop, and pause recording.
Estimated dwell time is rendered at ten minutes or longer. Location delivery
depends on iOS authorization and runtime conditions. Day views preserve capture
gaps and separate discontinuous routes.

Travelers can sign in or register with email directly from Footprints. After
verifying the email, they can enable cloud sync in Footprints settings. The
device stores pending entries in an account-scoped SQLite journal. It retries
failed uploads while the app is active, and **Sync now** runs an immediate
attempt. Use **Footprints in your account** to check cloud counts, the latest
successful upload and whether an Agent credential is active. Favorite
photo thumbnails and available location metadata use the same outbox. Removed
favorites are sent as versioned tombstones to prevent replay from restoring them.
The unsigned device profile is separate from signed-in history.

The existing Go runtime applies the footprint migration to its private Harness
database during startup. The app uses its configured Harness origin. Each
record is bound to the verified account on ingestion. The connection sheet
provides the HTTPS MCP endpoint and a durable read-only bearer credential.
Configure the Agent client to use Streamable HTTP and send the credential in
the `Authorization: Bearer <credential>` header. Use the client's secret
storage for the bearer value.
Creating a credential replaces the prior one. Owner actions can revoke access
or erase the server history through the authenticated API. Device sync settings
govern any later upload.

The remote endpoint implements Streamable HTTP MCP 2025-11-25 at
`/mcp/footprints`. The sync and grant endpoints use owner authentication under
`/v1/footprints`, including the owner-only `GET /v1/footprints/status`.
MCP queries support date windows and cursor pagination. Exact track points and
image previews require separate selections on the grant, and only appear in
the tool catalog when enabled. A cloud Agent also needs a network route to the deployed origin and
support for a custom authorization header.

`list_footprint_changes` lets a running Agent follow new uploads across reconnects
and service restarts. Call once without a cursor to start from the latest
position, or pass `"0"` to enumerate current history. Persist `next_cursor` with
the applied changes, upsert by record ID and version, and remove records marked
`deleted`. Drain `has_more` immediately. For periodic reads, call again with the
saved cursor. For near-live reads, repeat with `wait_seconds: 10`. The result
includes server receipt time. Several updates to the same record can coalesce to
its latest state. Access remains bound to the original account and scope. The
cloud stream follows uploads from iOS, including delayed offline uploads.

The Go integration test uses an isolated PostgreSQL database with the migration
applied and synthetic identities. Set `FOOTPRINTS_TEST_DATABASE_URL` only to that
test database. The iOS tests cover the dwell display threshold, GPS discontinuity
and photo invalidation. Physical-iPhone battery use, background delivery with
the screen locked, and hosted Agent compatibility need device acceptance.
