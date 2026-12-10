# Daily brief worker

The Go service can use this private worker to rank approved public café results. The worker
returns a single existing café ID. The Go service remains responsible for the report and can
choose an available candidate directly if ranking is unavailable.

Use a standalone Node 24 runtime at 24.9.0 or later. On macOS this lets the DSH loader use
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

### OpenAI Agents API

Set `ROAMORROW_BRIEF_PROVIDER=openai` and `OPENAI_API_KEY` in the private worker
environment referenced by `TRAVEL_AGENT_WORKER_ENV`. The default provider is
`deepseek`, which uses `DEEPSEEK_API_KEY`.

The OpenAI provider runs GPT-6 Luna in a managed session with no sandbox or tools.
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
worker uses a bounded managed session for each model turn and attempts deletion
before completing the request.

[Agents API](https://developers.openai.com/api/docs/guides/agents-api/overview)

`npm test` checks the HTTP contract and launch policy without installing dependencies.
`npm run test:runtime` exercises the installed DeepSeek runtime and OpenAI SDK against
synthetic provider streams.

`npm run test:x03` starts a fresh pinned DSH subprocess for each paired nearby, morning café brief,
and constrained search fixture. Its only model-visible tool is the local MCP projection of
`search_places`. Each result includes the observed tool calls and grounded card IDs. The
scripted Messages provider has zero billing and no tokenizer. DSH first-card timing runs
from the cold SDK call to the return of renderable IDs. The morning case exercises the café
selection part of the brief. Set `X03_REPORT` to write the metric rows as JSON. To replay
the native enhanced tool evidence through MCP, supply `X03_NATIVE_RECEIPTS` with the JSON
array of the three synthetic `X03_RECEIPT` objects printed by the Swift pairing test. Replay
rows count one MCP call and zero additional place, footprint and route provider reads.

[Pinned SDK interface](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.2.2-rc.5/packages/sdk/client/README.md) ·
[DeepSeek Messages API](https://api-docs.deepseek.com/guides/anthropic_api/)
