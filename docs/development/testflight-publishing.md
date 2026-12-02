# TestFlight publishing

Use the [Roamorrow TestFlight release skill](../../.agents/skills/roamorrow-testflight-release/SKILL.md) for intent/channel selection and recovery. The operational runbook is maintained in [Roamorrow's Notion documentation library](https://app.notion.com/p/40da444a6c008138bdc2cbc66afd9bca). It covers GitHub Actions and the managed Mac mini, credential locations, version coordination, and acceptance evidence.

Install or refresh the skill from the repository root with `python3 scripts/ios/install_release_skill.py`. The installer copies the package into `~/.local/share/roamorrow/skills/` and links it from `~/.codex/skills/` and `~/.agents/skills/`; it refuses to replace unmanaged installations.

Use the [local publisher](../operations/local-publishing.md#publish) for normal
releases. It deploys the matching backend and refreshes the in-app update feed
after Apple makes the build available for internal testing.

The managed Mac mini also exposes these archive and recovery commands:

```bash
ssh mac-mini '~/.local/bin/roamorrow-testflight check'
ssh mac-mini '~/.local/bin/roamorrow-testflight build'
ssh mac-mini '~/.local/bin/roamorrow-testflight publish'
ssh mac-mini '~/.local/bin/roamorrow-testflight status --receipt /absolute/path/to/release.json'
```

`check` is the default. `build` creates and verifies a signed archive and IPA without uploading. `publish` uploads the verified IPA and registers its source with an annotated version tag. Upload does not establish Apple processing or tester availability. Only use `publish` when the current request authorizes a release.

After publishing through the recovery launcher or GitHub Actions, follow the
[exact-build feed sync](../operations/local-publishing.md#in-app-testflight-update-indicator)
on the backend host.

The launcher reads owner-private `~/.config/roamorrow/testflight/release.env` and uses the named Apple key file, existing signing keychain, and separate app/widget profiles. Runtime client settings come from `ROAMORROW_APP_ENV_FILE`; server credentials must never enter this file. Shared checkouts and other projects' keychains remain untouched.

Each build records its application commit, version, build number, release-tool hashes, IPA hash, and upload result in `release.json`. Application code runs in an isolated worktree, with output registered by `dev-storage-guard`. Archive generation and export run inside `dev-ios-session`, holding the machine-wide iOS lock for the complete archive phase. The early process check also fails busy when another Xcode task is active. Both the xcarchive and the exported IPA app/widget identities and signatures are verified; the IPA hash is rechecked immediately before transport. Do not run two publishing channels concurrently.

If upload succeeds but tag registration fails, resume registration without another Apple upload:

```bash
ssh mac-mini '~/.local/bin/roamorrow-testflight finalize --receipt /absolute/path/to/release.json'
```

`status` matches App ID, bundle ID, marketing version and build number, updates the receipt with the observed processing/internal state, and never substitutes a newer build. A matching Apple build only reconciles an attempted, verified archive; it does not turn an unattempted failed build into an upload. A pending upload blocks another `publish`. If transport failed, its result is uncertain: reconcile the exact app/version/build in App Store Connect before changing the pending record or retrying. `finalize` accepts only a record whose upload has been confirmed. It does not upload, change a released tag, or enable a GitHub workflow.

GitHub uses Fastlane's existing Match route. A managed Mac explicitly selects `ROAMORROW_SIGNING_MODE=installed`, with `APP_STORE_CONNECT_API_KEY_PATH`, `ROAMORROW_SIGNING_KEYCHAIN`, `ROAMORROW_SIGNING_CERT_SHA1`, and both profile names/paths. The installed route validates app, team, expiry, profile type, and certificate before building; the selected keychain never becomes the default login keychain.

Verification for release-tool changes:

```bash
ruby fastlane/tests/release_config_test.rb
python3 -m unittest discover -s scripts/ios -p 'test_*.py'
FASTLANE_SKIP_UPDATE_CHECK=1 bundle exec fastlane lanes
```
