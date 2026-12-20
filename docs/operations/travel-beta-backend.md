# Hosted Roamorrow API and Companion Worker

This runbook covers the first-party account server. For a personal Mac, start
with [Roamorrow Host](../../apps/mac-host/README.md). The
[deployment and API key guide](companion-deployment.md) maps each feature to
its provider, including what leaves the device.

## Active managed service on the Mac mini

As of 2026-12-21 the Mac mini hosts the official Mac and iPhone account service.
The existing Compose project is named `roamorrow-candidate` in Docker context
`colima`. Its production volume is `roamorrow-candidate_travel_pgdata`. The
managed Funnel forwards HTTPS port 8443 to `127.0.0.1:4447`. The generic
Compose examples below use different defaults. Never run them against this
host without its site overrides. Keep the private Host separate.

The API runs `managed-729a8b49212d` with companion check migrations 0026 and 0027. The Worker remains on `managed-27375c9b7f74`. Each tested source snapshot
lives under `~/.local/share/roamorrow/candidate/<revision>`. From the API
directory, `python3 roll.py check` compares the effective Compose environment
with the running services. `rollback.py check` validates the previous API
configuration, which predates scheduled checks and push delivery.
Before replacing either image, compare the running project, volume, listener,
environment and migrations. Preserve the original keys and take a restricted
backup. Check active work and replace only changed services, Worker first if
both changed. Verify the
public revision, verified test-account login and a synthetic model reply.
Never run `compose down -v` on this project.

The site overlay sets `restart: always` on the database, Worker and API.
[The launchd check](../../scripts/travel-backend/managed_watch.py) runs at
login and every 60 seconds as `com.roamorrow.managed-watch`. It can start the
existing default Colima profile and stopped containers. Three consecutive
failures can trigger an API or Worker restart with ten minutes between
restarts of the same service. The check leaves a running database alone.
It records HTTPS failure separately. It never rewrites tunnel settings or
creates a database. Healthy probes do not verify model-provider availability.

On the Mac mini, inspect the latest state and recent transitions with

```sh
watch_dir="$HOME/.local/share/roamorrow/managed-watch"
cat "$watch_dir/status.json"
tail "$watch_dir/changes.jsonl"
launchctl print "gui/$(id -u)/com.roamorrow.managed-watch"
docker --context colima ps --filter label=com.docker.compose.project=roamorrow-candidate
```

Keep the service running between tasks. For planned maintenance, create
`$watch_dir/paused` before stopping containers and wait for the current
check to finish. Remove that marker when maintenance ends, run
`launchctl kickstart "gui/$(id -u)/com.roamorrow.managed-watch"`, and verify
the fresh timestamp and all four health fields. The marker only pauses the
host check. Docker still applies its own restart policy.

For a missing address in a native build, verify the signed app contains the
approved `SOLO_HARNESS_BASE_URL` and the bundle is the intended installation.
An empty development configuration cannot sign in to a managed account.
Do not reset the user's password or redirect a private session.

### Companion push alerts

The managed API reads `companion-apns.env` through the API service's
`env_file` in the host's private Compose override. Preserve this entry when
updating images. Keep the file owner-only and out of source control. Avoid
printing rendered Compose configuration, device tokens or private keys.

Use topic-specific APNs keys for the signed app bundle. The production
key ID and base64-encoded .p8 file use the default pair in
[`travel.runtime-env.example`](../../deploy/travel.runtime-env.example).
Development builds use the separate sandbox pair. The two services share
signing credentials, but Daily Brief and Check-ins have independent consent.

To test delivery, enable remote alerts in Check-ins on a verified test account.
Schedule a one-time check with notifications allowed and local reminders off.
Background the app and lock the device before the due time. Check the outcome,
push state and device environment. An `accepted` state confirms APNs accepted
the request. Confirm the actual notification on the device separately, then
open it and verify the matching conversation. Remove the test schedule.
Repeat with a production-signed installation to verify production delivery.

### Updating the separate Mac installation

Keep the signed Mac Catalyst Debug installation at
`~/Applications/Roamorrow 官方.app` on bundle ID `com.solocompass.app.managed`.
Its keychain service is scoped by that ID in Debug. Use an isolated source
snapshot with the existing managed HTTPS origin, set the app identifier and
display name in that snapshot, and regenerate the Xcode project. Use Apple
Development signing with the team's provisioning profile and the
[managed entitlements](../../scripts/macos/ManagedMac.entitlements) as
`CODE_SIGN_ENTITLEMENTS`. This email-login variant omits native Apple sign-in.
Keep the normal app and private session intact. Do not give an unsigned
preview the same name as this installation.

