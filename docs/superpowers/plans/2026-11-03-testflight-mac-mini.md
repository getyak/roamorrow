# Roamorrow TestFlight publishing from Mac mini

User request: retain a repeatable release workflow in the project's Notion area and configure the remote Mac mini to publish independently of GitHub runners.

## Decisions

Reuse Fastlane and the existing machine toolchain. Keep CI's match signing route, add an explicitly selected installed-profile route for managed Macs, and remove the hardcoded runner home. Store credential values outside source and Notion. Existing main/backend checkouts and other projects' keychains must remain intact. The task configures and verifies signed archives without uploading a new beta or enabling the disabled GitHub workflow.

## Tasks

1. Add focused Ruby tests and portable signing configuration: API key file, team/profile validation, selected keychain and version/build consistency. Add check and archive-only lanes, retain explicit beta upload.
2. Add a launcher that loads private per-machine configuration, creates an isolated release worktree and records the source/version/artifact. Default to checking; make uploading explicit. Validate signing and Apple app access.
3. Configure the Mac mini with its existing toolchain and account credentials, obtain app/widget profiles matching an installed distribution identity, and run the check plus a real signed archive/export. Do not change backend services or publish.
4. Save a project-scoped reusable Notion workflow in Roamorrow's documentation database, using its schema/template. Record configuration names, commands, evidence and remaining limits; no secret values.

## Verification

Focused tests cover profile identity/team/certificate/expiry, key file precedence, CI keychain portability, and propagation of one version/build to app and widget. Real Mac mini checks establish API access, signing identity, profiles and successful signed archive/export. Notion write must return a saved page URL without warnings.

## Review focus

Do not default a persistent machine's login keychain to a CI keychain. Never select another product's profile. Preserve dirty worktrees. Credentials remain private; uploads and cloud workflow enabling are explicit operations. A successful archive is separate from Apple processing or installability.
