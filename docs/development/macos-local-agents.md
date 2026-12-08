# Local Agents in Roamorrow chat

On macOS, choose **Roamorrow**, **Codex**, or **Pi** beside the regular chat composer. Roamorrow is the default. A message keeps the selected Agent when it is retried. Replies appear in the same transcript with the sending Agent's name, and the Mac app streams each reply as it arrives. Switching engines keeps the visible history and gives each local engine its own ACP session. The selected engine receives the current message, an explicit quotation if present, and public map scope. Use Roamorrow for attachments and research context.

## Local setup

Install Node.js 22.19 or later and sign into the model providers through their respective CLIs. Install the two ACP adapters into a directory you control. Add that directory's binaries to the bridge's PATH. Use the OpenMA Pi adapter and its compatible Pi v1 runtime for MCP support.

```sh
npm install --prefix "$ACP_ADAPTERS" --ignore-scripts \
  @agentclientprotocol/codex-acp@2.13.0 \
  @openma/pi-acp@0.1.9 @earendil-works/pi-coding-agent@1.3.0
export PATH="$ACP_ADAPTERS/node_modules/.bin:$PATH"
export PI_ACP_PI_PACKAGE_DIR="$ACP_ADAPTERS/node_modules/@earendil-works/pi-coding-agent"

node scripts/macos/acp-bridge.mjs \
  --workspace "$ACP_WORKSPACE" \
  --app-support "$ACP_APP_SUPPORT"
```

Use absolute paths. `ACP_WORKSPACE` is the directory the trusted CLI Agents work in. Launch Roamorrow once to create its sandbox. For the standard Mac Catalyst bundle, `ACP_APP_SUPPORT` is `$HOME/Library/Containers/com.solocompass.app/Data/Library/Application Support`. A preview app uses its own bundle identifier. The bridge automatically finds adapter executables on PATH. You can override an executable with `--codex` or `--pi` and choose the port with `--port`. For Codex, `CODEX_PATH` can point to another compatible installed binary. Pi's model can be set with `PI_ACP_MODEL` when needed.

The helper writes an owner-only registration into that app's sandbox. The app verifies the authenticated bridge's available presets and connects on send. Refresh availability in the composer menu if you started the helper after opening the app. Stop the bridge with **Control–C**.

## MCP and map tools

The bridge supplies a per-session Roamorrow MCP server to the selected engine over [ACP v1](https://agentclientprotocol.com/protocol/v1/session-setup). Map requests are forwarded to the native app and use its existing tool router. Place results use the regular map cards and route proposals use the existing route view and save action. Map searches use the current public viewport, the saved public area, or an explicitly provided place center. The chat displays one-time approvals for native writes and private reads. For an unscoped nearby request, the chat offers to use the device location or a named area. Roamorrow uses an approved fresh fix for that request only and passes the found places to the selected Agent. The device coordinates stay out of the Agent prompt, tool result, and persistent tool journal.

For a signed-in account, Roamorrow lists the available Harness MCP tools through its authenticated account client. Each account tool call requires a one-time approval and remains subject to the service's connector scopes and data-sharing consent. The bridge and the local executable receive the approved tool result. The authenticated account request runs in the app.

Pass `--mcp-config /absolute/file.json` to expose additional trusted MCP servers to both adapters. The file is a JSON array of [ACP MCP server descriptors](https://agentclientprotocol.com/protocol/v1/session-setup#mcp-servers). Adapter capabilities determine which transports are available. Keep connector credentials in the authorized server's normal configuration. Use a workspace and executables you trust.

Run the protocol and discovery contract with `node --test scripts/macos/acp-bridge.test.mjs`. For the Catalyst build configuration, see the [release validation workflow](../../.github/workflows/release-validation.yml).
