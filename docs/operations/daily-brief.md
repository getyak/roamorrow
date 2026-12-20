# Roamorrow Daily Brief

The brief uses the resident Go API and its dedicated PostgreSQL store. The client creates or edits a schedule from a confirmation panel in Companion. The backend can generate the brief with the app closed using the synced inputs the owner selected. A notification opens the saved report.

## Enable on a reviewed deployment

The [hosted template](../../deploy/travel.runtime-env.example) defaults `HARNESS_DAILY_BRIEF_ENABLED` to false. The [Mac Host](../../apps/mac-host/compose.yaml) enables generation by default. The café provider and push credentials are separate. Companion place search uses the same Overpass URL even with the scheduler disabled. See the [provider guide](companion-deployment.md). The authenticated endpoint `GET /v1/agent/daily-brief/capabilities` exposes the configured providers and push capability without secrets. The old harness capability reply keeps its own model configuration.

| Optional dependency | Configuration                                                                                                                                                                                                                                                                                                                                                                                                        |
| ------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Public café source  | Set `HARNESS_DAILY_BRIEF_OVERPASS_URL` to a reviewed HTTPS Overpass interpreter. The service queries only the explicitly selected destination and includes OpenStreetMap attribution. A missing endpoint, ambiguous region, or failed lookup produces an honest partial report.                                                                                                                                      |
| Agent café ranking  | Start the [private Node worker](../../apps/agent-worker/README.md). Set `HARNESS_DAILY_BRIEF_WORKER_URL` and `HARNESS_DAILY_BRIEF_WORKER_TOKEN` on Go, with the matching peer token on the worker. Set `ROAMORROW_BRIEF_PROVIDER=openai` to use the OpenAI Agents API. Store the provider key only in the worker's environment. The OpenAI provider receives only the public candidate names, addresses and numbers. |
| APNs                | Supply the four APNs fields listed in [the runtime sample](../../deploy/travel.runtime-env.example). Release acceptance requires a reviewed profile and an app with the APNs entitlement. The current Xcode project leaves that entitlement disabled pending provisioning. In-app report history is useful even with push disabled.                                                                                  |

The optional [Compose overlay](../../deploy/compose.travel-agent.yml) starts the worker on the resident project's private network. Supply its owner-only environment file through `TRAVEL_AGENT_WORKER_ENV` and pass the overlay together with `compose.travel.yml`. The worker has no host port. The app and sole public HTTPS listener continue to use the Go service.

Set `TRAVEL_AGENT_WORKER_REVISION` to the reviewed worker commit when building
or starting a release image. When deploying the worker independently of the
API's revision, set `TRAVEL_AGENT_WORKER_SOURCE` to the absolute path to the
reviewed checkout's `apps/agent-worker` directory.
Set `TRAVEL_AGENT_WORKER_TARGET=openai` for the OpenAI default or `deepseek` for
the DeepSeek default. Both targets include DSH for Companion.

If the primary Overpass interpreter is unavailable, configure
`HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_URL` and
`HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_DESTINATIONS` together. The comma-separated
list must contain public city names within the regional interpreter's coverage.
The fallback only runs after a primary lookup failure and only for listed
destinations. An ambiguous result from the primary remains authoritative.

The API calculates wall-clock times using IANA rules and stores UTC due instants. A day is keyed by the schedule and its local civil date. When the service restarts, a due item may resume inside the two-hour window. An expired item is recorded without sending a late report. Editing or pausing a schedule fences old executions. Report creation and delivery intent commit together. A delivery whose result is uncertain remains unknown and is not blindly retried.

Footprint deletion revokes that portion of saved schedules, invalidates in-flight snapshots and removes dependent reports. Account deletion cancels the account's schedules and removes its brief data and push bindings. Push alerts use a generic message and a report id, which the app looks up again with the active account after a tap.

Sign-out attempts to revoke the device binding using the departing account. Each successful registration renews the binding for 48 hours. When sign-out cannot reach the server, delivery stops at lease expiry or earlier if the installation rebinds or APNs retires the token. APNs expiration is capped by the binding lease. Registrations created before the lease migration need a fresh registration. Already displayed alerts still require the original account to read the report.

## Acceptance

The [24-case manifest](../../scripts/evals/agent-daily-brief/cases.json) orders nearby chat, manual briefs, scheduling, reminders and the DSH comparison. The existing scorer accepts evidence for each required layer. Deterministic fixtures prove their own layer. An actual model, map provider, Apple acceptance and installed-device tap each have separate evidence.

- Run the Go tests with a task-owned loopback database named `daily_brief_eval` or prefixed `daily_brief_eval_`. Read its DSN privately into `DAILY_BRIEF_TEST_DATABASE_URL` and `FOOTPRINTS_TEST_DATABASE_URL`. Run `go test -p 1 ./...` from `apps/api` with the pinned toolchain.
- Run the host nearby checks and the `DailyBriefTests` and `CompanionHomeAgentSourceTests` XCTest classes on the project simulator.
- Run the worker's dependency-free tests and its pinned SDK transport test. The transport test uses synthetic responses. A real DeepSeek result is a separate acceptance run.
- Release push acceptance requires a signed app, real APNs registration, a reviewed service configuration, an observed system notification and a correct authenticated report readback.

### Synthetic acceptance

The synthetic profile runs the same 24 behaviors with synthetic travelers, places, model responses and notification delivery. It uses Go with a task-owned PostgreSQL database, XCTest on an iOS simulator, and the pinned DSH process with one loopback MCP search tool. The X03 dataset covers nearby food, the coffee lookup step of the brief, and a constrained nearby query. Its selected-area Swift baseline, enhanced Swift path and DSH harness use the same prompts, tool contract and data. Differences in startup and first-card boundaries are recorded alongside the timings.

Apply migrations in the isolated database and run the Go suite once with both test database URLs pointed to it. Run `CompanionHomeAgentSourceTests`, `DailyBriefTests`, `DailyBriefRuntimeComparisonTests`, `FootprintEntryTests`, and `PushTokenServiceTests` on the simulator. Run `npm run test:x03` in `apps/agent-worker` with `X03_REPORT` set to an output file. Use `record_run.py` in the eval directory to record each command, writing Go JSON, XCTest logs and test results, and DSH TAP plus JSON to task-owned output paths. Run `synthetic_receipts.py --help` for the required inputs to assemble the score. The live profile remains the default. To recheck the scoped result with the preserved receipts, run `python3 scripts/evals/agent-daily-brief/gate.py --profile synthetic --evidence <receipts.json> --output <score.json>`.

Synthetic notification acceptance verifies ordering, payload privacy, the tap route and authenticated report readback. It does not exercise a signed device receiving a real APNs alert on the lock screen. Public place coverage and comparative live-model quality also remain separate from this score.