Verify the embedded profile, sandbox, matching keychain access group, bundled
origin and version before replacement. After launch, check the intended
email and **Account connected** in Me and confirm a fresh process can fetch
the profile without another password. An API login alone misses keychain
write failures.

## Choose the deployment

The hosted stack uses [Compose](../../deploy/compose.travel.yml) for PostgreSQL,
the migration job and Go API, plus the [Worker overlay](../../deploy/compose.travel-agent.yml)
for DSH Companion. Only the API listens on the host, at `127.0.0.1:4437` by
default. The public HTTPS proxy is configured separately. Confirm the actual
Compose project name, data volume, HTTPS origin and active revision with the
operator before updating a running service. Changing the project name can
select an empty database.

The original GET-364 listener on port 10000 was retired. Do not recreate it or
put that origin into a new client. The old `scripts/travel-backend/up.sh`
launches only the base Compose file. It cannot bring up the full Companion
stack. The [local publisher](local-publishing.md) checks an already deployed
backend against the release revision. It does not deploy the Worker.

## Prepare credentials

Keep files outside Git, owned by the deployment user, mode `0600`. From the
repository root, create missing files only.

```sh
export TRAVEL_RUNTIME_ENV="$HOME/.config/roamorrow/travel-backend/runtime.env"
export TRAVEL_AGENT_WORKER_ENV="$HOME/.config/roamorrow/travel-backend/worker.env"
mkdir -p "$(dirname "$TRAVEL_RUNTIME_ENV")"
if [ ! -e "$TRAVEL_RUNTIME_ENV" ]; then
  install -m 600 deploy/travel.runtime-env.example "$TRAVEL_RUNTIME_ENV"
fi
if [ ! -e "$TRAVEL_AGENT_WORKER_ENV" ]; then
  install -m 600 deploy/travel-agent.runtime-env.example "$TRAVEL_AGENT_WORKER_ENV"
fi
```

Replace placeholders in a private editor. Use literal unquoted `NAME=value`
lines. The [API validator](../../scripts/travel-backend/config.py) rejects
duplicates, interpolation, quotes, inline comments and unknown fields.

| File or injection point                                             | Required for the example below                                                                                                                                                                                                                                                                                                                 |
| ------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [API environment](../../deploy/travel.runtime-env.example)          | Set `HARNESS_FIRST_PARTY_AUTH=true`. Keep Supabase auth fields out. Set `POSTGRES_USER`, `POSTGRES_DB`, `POSTGRES_PASSWORD` and the matching `HARNESS_DATABASE_URL`. Use a generated URL-safe password of 32–128 characters on a **new** database. Preserve existing values on upgrades.                                                       |
| Go API model connection                                             | Set `HARNESS_MODEL_PROVIDER=openai_agents`, `HARNESS_COMPANION_RUNTIME=dsh_openai`, `HARNESS_DAILY_BRIEF_WORKER_URL=http://agent-worker:4368` and `HARNESS_DAILY_BRIEF_WORKER_TOKEN`. A fresh random 32-byte value encoded as hex works for the peer token.                                                                                    |
| [Worker environment](../../deploy/travel-agent.runtime-env.example) | Match the peer value in `ROAMORROW_BRIEF_PEER_TOKEN`. Set `ROAMORROW_BRIEF_PROVIDER=openai` and `OPENAI_API_KEY`. For a custom model, set the base URL and model ID together. See [provider choices](../../apps/agent-worker/README.md) for native DeepSeek.                                                                                   |
| Go API encryption                                                   | Provision independent, stable, standard Base64 encodings of 32 random bytes for `HARNESS_TOKEN_KEY` (encrypted conversations and checkpoints) and `HARNESS_PERSONAL_SYNC_KEY` (personal sync). Put the sync key in the API file. Pass the token key to the API separately as shown below. Keep recovery copies separate from database backups. |
| Go API tools                                                        | For nearby queries add `HARNESS_DAILY_BRIEF_OVERPASS_URL` to the API file even if scheduled briefs are disabled. Add only the [optional providers](companion-deployment.md) you intend to use. Check account restrictions for Routes and Doubao.                                                                                               |

The validator does not accept `HARNESS_TOKEN_KEY` in `TRAVEL_RUNTIME_ENV`.
For this Compose example, save the following override as
`$HOME/.config/roamorrow/travel-backend/companion.yaml` and have the
deployment secret manager supply `HARNESS_TOKEN_KEY` to the Compose process.
The file contains a reference only. With no key, Compose stops before startup.
Use the **original** encryption keys when restoring or upgrading an instance.

```yaml
services:
  api:
    environment:
      HARNESS_TOKEN_KEY: "${HARNESS_TOKEN_KEY:?Supply the existing Companion encryption key}"
```

