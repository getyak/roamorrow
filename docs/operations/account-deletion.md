# Account deletion requests

Account Settings → Delete account submits an authenticated request for a
verified Roamorrow email account. The API uses the verified identity and saves
one request per owner. Retries preserve the initial submission time. The app
shows receipt only after the queue write succeeds.

Before releasing this flow, assign an operator to check the private
`harness.account_deletion_requests` queue daily. The user-facing target is
14 days from `requested_at`. Use a disposable account to exercise the whole
flow before submission.

1. Open the pending request and verify the auth subject in the same Supabase
   project used by the app. Use the subject ID throughout. Use the verified
   address for the completion notice.
2. Revoke connected services, including both Footprints connection types and
   any Google authorization. If Apple sign-in applies to that identity,
   complete Apple's token revocation. Remove Supabase Storage objects
   belonging to the account through the Storage API before deleting the auth
   user. Remove authored data that would otherwise be detached from the
   account, unless retention is required.
3. Hard-delete the authentication account and verify that its old session
   cannot be refreshed. A later signup with the same email must get a new
   identity with no access to the previous account's data. Purge the matching account records in
   the separate Harness database. In one transaction, delete owner rows in
   `footprint_oauth_attempts`, `footprint_oauth_sessions`,
   `footprint_grants`, `footprints`, `travel_workspaces`,
   `oauth_states`, `google_tokens`, `profiles` and `user_generations`.
   Set the transaction-local `app.travel_owner` to the verified subject before
   deleting the travel workspace, which has row-level access rules.
   Refresh-history rows cascade from deleted OAuth sessions. Check the
   deployed schema for additional owner-scoped tables before completing.
4. Confirm there are no remaining synced footprints and that old connected
   clients cannot read them. Confirm associated data cleanup across the
   configured stores. Notify the user after deletion and then remove the
   processed queue row, including its copy of the email address. Keep failed
   requests in the queue for retry and notify the user of any material delay.

The app submits a request. Operational completion and confirmation depend on
this procedure. The legacy Supabase device account and its Apple linking option are gated
by `FF_BACKEND_SYNC`, which is off in the checked-in defaults. Confirm the
submitted build uses that setting. Enabling it requires its own deletion
flow for device accounts and Apple revocation before submission.
