# Local Web deployment

The owner selected moving Web to this Mac on 2026-11-03. This is the deployment
procedure; it is **not evidence that the domain has moved**. Keep the current
Vercel site available until the exact local release passes public checks.

```text
https://roamorrow.com
  -> dedicated Cloudflare named tunnel
  -> 127.0.0.1:14300 -> bounded Next.js container

candidate checks -> 127.0.0.1:14301
iOS research API -> existing Tailscale Funnel :10000 -> 127.0.0.1:4437
```

The tunnel must route only `roamorrow.com` to the Web listener, then return 404
for other hosts. Do not replace a shared tunnel or the native Funnel handler.
No new database is created. Existing Web Supabase identity/data and Nomads
rewrites remain in use; this does not migrate accounts or historical records.

## Configuration and build

Use Python 3.12+, Docker, Git and the shared `dev-storage-guard`. The script
refuses builds and cutovers while `~/.agent-pause` exists or available disk is
below 41GiB. Do not clear another service's pause marker to publish.

1. Recover this project's existing Web production configuration from its
   authorized Vercel team or project secret store. Store it as
   `~/.config/roamorrow/web/runtime.env`, owned by this user, mode0600. The
   [example](../../deploy/web.runtime-env.example) lists accepted keys. Both
   Supabase URL and anon key must match the existing travel backend's private
   identity configuration. Preserve the real public Mapbox token and existing
   Nomads proxy secret; placeholders cannot pass release validation.
2. Merge the reviewed change after applicable CI gates. In a clean checkout of
   current `origin/main`, run:

   ```bash
   bash deploy/deploy.sh build \
     --runtime-env "$HOME/.config/roamorrow/web/runtime.env"
   ```

The builder uses a tracked-files-only Git archive and the same digest-pinned
Linux Node image as the runtime. Install uses the integrity-pinned pnpm version
in `package.json` and the frozen lockfile. No Darwin dependencies, ignored files
or root `.env` are copied. Only an explicit public-variable allowlist reaches
the builder. Server credentials stay in private mode0600 runtime snapshots;
private model keys and arbitrary Node/process options are rejected.

The build has two CPUs, 3GiB memory with no extra swap, a 2GiB Node heap and a
PID limit. Source, dependencies and output use a registered host artifact,
avoiding an unbounded dependency layer in the shared Docker VM. Runtime has
one CPU, 640MiB with no extra swap, 128 PIDs, no capabilities and bounded logs.
After image creation, the registered build artifact is reclaimed. Images and
private release receipts remain under the deployment state; no global prune is
performed. Build output is in the release's private `build.log`.

## Candidate, cutover and recovery

The build prints a release identifier containing source SHA, public-config hash
and timestamp. Promote that identifier:

```bash
bash deploy/deploy.sh activate FULL_RELEASE_IDENTIFIER
```

The script first proves the immutable image ID, compiled source/configuration
and retained runtime snapshot. It starts a candidate on loopback14301 and reads
the homepage, `/app`, an actual generated JavaScript asset, the brand SVG,
the invalid-query API contract and `/nomads/`. These probes make no model calls,
calendar changes, account writes or refresh-queue writes. They prove serving and
routing, not real-account database continuity or browser interaction.

Only a passing candidate can replace the stable loopback14300 container. The
script keeps a cutover journal and previous image/configuration. Local readiness
or probe failure restores the previous release. A hard interruption leaves the
journal; the next cutover refuses until recovery:

```bash
bash deploy/deploy.sh recover
bash deploy/deploy.sh rollback
```

`recover` restores the journal's previous release. `rollback` promotes the last
accepted local release. Neither substitutes current credentials for an old
runtime snapshot. Candidate intent is saved before container creation; recovery
also reconciles interruptions before a container ID or stable-cutover journal
was saved. It requires the unique operation label, release, image and captured
ID when available. These commands share the project lock and only stop the
exact verified container IDs. They never touch the travel
API/DB, shared images, volumes or other projects. A conflicting container or
unreconciled state fails closed. On the first migration, Vercel remains the DNS
rollback target until public acceptance; there is no earlier local release.

## Domain migration

Use this project's existing authorized Cloudflare credentials. The checked-in
[tunnel template](../../deploy/cloudflared.web.yml.example) is a proposal until
the real tunnel identity is verified. A locally managed named tunnel requires
its mode0600 credentials JSON; DNS management separately requires the account's
authorized certificate or scoped API access. A tunnel token alone does not
grant DNS management. Preserve all unrelated DNS records, including mail.

Before changing the apex record, save its exact current records privately, start
and validate the dedicated connector, and test the local Web candidate/stable
release. Install a project-specific launchd agent for this connector, with the
absolute `cloudflared` and config paths, `RunAtLoad`, `KeepAlive` and private log
paths. Do not put a tunnel token in argv or overwrite a shared agent. A Mac
restart, sleep, Docker outage or connector outage affects availability.

After routing the apex to the verified tunnel, check authoritative DNS, HTTPS
and the exact application source/configuration:

```bash
bash deploy/deploy.sh verify-public
```

This saves `public.json` only after the exact public origin passes. Perform the
same HTTP probe from a network outside the Mac/Tailnet and run the affected
browser journeys before reporting migration complete. `public.json` from this
host is distinct from external reachability. Preserve the old DNS records and
Vercel deployment for domain rollback. Do not remove Vercel aliases or disable
its project while DNS/HTTPS, Nomads proxying, real data or browser checks remain
unverified.

The local runtime sets `ROAMORROW_WEB_INGRESS=cloudflare-tunnel`. Both Nomads
HMAC attribution and traffic fingerprints then use only `CF-Connecting-IP`.
They ignore client-supplied XFF/Vercel headers and decline attribution if the
trusted header is absent or invalid. The existing Vercel deployment keeps its
original platform-header mode. This depends on preserving the loopback-only
listener and dedicated Cloudflare ingress; do not expose Next directly.

Vercel's Secret values cannot be read back even after dashboard login. Recover
their original project-scoped copies from the source secret store/provider;
do not add an endpoint or deploy code that exports them. Existing readable
public configuration can be retained separately. See
[Vercel's Config/Secret contract](https://vercel.com/changelog/environment-variables-now-use-config-and-secret-types).

The revision and public configuration in `/api/health` are compiled constants,
not runtime claims. Changing a public token requires a new build; a runtime env
edit cannot update the browser bundle. This follows the
[Next.js 15 self-hosting contract](https://nextjs.org/docs/15/app/guides/self-hosting).
Named tunnel ingress and credentials follow
[Cloudflare's configuration contract](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/do-more-with-tunnels/local-management/configuration-file/).

## Acceptance gates

1. Configuration/transaction/probe host regressions and current-source CI pass.
2. Merged main builds inside bounded Linux; candidate and stable probes pass.
3. Project tunnel, DNS and HTTPS point to the exact compiled source/config.
4. External network, browser journeys and existing real-account/data readback
   pass. Report any remaining provider/account limitations separately.
5. Record release ID, image ID, source/config hashes, old DNS values, CI and
   acceptance receipts in GET-364. Preserve the previous image/runtime snapshot
   before reclaiming any rebuildable artifacts.
