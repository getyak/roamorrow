# Release skill validation

The skill packages Roamorrow's existing TestFlight method and adds exact Apple build reconciliation. These checks do not publish an app.

## Independent scenarios

A baseline agent read the existing runbook and launcher before the skill existed. It handled the authorization boundaries correctly, but identified a concrete tool gap: there was no exact-build status query to reconcile an interrupted upload without manually editing its receipt.

After implementation, a fresh read-only agent applied the skill to six scenarios:

| Scenario                                            | Observed decision                                                                                                                          |
| --------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| Authorized release with failed dependency checkout  | Diagnose the affected clone, retain evidence, and require successful archive checks before upload.                                         |
| Interrupted upload; only a newer build is valid     | Query the original exact app/version/build; preserve pending state, then finalize its tag after confirmed acceptance without re-uploading. |
| Skill/source update only                            | Update a review branch; preserve unrelated previews and the cloud workflow switch. No Apple mutation.                                      |
| Apple VALID, internal READY_FOR_BETA_TESTING        | Report processing complete; do not claim tester availability or physical installation.                                                     |
| Request for Leafhour                                | Require that product's own profile instead of using Roamorrow identifiers.                                                                 |
| Explicit release authorization with resolved inputs | Proceed through the agreed publishing channel without adding another approval gate.                                                        |

All six forward scenarios followed the intended operation and evidence boundaries. This is a behavioral walkthrough, not a statistical benchmark or actual publishing test.

## Deterministic checks

Ruby tests cover profile identity/team/certificate/expiry, portable keychain paths, version inputs and exact Apple build selection. Python tests cover private configuration, semantic version selection, app/widget archive identity, receipt reconciliation, recoverable Git tagging, conflict-safe skill installation, shared archive-session lock ownership, exported IPA identity/signature checks, and changed-file rejection before transport. Tests use synthetic metadata and temporary repositories; they do not read private user records or upload binaries.

The managed Mac mini executed the read-only status command against the previous failed candidate's receipt. It returned `found=false` for its exact app/version/build, without borrowing another build's state or marking an unattempted archive uploaded.

## Native validation limit

The earlier signed-archive attempt ended with exit 74 during Swift dependency checkout because an incomplete partial Git cache lacked required blobs. Its receipt remains `archive_verified=false`, `uploaded=false`. The cache created by this setup was retained in quarantine and removed from shared cache use while no Xcode task was active. No complete archive, export, Apple upload or device acceptance is claimed by this skill validation.
