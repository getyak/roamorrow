# Project release interface

## Identity and source

- Repository: `getyak/roamorrow`.
- App Store Connect App ID: `6766460734`.
- Main bundle: `com.solocompass.app`; widget: `com.solocompass.app.widgets`.
- Canonical tool source: `scripts/ios/testflight.py`, `fastlane/Fastfile`, `fastlane/release_config.rb`.
- Maintained operations: [Notion release runbook](https://app.notion.com/p/40da444a6c008138bdc2cbc66afd9bca).
- Repository guide: `docs/development/testflight-publishing.md`.

## Managed Mac mini

Use the user's existing `mac-mini` SSH alias. The installed launcher is `~/.local/bin/roamorrow-testflight`; its checkout is `~/data/roamorrow-release`.

```bash
ssh mac-mini '~/.local/bin/roamorrow-testflight check'
ssh mac-mini '~/.local/bin/roamorrow-testflight build --ref origin/main'
```

For a current request to publish a reviewed candidate, invoke the same launcher with `publish --ref <agreed-commit>` and optionally `--version <unused-x.y.z>`. Get actual values from the request and live refs; examples are not release authorization.

Recover an existing receipt, using its actual absolute path:

```bash
ssh mac-mini '~/.local/bin/roamorrow-testflight status --receipt /absolute/path/to/release.json'
ssh mac-mini '~/.local/bin/roamorrow-testflight finalize --receipt /absolute/path/to/release.json'
```

`status` only reads Apple metadata and updates that local receipt. It never uploads, changes audiences or creates tags. An exact build changes `uploaded` only for a receipt with both `upload_attempted=true` and `archive_verified=true`. `finalize` requires confirmed upload and verifies existing tag ownership.

Private configuration is `~/.config/roamorrow/testflight/release.env` (mode 600); client-only build settings are in `app.env`. Installed signing uses an Apple key file, existing distribution keychain and app/widget App Store profiles. Read variable presence or profile metadata without printing values. Do not move credentials into the skill, repository or Notion.

The per-machine pending marker is `~/.local/state/roamorrow/pending-publication`. Registered output directories contain `release.json`, the signed archive and exported IPA. The receipt preserves application SHA, tool hashes, version/build, archive verification, upload attempt/result and exact Apple status history.

## GitHub Actions

Read `testflight.yml` from the requested ref and query the live workflow state. `gh workflow run testflight.yml --repo getyak/roamorrow --ref main -f lane=beta` dispatches an enabled workflow. `release` submits App Store review and is outside an ordinary beta request.

The workflow's version and tag creation belong to its CI implementation. Cloud credentials are already stored as repository Secrets; fetching their values is unnecessary. A historic successful run does not prove that a currently disabled workflow is runnable.

## Verification semantics

`archive_verified=true` proves the launcher's local archive checks. `uploaded=true` means transport accepted or an attempted archive was reconciled against its exact Apple build. Read `apple.found`, `apple.processing_state`, and `apple.internal_build_state` separately. Never use the newest build as fallback evidence.

The existing asynchronous changelog workflow uses a different build-number rule and has fallen back to the most recent valid build. Treat its success as insufficient proof of exact testing-note association. Verify notes against the same app/version/build before claiming them updated.

Refreshing this skill or its code is not an App Store action. Publish source changes on a review branch unless integration was requested; sync the managed Mac installation without checking out or resetting unrelated worktrees.
