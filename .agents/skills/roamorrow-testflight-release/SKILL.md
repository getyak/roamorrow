---
name: roamorrow-testflight-release
description: Use when preparing, publishing, checking, or recovering a Roamorrow iOS TestFlight release on the managed Mac mini or GitHub Actions.
---

# Roamorrow TestFlight Release

Use the existing release launcher and preserve its receipt. This skill applies to Roamorrow, whose technical bundle identifiers retain the SoloCompass names. Load [project reference](references/project.md) for machine locations, commands, and the Notion runbook. Other products need their own release profile.

## Choose the requested operation

| Current request                                   | Operation                                 |
| ------------------------------------------------- | ----------------------------------------- |
| Explain requirements or check configuration       | `check`; read metadata only               |
| Produce an installable archive without publishing | `build`                                   |
| Publish a beta now                                | `publish`, after applicable verification  |
| Determine an upload/processing result             | `status --receipt`                        |
| Recover an accepted upload whose tag failed       | `status`, then `finalize --receipt`       |
| Create/update this skill or push its source       | Skill/code validation and Git update only |

A release request authorizes its upload; do not ask again merely because an upload is consequential. Creating the skill, installing it, pushing its code, or passing preflight does not authorize a beta upload. Audience expansion, external review, App Store submission, and restoring automatic main releases need their own scope.

## Prepare and execute

1. Resolve the requested channel and immutable source commit. Fetch branch/tag information, preserve unrelated changes, and select an unused semantic version. The launcher defaults to `origin/main`; use `--ref` for an agreed candidate. Confirm applicable project verification, not unrelated test suites.
2. Read the channel's live state. A disabled GitHub workflow cannot run. If no channel was specified, use the configured Mac mini when its checks pass. Enabling the existing cloud workflow also restores qualifying main-push releases; do not silently enable it to satisfy a one-off request.
3. Run `check`. Inspect the latest receipt and pending marker. Preflight establishes credentials/profile access, not successful archive/export. Respect shared build locks and resource limits; report the blocker when busy.
4. Run the requested operation. `build` verifies app/widget identifiers, version/build, signature and IPA before success. `publish` additionally uploads and registers the source tag. Do not run two channels for the same version concurrently.
5. Query `status` for the resulting receipt. Match **App ID + bundle ID + marketing version + build number**. `found=false` is uncertainty; a newer valid build is irrelevant. Only an exact observed build can reconcile an attempted, verified upload. Processing `VALID` and internal state `IN_BETA_TESTING` are separate observations; neither proves physical-device acceptance.
6. Update the existing project release record with the exact source/version, receipt location and observed milestones. Preserve missing or failed stages explicitly. Store credential names/locations only in Notion and source.

## Recover without duplicate uploads

A transport error may occur after Apple accepted the bytes. Keep the pending marker and original IPA/receipt. Use `status`; do not edit `uploaded=true`, remove the marker, or restart `publish` to bypass uncertainty. When the original attempted archive is confirmed uploaded, `finalize` safely resumes tag registration without another transport submission. An absent build, failed processing, or conflicting source tag needs diagnosis rather than a success claim.

Dependency checkout errors such as `unable to read sha1 file` precede signing. Preserve the log and repair only the proven affected clone/cache. A partial Git mirror is not proof of complete SwiftPM checkout objects. Do not purge shared caches or repeat a release blindly.

Report what actually completed: skill installed, source pushed, archive verified, upload accepted, Apple processed, or internal beta available. Include the relevant source/record link and the material remaining limit.
