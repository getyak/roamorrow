# Roamorrow TestFlight release skill

## Outcome and scope

Package the existing publishing workflow as a discoverable first-party skill, install it on this workstation and the managed Mac mini, and commit/push the project changes for review. The current request creates and deploys tooling; it does not authorize a new Apple upload or re-enabling automatic main releases.

Canonical source: `.agents/skills/roamorrow-testflight-release`. The skill selects check/build/publish/status/finalize based on the current request, uses the existing launcher and project runbook, and records only observed release milestones. Per-machine installation copies are verified against the committed source; no credentials are part of the package.

## Implementation

1. Run an independent read-only baseline against the existing runbook. Preserve the observed capabilities and gaps.
2. Add exact Apple build status/reconciliation support to the existing launcher and Fastlane adapter, with app + bundle + version + build matching, no newest-build fallback, and no repeated transport on uncertainty.
3. Write the concise skill, project reference and Codex UI metadata. Validate structure and test realistic read-only scenarios with an independent agent.
4. Run the release-tool tests, source/secret checks and review. Commit only the scoped publishing files and skill; push the branch and open a PR without merging or triggering an Apple release.
5. Install the same skill and updated command on the Mac mini, verify local/remote content hashes and a read-only Apple status query, and update the Notion runbook with source links and actual verification limits.

## Verification boundaries

The previous Mac mini archive failed at dependency checkout with missing Git blobs, exit 74. Environment/signing preflight had passed; no archive/export/upload success may be inferred. Remove the owned incomplete cache from shared use without touching unrelated caches or active jobs. Native acceptance remains separate from skill/tool verification.

## Review focus

Publishing authorization must not be inferred from creating the skill or pushing its code. Status must match all identity fields and never turn an absent/mismatched build into a successful upload. Retry/finalize must preserve existing artifacts and tags. Shared credentials and unrelated untracked work must remain private and untouched.
