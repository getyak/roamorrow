# Travel Agent Worker

Companion runs use DSH 0.3.0-rc.1 on both Docker targets. The target selects the
default daily brief provider. The private Go peer selects the Companion provider
once per run. A DSH child gets a temporary loopback token for that one segment.
Keep the actual OpenAI or DeepSeek key in the worker. The API owns TikHub and
Tavily credentials, grants, account data, execution and encrypted checkpoints.

Deploy migration `0023_companion_research_usage.sql`, then the worker, then the API.
A private peer and explicit `HARNESS_MODEL_PROVIDER=openai_agents` or `deepseek`
select DSH by default for new conversations. Use `HARNESS_COMPANION_RUNTIME` to
select `dsh_openai` or `dsh_deepseek`. Existing checkpoints retain their
original runtime. New Companion requests require DSH even for v1 devices.
A device wait ends the current segment. On resume the worker receives the
same request, prior evidence, the pending action’s receipt and the currently
allowed tools. Credentials and private display coordinates stay out of this
protocol. See the [v2 contract](../../docs/architecture/agent-orchestration.md).
Keep the selected worker available
until active runs finish. The private POST endpoints `/v1/companion/run` and
`/v1/companion/receipt` exchange NDJSON events and single-use tool receipts.
A device request closes the segment. The next segment continues from the
encrypted Go transcript after an authenticated receipt.

The [research tests](../../docs/qa/dsh-travel-research.md) separate paid, opt-in
provider checks from deterministic tests. Run `ROAMORROW_LONG_TEST=1 npm run test:runtime`
to exercise a 125-second simulated provider wait.

## Configuration

For [hosted Compose](../../docs/operations/travel-beta-backend.md), use the
[Worker template](../../deploy/travel-agent.runtime-env.example). Match
`ROAMORROW_BRIEF_PEER_TOKEN` to the API's `HARNESS_DAILY_BRIEF_WORKER_TOKEN`.
The [Mac Host](../mac-host/README.md) supplies both automatically. Keep
Overpass, Tavily, TikHub, Google Routes and voice configuration on the API.
See the [provider matrix](../../docs/operations/companion-deployment.md)
for feature requirements and verification.

## Daily brief worker

The Go service can use this private worker to rank approved public café results. The worker
returns a single existing café ID. The Go service remains responsible for the report and can
choose an available candidate directly if ranking is unavailable.

Use standalone Node 24.22.3 (the CI and Docker version) or another version matching
`^24.22.3 || >=26.13.1`. On macOS this lets the DSH loader use
its published native binding, which embedded macOS application runtimes may reject under
library validation. In this directory run `npm ci --ignore-scripts --include=optional`, then
`node -e "require('node-addon-require-builtin').getBindingInfo()"` and `npm start`.
The Docker build runs the same binding check on its target Linux architecture.
Supply `ROAMORROW_BRIEF_PEER_TOKEN` and the selected provider's key as service secrets.
Use the same peer token for the Go client. The process listens on `127.0.0.1:4368` by default.
In a private container network the Go service can connect to `http://agent-worker:4368`.
Keep the worker port on the private network and give the non-root container a writable
temporary filesystem for per-run Harness directories. A configured `ROAMORROW_DSH_TEMP_ROOT`
must be an owner-only directory.

### Private Mac installations

The Host selects the provider and model. With `ROAMORROW_MODEL_BASE_URL=https://api.openai.com/v1`, both the streaming Companion bridge and the single-turn relay use [Responses](https://developers.openai.com/api/docs/guides/migrate-to-responses/) with `store: false` and the chosen `ROAMORROW_MODEL_NAME`. Custom base URLs use Chat Completions. A model listing alone does not exercise a request with function tools.

Selecting the hosted model ID at the official OpenAI endpoint preserves
the hosted Companion reasoning setting. Other model IDs may not accept that
option. Go owns the tool catalog and provider keys. Device actions and results
follow the same protocol on either deployment.

The Host passes the selected provider's key in `OPENAI_API_KEY`, including
for compatible endpoints. Set the base URL and model name together or omit
both variables to use a built-in adapter. A blank string is still a value.

### Built-in OpenAI adapter

Set `ROAMORROW_BRIEF_PROVIDER=openai` and `OPENAI_API_KEY` in the private worker
environment referenced by `TRAVEL_AGENT_WORKER_ENV`. The default provider is
`deepseek`, which uses `DEEPSEEK_API_KEY`.

The OpenAI provider runs GPT-6.2 Sol in a managed session with no sandbox or tools.
It sends only the public café names, addresses and candidate numbers. The worker
validates the choice against the original candidates and attempts to delete the
session when the request finishes. On provider failure, Go uses the first
available café.

Use a dedicated API project and set its spending controls before enabling the
provider for users. Each session requests a best-effort limit of one US cent.
The organization controls how charges are paid after promotional credits run out.

To use the same worker for app and account chat, set
`HARNESS_MODEL_PROVIDER=openai_agents` on the Go service.
`/v1/model/completions` uses the same private peer credentials as the brief route.
The worker returns text or requests for functions supplied in the turn. The
device or Go account assistant authorizes and executes those functions. The
worker starts deleting the managed session as soon as each model turn ends.
The server tracks up to eight background deletions. Additional requests wait
for their own cleanup. Transient errors get up to two retries. On shutdown
the server stops accepting work and drains pending deletions. A provider outage
or a forced exit can still leave a session unconfirmed.

[Agents API](https://developers.openai.com/api/docs/guides/agents-api/overview)

`npm test` checks the HTTP contract and launch policy without installing dependencies.
`npm run test:runtime` exercises the installed DeepSeek runtime and OpenAI SDK against
synthetic provider streams. It also runs the [travel profile](../../docs/architecture/dsh-travel-runtime.md)
on both model protocols. The journey test loads a bundled skill, calls a local MCP search tool,
reopens the session in a new subprocess, changes time zone and answers an SDK question.
Only this disposable synthetic fixture mounts JSONL storage. The ranking profile keeps sessions in
memory. Live Companion resumes from Go checkpoints and never mounts the journey fixture’s JSONL directory.

The pinned MCP server and scoped tar overrides cover dependencies of DSH's CUA and upstream
skill packages. Neither plugin is enabled in the travel profile. Review the upstream
`sdk-minimal` defaults and the checked configuration digest when upgrading DSH.

`npm run test:x03` starts a fresh pinned DSH subprocess for each paired nearby, morning café brief,
and constrained search fixture on both the DeepSeek Messages and OpenAI-compatible
Chat Completions routes. Both use loopback fixtures and synthetic credentials. The
OpenAI route tests the DSH adapter, not the deployed Sol endpoint. Its only model-visible tool is the local MCP projection of
`search_places`. Each result includes the observed tool calls and grounded card IDs. Each
scripted provider has zero billing and no tokenizer. DSH first-card timing runs
from the cold SDK call to the return of renderable IDs. The morning case exercises the café
selection part of the brief. Set `X03_REPORT` to write the original three DeepSeek rows as JSON. Both routes log provider-tagged metrics. To replay
the native enhanced tool evidence through MCP, supply `X03_NATIVE_RECEIPTS` with the JSON
array of the three synthetic `X03_RECEIPT` objects printed by the Swift pairing test. Replay
rows count one MCP call and zero additional place, footprint and route provider reads.

[Pinned SDK interface](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.3.0-rc.1/packages/sdk/client/README.md) ·
[DeepSeek Messages API](https://api-docs.deepseek.com/guides/anthropic_api/)
