# Footprints

The nearby map opens Footprints. Travelers can enable background recording and
favorite-photo import, review a day, name a stop, or pause recording. Location
delivery depends on iOS authorization and runtime. The journal preserves capture
gaps and displays estimated dwell times of at least ten minutes.

## Sign in and sync

Email verification uses the same screen for first-time and returning accounts.
The app returns to the previous screen as soon as the verified session is
saved. When eligible local history exists, the email form explains that the
history stays on the iPhone unless cloud sync is turned on. Sign-in binds an
eligible journal to the account locally. In Footprints settings, enabling cloud sync sends the
recorded locations and favorite-photo thumbnails to the private account. The
cloud icon opens the sync status. **Settings → Footprint Recording & Sync**
shows the recording permission, this iPhone’s counts and upload queue, and
the account’s cloud counts. Network recovery and app activation can resume
an interrupted upload.

**Settings → About** shows the installed version and build. Developer Mode
reveals Local Data tools. Clearing downloaded footprint copies resets the
cloud restore cursor. It keeps locally recorded entries, pending edits, other
accounts and the cloud history. The next cloud sync can restore the copies.

Cloud sync starts off whenever there is no saved preference for the account
on this iPhone. Previously saved choices carry forward. History already bound
to another account stays in that account's local partition. A guest journal whose earlier ownership cannot be
established remains local. The account-scoped journal retains pending entries
across restarts. Stable IDs and monotone versions make repeat uploads safe;
removed favorites use versions and tombstones. An authenticated device can
restore its account's cloud history using the history cursor.

## Connect Codex

On iPhone, open **Me → Settings → Sign in**, then go to **Settings → Connected
apps** and copy the Footprints MCP server address. Footprints settings also
opens this connection page. The address ends in `/mcp/footprints`.

In Codex, add the address as a remote Streamable HTTP MCP server. With the CLI:

```sh
codex mcp add roamorrow --url 'https://YOUR-API-ORIGIN/mcp/footprints'
```

If adding the server does not open a browser, run `codex mcp login roamorrow`.
The login opens a Roamorrow authorization page. Browser sign-in verifies a
Roamorrow account, and approval grants read-only access to visit summaries.
Use **Connected apps** to check the connection or revoke all MCP sessions for this account.
The day query only returns timestamps and any available city or district
metadata. It omits the journal label, coordinates, photos and raw tracks.
If the backend confirms some visits, the query reports partial coverage. If no
visits are available, it reports unknown coverage. A receipt timestamp alone
never establishes that the iPhone captured or uploaded a complete day.

The backend advertises OAuth authorization server and protected resource
metadata when `HARNESS_FOOTPRINT_OAUTH_ORIGIN` is configured. The release
publisher supplies the canonical HTTPS backend origin. A network route to that
origin is required on the iPhone and the Codex client.

Existing clients using a legacy bearer can continue to send it in
`Authorization`. A still-active legacy credential can be revoked separately
from the OAuth connections. Legacy `list_footprint_changes` follows uploads
using `next_cursor`, including favorite-photo tombstones. Call once without a
cursor to start at the current position, or use `"0"` for existing history.
Drain `has_more`, persist the new cursor, and upsert by record ID and version.

## Acceptance

The hosted Go job applies the real migrations to a disposable PostgreSQL
service. The integration test exercises account isolation, duplicate uploads,
yesterday queries, restoration and deletion markers using synthetic inputs.
For local execution set `FOOTPRINTS_TEST_DATABASE_URL` only to a dedicated test
database with the migrations applied.

For device acceptance, use the Roamorrow test account and a dedicated backend
database. Capture or prepare a labeled set of test visits on the iPhone before
sign-in and verify that sign-in returns to the journal without uploading.
Enable cloud sync in settings, then read the same day in a freshly connected
Codex session.
Verify a second query after a new upload, recovery after offline capture, and
loss of access after revocation. Verify that switching accounts cannot expose
or upload the original journal. Keep device evidence separate from local API,
simulator and TestFlight upload results.

Use the following scorecard for the requested 95-point experience target.
Award points only after an observed pass. A failure in account isolation,
deletion, revocation or device installation blocks release at any score.

| Points | Observe on the candidate build                                                                                                                                                                   |
| -----: | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
|     20 | Invalid and expired codes recover in place. A successful verification returns to the same date or map without a setup detour.                                                                    |
|     25 | Pre-login visits remain on the device until cloud sync is enabled, then appear in the correct account. The cloud icon and detail agree after an interrupted upload, relaunch and Wi-Fi recovery. |
|     25 | A fresh Codex client completes one authorization, reads the fixture, reads new data with the same grant, and loses access after revoke. Empty or partial data is labeled accurately.             |
|     15 | No stale records or location callbacks cross accounts. Limited photo visibility preserves hidden favorites.                                                                                      |
|     15 | Light and dark appearance, large text and VoiceOver retain readable text and accessible controls. Default success shows a cloud icon without pushing the journal down.                           |
