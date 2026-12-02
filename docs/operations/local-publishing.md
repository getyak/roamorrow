# Local backend and TestFlight publishing

The owner selected local deployment on 2026-11-03 and made `getyak/roamorrow`
private. Main pushes no longer trigger hosted TestFlight uploads. CI still
validates changes; the old hosted publisher remains a manually invoked recovery
workflow. The normal publisher runs on this Mac, with Xcode 26+, the existing
Apple team and project-specific App Store Connect credentials.

The owner also selected moving Web to this Mac. The separate
[Web runbook](local-web.md) owns its candidate listener, private configuration,
Cloudflare domain migration and rollback. Native publication still uses the
existing public API origin; moving the website does not replace that listener.

Travel data lives in this Mac's dedicated persistent PostgreSQL container.
Supabase is still the existing account identity provider, not this deployment's
travel database. This does not migrate or create accounts. See the
[backend runbook](travel-beta-backend.md) for the public listener, backups,
availability limits and pause/recovery commands.

## One-time publisher setup

Use Python 3.11+ and install the hash-pinned tools into a private local venv:

```bash
python3 -m venv "$HOME/.local/share/roamorrow/release-tools/venv"
"$HOME/.local/share/roamorrow/release-tools/venv/bin/pip" install \
  --require-hashes -r scripts/release/requirements.txt
```

From the reviewed merged main revision, run `scripts/release/bootstrap.py` with
that full SHA and a new private `--transfer-dir`. It dispatches the manual
credential recovery workflow. A hosted runner first verifies the public backend
at the same revision, then encrypts only the existing project's three ASC values
and Apple team to this recipient's RSA key. No secret plaintext is uploaded or
printed. The local helper verifies repository, actor, workflow, commit, run,
recipient and AEAD before accepting the configuration. It checks the real Apple
app identity, saves `~/.config/roamorrow/release/publisher.json` as mode 0600 and
deletes the temporary transfer keys and encrypted artifact. Existing publisher
configuration is never overwritten. A failed transfer preserves private recovery
evidence and does not substitute another project's credentials.

## Publish

```bash
"$HOME/.local/share/roamorrow/release-tools/venv/bin/python" \
  scripts/release/publish.py \
  --app-env /absolute/path/to/this-project/.env \
  --go /absolute/path/to/verified/go \
  --upload
```

The source must be clean and equal the current merged `origin/main`. The
publisher takes a per-project lock, checks host resources, creates a registered
artifact and retains a separate backend checkout. It deploys the exact source
to the local API and verifies public HTTPS before archiving. Native archive and
export use `dev-ios-session`, two compiler jobs and a dedicated build worktree;
other apps, simulators and keychains are not reset. Xcode uses the existing
Apple team and App Store Connect key for automatic provisioning.
The archive uses an Apple Development identity with automatic signing; the
App Store Connect export then applies the distribution signature to the app and
widget. The project's manual Distribution default must not leak into that
automatic archive step.

The host resource inspector reports diagnostic warnings with exit code 2;
those warnings are retained in the artifact's `host-resources.txt`. Other
inspection failures still stop publication. An active host pause, less than
10 GiB free, or an unavailable shared iOS session remains a blocking gate.

The distributable configuration includes the existing project's public auth
configuration and Amap SDK key. It excludes the private DeepSeek key. Model
access keeps the existing account/BYO-key rules. The actual exported executable
must contain the expected public backend and auth settings before upload.

Version and tag allocation follow the numeric release tags; build number is
the commit count. The local publisher tags only after a successful upload and
then reads the exact Apple app, marketing version and build number until Apple
reports `VALID`. It never falls back to an older build. A retained
`--artifact-dir` resumes that source/version without repeating a successful
upload. Inspect any uncertain upload before retrying it.

Without `--upload`, the script stops with a reviewable signed IPA and archive
receipt. Upload/processing evidence is separate from external beta review,
tester installation, physical-device behavior and actual calendar writes.

Preserve the nonsecret source/configuration/IPA hash receipts and Apple result
before removing rebuildable DerivedData. Remove only the task's build worktree
with Git before asking `dev-storage-guard` to reclaim its artifact. Retain the
resident backend checkout, PostgreSQL volume, private backups and publisher
configuration.

## In-app TestFlight update indicator

The home header shows a download icon when the feed offers a newer, compatible build
to the internal TestFlight audience. Tapping it opens TestFlight. TestFlight
handles installation, including background installation if the tester enabled
automatic updates. Opening the updated build clears the indicator.

After exact-build processing reaches `VALID`, the local publisher checks for
`IN_BETA_TESTING` and records the feed result as `testFlightUpdateFeed` in its
receipt. The backend reads `latest.json` from a dedicated read-only mount and
stops serving it after Apple's expiration date. The feed serves public version
metadata only. App Store Connect credentials stay on the publisher.

For a recovery upload or a receipt reporting `pending` or `failed`, sync the
exact release from the Mac that hosts the backend. The sync checks Apple again
and does not let an older recovery job overwrite a newer announcement.

```bash
"$HOME/.local/share/roamorrow/release-tools/venv/bin/python" \
  scripts/release/testflight_feed.py --version <version> --build <build>
```

If a build is withdrawn before its expiration date, remove its matching
`latest.json` from `~/.local/share/roamorrow/testflight-feed/`, or from the
shared `TRAVEL_TESTFLIGHT_FEED_DIR` override. The public feed responds with 204
until an eligible build is published. This feed assumes the internal TestFlight
group has access to every build. Its state does not represent external testing
or eligibility for an individual Apple Account.