A fresh database also needs an approved, provisioned first-party account for
sign-in testing. The [existing-account import tool](../../scripts/travel-backend/import-first-party-accounts.py)
is for a reviewed migration. Account creation, social login and provider linking are
separate from migrations. See the [account architecture](../architecture/ADR-single-backend.md).
The first-party API rejects simultaneous Supabase account configuration.
The [Web service](local-web.md) has its own environment.

## Validate before deploying

Use a clean checkout at the reviewed revision. Set `TRAVEL_PROJECT` to the
verified project name, and keep the correct Docker context selected. Preserve
any existing site-specific overrides, paths and image tags. The following
example assumes the API and Worker use the same revision and the OpenAI target.

```sh
export SOURCE_REVISION="$(git rev-parse HEAD)"
export TRAVEL_AGENT_WORKER_REVISION="$SOURCE_REVISION"
export TRAVEL_AGENT_WORKER_TARGET=openai
export TRAVEL_TESTFLIGHT_FEED_DIR="${TRAVEL_TESTFLIGHT_FEED_DIR:-$HOME/.local/share/roamorrow/testflight-feed}"
mkdir -p "$TRAVEL_TESTFLIGHT_FEED_DIR"
roamorrow_travel_compose() {
  docker compose -p "${TRAVEL_PROJECT:?Set the verified Compose project name}" \
    --env-file "$TRAVEL_RUNTIME_ENV" \
    -f deploy/compose.travel.yml -f deploy/compose.travel-agent.yml \
    -f "$HOME/.config/roamorrow/travel-backend/companion.yaml" "$@"
}
python3 scripts/travel-backend/config.py "$TRAVEL_RUNTIME_ENV" &&
  roamorrow_travel_compose config --quiet
```

[Quiet validation](https://docs.docker.com/reference/cli/docker/compose/config/)
checks the merged configuration without printing credentials. It cannot verify
that the peer tokens match, the model accepts tools, or a provider is reachable.
Do not paste expanded Compose output or container environments into tickets.

## Deploy and verify

For a new, isolated project, the following commands build and start the
services. For an existing instance, first verify a restorable database backup,
preserve the matching keys and image revisions, and drain active work before
migrating. Keep a single scheduler for each database. Do not run these
commands against a live instance before reviewing schema compatibility.

```sh
roamorrow_travel_compose build api agent-worker &&
  roamorrow_travel_compose up -d --wait db &&
  roamorrow_travel_compose run --rm --no-deps migrate &&
  roamorrow_travel_compose up -d --no-deps agent-worker &&
  roamorrow_travel_compose up -d --no-deps --wait api
```

The API applies pending migrations on startup too. The Worker has no host
port. Verify readiness locally, then repeat the checks through the intended
HTTPS origin. The release probe additionally fetches a public travel page
and checks that an unauthenticated plan request is rejected.

```sh
curl -fsS http://127.0.0.1:4437/readyz
curl -fsS http://127.0.0.1:4437/auth/v1/settings
python3 scripts/travel-backend/probe.py --loopback --first-party-auth \
  --origin http://127.0.0.1:4437 --revision "$SOURCE_REVISION"
```

Expect the selected revision, `account_provider=roamorrow` and
`private_server=false`. Sign in with a test account, check the
[Companion and provider probes](companion-deployment.md#部署后怎么验证),
and exercise each enabled tool. Record failures separately from untested
providers. Only expose the reviewed API origin. Keep PostgreSQL and the
Worker private.

## Recovery

If a rollout fails, stop new traffic to the affected deployment. Preserve
the current database, image tags and configuration. Restore the previous
API and Worker together only if the database is compatible. A binary rollback
cannot undo migrations. Test any database restoration in isolation before
switching traffic. Never remove the persistent volume to fix an auth or
decryption error. After a reboot, check the container engine, API revision,
Worker response and task processing before resuming traffic.

## Optional native SDK cache

For slow SDK downloads, [prepare a verified cache](../../scripts/release/sdk_cache.py)
from the [native lockfile](../../apps/ios/Package.resolved). This is only
needed for native publishing.

```bash
ROAMORROW_PIN_HASH="$(shasum -a 256 apps/ios/Package.resolved | awk '{print $1}')"
ROAMORROW_SDK_CACHE="$HOME/.local/share/roamorrow/sdk-cache/$ROAMORROW_PIN_HASH"
python3 scripts/release/sdk_cache.py --pins apps/ios/Package.resolved \
  --cache-root "$ROAMORROW_SDK_CACHE"
```

The helper checks pinned revisions and Sentry binary checksums. Pass
`--sdk-cache "$ROAMORROW_SDK_CACHE"` to the local publisher to use those
mirrors for the archive process without changing global Git settings.
