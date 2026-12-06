# Local Agents on macOS

Roamorrow's Mac Catalyst build can open a separate local conversation with Codex or Pi over [Agent Client Protocol v1](https://agentclientprotocol.com/protocol/v1/overview). Select the terminal icon in the desktop navigation bar, choose an agent, paste the bridge connection code, and connect. Send with **Command–Return** or the **Send** button. The same session handles follow-up messages while connected. **Stop** cancels the current turn. **Disconnect** or closing the sheet ends the session.

The window shows the bridge's working directory and streamed text. Expand **Tool activity** to see the tool calls the adapter reports. The window offers one-time approval when it can display the request's full action details. You can deny a request or stop the turn. The next connection opens a new session. Roamorrow keeps the sheet's transcript in memory.

## Start the bridge

Use Node.js 22 and working Codex and Pi installations. Authenticate in the respective CLI before connecting. Pi uses the `pi` executable from the bridge's `PATH`. Codex uses the binary bundled with its adapter. You can set `CODEX_PATH` to an absolute path to another compatible binary.

From the Roamorrow checkout, set `ACP_ADAPTERS` to an absolute directory for the adapter packages. Set `ACP_WORKSPACE` to an existing directory dedicated to the local agent. An empty directory works for conversational demos.

```sh
npm install --prefix "$ACP_ADAPTERS" --ignore-scripts \
  @agentclientprotocol/codex-acp@2.13.0 pi-acp@0.0.35

node scripts/macos/acp-bridge.mjs \
  --workspace "$ACP_WORKSPACE" \
  --codex "$ACP_ADAPTERS/node_modules/.bin/codex-acp" \
  --pi "$ACP_ADAPTERS/node_modules/.bin/pi-acp"
```

Copy the connection code displayed by the bridge into the Mac window. It is valid for that bridge process. Stop the bridge with **Control–C**. For scripted previews, `--token-file /absolute/new-file` writes the code to a new owner-only file. Remove that file at the end of the preview. Either provider flag can also be omitted to run one adapter.

The bridge starts Codex in its `read-only` mode. Pi's runtime permissions depend on the executable and its configuration. For a text-only Pi demo, set `PI_ACP_PI_COMMAND` to the absolute path of an executable wrapper that calls your installed Pi with `--no-tools --no-extensions --no-skills --no-prompt-templates --no-context-files` and forwards its arguments. Both adapters use the Mac user's permissions and may save their own local history or send the prompts to their configured model providers. Use trusted adapters and choose the workspace before starting the bridge.

## Client and process lifecycle

The Mac client talks to a bridge listening on IPv4 loopback at port 47321. The bridge checks the connection code on every request, launches only the explicitly configured executable for the chosen preset, and relays ACP JSON-RPC between HTTP and adapter stdio. Each connection gets a separate adapter process group. Closing the output stream shuts down that group.

The client negotiates `initialize` and `session/new`, sends text via `session/prompt`, and uses `session/update` for interim text and tool status. It passes the workspace chosen at bridge startup. It advertises no client filesystem or terminal capabilities and supplies an empty MCP server list. A prompt contains the text composed inside the sheet. The Mac app's travel account, history, location, attachments and tools are outside this path. The App Sandbox entitlements stay in place.

Run the bridge contract test with `node --test scripts/macos/acp-bridge.test.mjs`. For a Catalyst build, follow the platform configuration in the [release validation workflow](../../.github/workflows/release-validation.yml).

Adapter references: [Codex ACP](https://github.com/agentclientprotocol/codex-acp) · [Pi ACP](https://github.com/svkozak/pi-acp).
