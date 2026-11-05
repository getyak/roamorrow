# Travel research public beta backend

GET-364 uses a dedicated Mac-hosted API and private PostgreSQL database for
external TestFlight testers. Availability depends on this Mac, Colima and its
network staying online. This is a beta service; it is not a highly available
production deployment.

The public HTTPS origin uses a separate Tailscale Funnel listener on port 10000,
forwarding only to `127.0.0.1:4437`. Testers need no Tailscale membership. Existing
Serve handlers on other ports remain private and unchanged. No database, files,
test artifacts or model provider credentials are exposed by this listener.

## Configuration and deployment

Use a clean checkout of the reviewed revision. Store runtime values in an owned
mode-0600 file outside Git, for example
`~/.config/roamorrow/travel-backend/runtime.env`. Start from
`deploy/travel.runtime-env.example`; the validator accepts only the dedicated
database credentials, the existing project's Supabase public auth configuration
and bounded request limits. Paid model relay and Google provider secrets are
not enabled by this deployment.

```bash
export TRAVEL_RUNTIME_ENV="$HOME/.config/roamorrow/travel-backend/runtime.env"
export SOURCE_REVISION="$(git rev-parse HEAD)"
scripts/travel-backend/up.sh
```

The script builds an immutable Git archive, records the source revision in the
binary, starts the dedicated `roamorrow-travel-beta` project, saves a private
pre-migration PostgreSQL dump, applies migrations and checks readiness, revision,
public-source reading and unauthorized plan rejection. PostgreSQL has no host
port. API and database each have a 256 MiB memory limit and bounded logs.

If Docker Hub is unavailable, set `TRAVEL_GO_BIN` to an absolute, verified local
Go executable with the exact version in `go.mod`. The script cross-compiles the
same immutable archive with CGO disabled and packages it using the already cached
pinned Alpine image. It refuses a different Go version or a missing cached base;
it does not replace the toolchain or reconfigure the shared Docker service.

After local and authenticated account checks, enable only the owned public port:

```bash
tailscale funnel --bg --https=10000 http://127.0.0.1:4437
```

Save and compare `tailscale serve status --json` before and after. Never use
`serve reset` or change other listeners. If Funnel requires an administrator or
policy change, leave existing routes intact and record the blocked gate.

Set GitHub repository variable `SOLO_HARNESS_BASE_URL` to the verified origin
and repository secrets `SUPABASE_URL` / `SUPABASE_ANON_KEY` to the same existing
project's public configuration. The one-time local publisher setup checks the
backend from a hosted runner outside the tailnet; its revision must equal the
reviewed release commit. Normal deployment and TestFlight publishing now use
[the local publisher](local-publishing.md), which deploys and checks the exact
backend source before signing, then verifies configuration in the exported
executable. The hosted TestFlight workflow is a manual recovery path. Model
access still follows the existing account/BYO-key rules.

The canonical [iOS dependency lock](../../apps/ios/Package.resolved) fixes the
original 11 SDKs at the same versions. When upstream SDK downloads are slow,
prepare a project-owned cache with [the SDK helper](../../scripts/release/sdk_cache.py):

```bash
ROAMORROW_PIN_HASH="$(shasum -a 256 apps/ios/Package.resolved | awk '{print $1}')"
ROAMORROW_SDK_CACHE="$HOME/.local/share/roamorrow/sdk-cache/$ROAMORROW_PIN_HASH"
python3 scripts/release/sdk_cache.py --pins apps/ios/Package.resolved \
  --cache-root "$ROAMORROW_SDK_CACHE"
```

Preparation checks each official version tag against the pinned commit SHA and
checks Sentry ZIPs against the SHA-256 values in its pinned official manifest.
The normal local `publish.py` command optionally accepts
`--sdk-cache "$ROAMORROW_SDK_CACHE"`; the cache must match the committed pins.
Git mirror mappings apply only through that publisher process's environment and
its child commands. The helper does not change global Git configuration or
substitute another SDK version.

The complete App and test build succeeded locally. The subsequent full unit run
executed 2,179 tests with zero failures and 22 explicit skips; live-provider skips
remain separate from acceptance. This record has no TestFlight upload or Apple
processing evidence yet.

## Pause and recovery

Disable only this public listener with `tailscale funnel --https=10000 off`.
`scripts/travel-backend/pause.sh` stops only this API and database and retains
the volume and private backups. Never use `down -v` for this persistent project.

For rollback, pause this API, retain the current database dump, and deploy a
reviewed compatible revision from a clean checkout with `up.sh`. A binary
rollback cannot reverse database migrations. Restore a dump only into a new,
isolated database first; inspect it before any deliberate replacement. Preserve
the current volume until a verified recovery is complete.

After a host reboot, confirm Colima is running, resume the dedicated project
and read `/readyz` through the public origin. Docker restart policies apply only
after the container runtime is available. A public ready response proves neither
TestFlight installation nor calendar/provider behavior on a physical device.
