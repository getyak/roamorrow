# Local backend and TestFlight publishing

The owner selected local deployment on 2026-11-03 and made `getyak/roamorrow`
private. Main pushes no longer trigger hosted TestFlight uploads. CI still
validates changes; the old hosted publisher remains a manually invoked recovery
workflow. The normal publisher runs on this Mac, with Xcode 26+, the existing
Apple team and project-specific App Store Connect credentials.

The [Web runbook](local-web.md) owns the website listener and domain
migration. Native publishing uses the independently deployed Roamorrow API at
its reviewed HTTPS origin. Database backups and account migration belong to the
[backend migration runbook](singapore-migration.md).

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
  --backend-origin "$VERIFIED_ROAMORROW_ORIGIN" \
  --upload
```

The source must be clean and equal the current merged `origin/main`. The
publisher takes a per-project lock, checks host resources, and verifies that
the selected HTTPS backend runs the exact release revision with first-party
account and model access. It then creates a registered artifact. Native archive and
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

The exported executable must contain the verified Roamorrow origin, and its
signed configuration must select Roamorrow account authentication. The mobile
configuration contains the public endpoint and Amap SDK key. Provider credentials
stay on the API server. The recovery workflow uses the same archive checks and
supports TestFlight uploads for preprovisioned testers.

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
backend deployment, private backups and publisher configuration.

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
