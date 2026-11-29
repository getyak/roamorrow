# Daily brief worker

The Go service can use this private worker to rank approved public café results. The worker
returns a single existing café ID. The Go service remains responsible for the report and can
choose an available candidate directly if ranking is unavailable.

Use a standalone Node 24 runtime at 24.9.0 or later. On macOS this lets the DSH loader use
its published native binding, which embedded macOS application runtimes may reject under
library validation. In this directory run `npm ci --ignore-scripts --include=optional`, then
`node -e "require('node-addon-require-builtin').getBindingInfo()"` and `npm start`.
The Docker build runs the same binding check on its target Linux architecture.
Supply `ROAMORROW_BRIEF_PEER_TOKEN` and `DEEPSEEK_API_KEY` as service secrets.
Use the same peer token for the Go client. The process listens on `127.0.0.1:4368` by default.
In a private container network the Go service can connect to `http://agent-worker:4368`.
Keep the worker port on the private network and give the non-root container a writable
temporary filesystem for per-run Harness directories. A configured `ROAMORROW_DSH_TEMP_ROOT`
must be an owner-only directory.

`npm test` checks the HTTP contract and the SDK launch policy with fixtures. `npm run test:runtime`
boots the pinned SDK and runtime against a synthetic Messages API stream.

[Pinned SDK interface](https://github.com/deepseek-ai/deepseek-harness/blob/dsh-v0.2.2-rc.5/packages/sdk/client/README.md) ·
[DeepSeek Messages API](https://api-docs.deepseek.com/guides/anthropic_api/)
