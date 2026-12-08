# Roamorrow Singapore migration

Use the existing travel Harness database, the legacy account and application
database, and both native clients as the release acceptance boundaries. Preserve
account UUIDs because the Harness and device journals already use those IDs.

## Database restore and verification

Take a custom-format backup of the active travel database through its own
PostgreSQL client. Keep the encrypted private backup and its SHA-256 manifest.
Restore with PostgreSQL 18 into a dedicated Roamorrow database. For a rehearsal,
isolate the database from other networks and services, and keep its ports private.
Use `pg_restore --single-transaction --exit-on-error --no-owner --no-privileges`
to restore into an empty database, then check application readiness separately.

Compare the actual rows from the source archive to a fresh dump from the
destination. Run both pipelines with pipe failure enabled and keep the manifests
alongside the private restore evidence.

```bash
set -euo pipefail
pg_restore --data-only --file=- "$SOURCE_ARCHIVE" |
  python3 scripts/travel-backend/snapshot-manifest.py > "$EVIDENCE/source.json"
pg_dump --data-only "$DESTINATION_DATABASE" |
  python3 scripts/travel-backend/snapshot-manifest.py > "$EVIDENCE/destination.json"
cmp "$EVIDENCE/source.json" "$EVIDENCE/destination.json"
```

Export the legacy service separately. Verify application tables, Auth users
and provider identities, storage objects, and project-level provider
configuration independently. Preserve server-generated identity and account
ownership when adapting the schema. Keep encrypted credentials and signing
keys in the service's secret store and configure the destination application's
database access separately.

Reconcile storage by bucket, object path, byte count and content hash. When
attachments exist, open a pre-migration attachment with its owner account and
verify an unrelated account cannot read it. If an inventory is empty, record
the exact object count. Exercise a configured provider using existing encrypted
state before retiring its original key.

## Cutover acceptance

1. Verify the Singapore API, database and model through their normal endpoints
   using the test account. Freeze all old writers and verify they have drained
   before taking the final snapshot. Repeat the restore comparison against
   this snapshot. Move both client origins to the same writable database. Use
   the legacy origin as a proxy to the same primary or keep it read-only.
2. Sign in or restore the account on the Mac and iPhone. Verify conversation
   history, a new exchange, footprint synchronization, and «我今天去了哪里？»
   on both native builds. Check the original Apple identity and verified email
   identity retain their respective UUIDs. Keep a supported migration route
   for older native builds whose service origin was bundled at release time.
3. Connect a test AgentRoom agent to `/mcp/footprints` and verify discovery,
   a day query, revocation, and denial to an unrelated account. Grant route
   geometry or stop names separately through the existing consent flow.
4. Read back the production and native build revisions and retain the final
   backup. Before accepting Singapore writes, rollback can re-enable writes on
   the old primary. Once Singapore has accepted writes, fix forward or freeze
   Singapore writers and reconcile those writes to a verified rollback target
   before moving either origin back.

## First-party account rehearsal

Set `HARNESS_FIRST_PARTY_AUTH=true` for the candidate API and configure the
verified native Apple audience with `HARNESS_APPLE_CLIENT_ID`. This mode uses
Roamorrow's PostgreSQL account and session tables. Remove the hosted auth URL
and key from this candidate. Configure the server's model key separately so
signed clients can use the Companion Harness without a bundled provider key.

For a first-party API behind an HTTPS reverse proxy, set `HARNESS_AUTH_PROXY_IP`
to the exact peer IP seen by the API. Restrict API network access to that
ingress and configure it to replace any incoming `X-Forwarded-For` with one
verified client IP. Rehearse sign-in from distinct client addresses before
opening enrollment. The API ignores forwarded addresses from every other peer
and retains the process-wide sign-in concurrency limit.

After applying migrations, import a fresh, verified legacy export directly
from its decrypting stream. The destination should be the isolated Harness
database for the first rehearsal. The importer checks the existing verified
email and Apple subject of each user, retains the original UUID, and refuses a
conflicting re-import. Keep the password hashes inside the authenticated
transfer and private database.

```bash
set -euo pipefail
gpg --decrypt "$LEGACY_ACCOUNT_ARCHIVE" |
  python3 scripts/travel-backend/import-first-party-accounts.py |
  psql -Xq --single-transaction --set=ON_ERROR_STOP=1 'service=roamorrow-rehearsal'
```

The first-party compatibility surface supports the imported accounts' password
login, native Sign in with Apple, session refresh and sign-out. Apple's signed
subject is matched against the imported subject. Sharing a verified email is
insufficient to link a new Apple identity. The footprint MCP consent page
accepts the first-party password. The standalone A2A service can use the same
account database and its own travel-chat grant.

Build native acceptance candidates with the same HTTPS Harness origin and a
signed `RoamorrowFirstPartyAuth` bundle setting. A production TestFlight build
can use the local publisher's `--backend-origin` flag after the external
Singapore backend reports the exact merged revision and first-party auth and
model readiness. A user with an old session must be able to reauthenticate in
Account settings and keep the existing journal partition.

Run the migration with the designated email account first. Test real Apple
sign-in with the existing Apple account and compare its UUID to the original.
Confirm the Apple authorization revocation and account deletion flow before a
production release. The current Apple identity-token validation can run using
Apple's public keys. A real Apple token exchange and automated revocation
require the app's Apple sign-in configuration and signing credential.

## Account library synchronization

First-party clients can synchronize favorites, completions, and itineraries
through `/v1/library/sync` after sign-in. The server derives the owner from
the account session. A write carries a stable `mutation_id`, `kind`,
`modified_at`, and typed `record`. A remove-favorite mutation sends an
explicit JSON `null` for `favorited_at`. A deleted itinerary retains its
identifier as a tombstone.

Persist mutation IDs and timestamps in the device's outbox before sending
and reuse them on retry. Acknowledgements contain the canonical version,
including when a concurrent or previously downloaded change supersedes the
local edit. Apply that version before removing the outbox item. Keep the pull
cursor separately and advance it only after applying the pull response.

Before enabling the transport in either app, keep an account-scoped cursor
and do not assign unowned device records to whichever account happens to
sign in. Read existing outbox owners when importing known records. Include
the library tables in first-party account deletion verification. Test two
simultaneous devices through a lost acknowledgement, account switch,
favorite removal, and a resumed itinerary edit.
