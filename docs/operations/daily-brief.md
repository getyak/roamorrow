# Roamorrow Daily Brief

The brief uses the resident Go API and its dedicated PostgreSQL store. The client creates or edits a schedule from a confirmation panel in Companion. The backend can generate the brief with the app closed using the synced inputs the owner selected. A notification opens the saved report.

## Enable on a reviewed deployment

The existing deployment leaves `HARNESS_DAILY_BRIEF_ENABLED` off by default. Enable it in the private travel runtime configuration after migration and test-account acceptance. The authenticated endpoint `GET /v1/agent/daily-brief/capabilities` exposes the configured providers and push capability without secrets. The old harness capability reply keeps its own model configuration.

| Optional dependency | Configuration                                                                                                                                                                                                                                                                                                                                                    |
| ------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Public café source  | Set `HARNESS_DAILY_BRIEF_OVERPASS_URL` to a reviewed HTTPS Overpass interpreter. The service queries only the explicitly selected destination and includes OpenStreetMap attribution. A missing endpoint, ambiguous region, or failed lookup produces an honest partial report.                                                                                  |
| DSH café ranking    | Start the isolated [Node worker](../../apps/agent-worker/README.md). Set `HARNESS_DAILY_BRIEF_WORKER_URL` and `HARNESS_DAILY_BRIEF_WORKER_TOKEN` on Go, with the matching peer token on the private worker. Keep the DeepSeek key in the worker. It receives public candidates and an aggregate of footprint coverage. It returns only an existing candidate id. |
| APNs                | Supply the four APNs fields listed in [the runtime sample](../../deploy/travel.runtime-env.example). Release acceptance requires a reviewed profile and an app with the APNs entitlement. The current Xcode project leaves that entitlement disabled pending provisioning. In-app report history is useful even with push disabled.                              |

The optional [Compose overlay](../../deploy/compose.travel-agent.yml) starts the worker on the resident project's private network. Supply its owner-only environment file through `TRAVEL_AGENT_WORKER_ENV` and pass the overlay together with `compose.travel.yml`. The worker has no host port. The app and sole public HTTPS listener continue to use the Go service.

The API calculates wall-clock times using IANA rules and stores UTC due instants. A day is keyed by the schedule and its local civil date. When the service restarts, a due item may resume inside the two-hour window. An expired item is recorded without sending a late report. Editing or pausing a schedule fences old executions. Report creation and delivery intent commit together. A delivery whose result is uncertain remains unknown and is not blindly retried.

Footprint deletion revokes that portion of saved schedules, invalidates in-flight snapshots and removes dependent reports. Account deletion cancels the account's schedules and removes its brief data and push bindings. Push alerts use a generic message and a report id, which the app looks up again with the active account after a tap.

Sign-out attempts to revoke the device binding while its previous access token is still available. When that attempt cannot reach the server, the remote binding can survive until token retirement or rebinding. Report readback still requires the original account. Verify device revocation and switching on the intended deployment before enabling push.

## Acceptance

The [24-case manifest](../../scripts/evals/agent-daily-brief/cases.json) orders nearby chat, manual briefs, scheduling, reminders and the DSH comparison. The existing scorer accepts evidence for each required layer. Deterministic fixtures prove their own layer. An actual model, map provider, Apple acceptance and installed-device tap each have separate evidence.

- Run the Go tests with a task-owned loopback database named `daily_brief_eval` or prefixed `daily_brief_eval_`. Read its DSN privately into `DAILY_BRIEF_TEST_DATABASE_URL` and `FOOTPRINTS_TEST_DATABASE_URL`. Run `go test -p 1 ./...` from `apps/api` with the pinned toolchain.
- Run the host nearby checks and the `DailyBriefTests` and `CompanionHomeAgentSourceTests` XCTest classes on the project simulator.
- Run the worker's dependency-free tests and its pinned SDK transport test. The transport test uses synthetic responses. A real DeepSeek result is a separate acceptance run.
- Release push acceptance requires a signed app, real APNs registration, a reviewed service configuration, an observed system notification and a correct authenticated report readback.
