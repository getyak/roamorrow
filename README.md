# Roamorrow

> Find your way. Feel at home.
>
> A personal companion for solo travel and life on the move.
>
> https://roamorrow.com
>
> 独自旅行时，可以在地图上找体验、和旅伴商量路线，或回看沿途足迹。

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![pnpm](https://img.shields.io/badge/pnpm-workspaces-orange)](https://pnpm.io/workspaces)
[![Status](https://img.shields.io/badge/status-pre--alpha-red)](https://github.com/getyak/roamorrow)

---

## Start here

Roamorrow pairs a map with a travel companion on iPhone and Mac. Ask about
a neighborhood, inspect places on the map, turn a conversation into an
itinerary, or revisit your travel journal. An **Experience** describes
something to do at a place and when it makes sense to go.
See the [product brief](docs/PRODUCT_BRIEF.md).

**Mac 私有部署只需一把模型 API Key 即可开始对话。** 查身边的餐饮可用设备自带的地图服务。要显示附近地点卡、查询手动指定的街区或给晨报添加咖啡馆，在 **Host → 工具** 配置 Overpass 服务地址。详见[中文部署与 API Key 清单](docs/operations/companion-deployment.md)
和 [Mac 安装说明](apps/mac-host/README.md)。

| Goal                          | What to prepare                                                                                                                          | Guide                                                          |
| ----------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------- |
| Connect to an existing server | Roamorrow account, or a private server invitation. The server operator manages provider keys.                                            | [Account and pairing](docs/architecture/ADR-single-backend.md) |
| Run a personal server         | Apple silicon Mac, macOS 14+, Docker Compose, Tailscale HTTPS, a server password and one model provider's API key, base URL and model ID | [Mac Host](apps/mac-host/README.md)                            |
| Operate a hosted server       | PostgreSQL, Go API, private Node.js Agent Worker, persistent encryption keys, a shared peer token and model credentials                  | [Deployment runbook](docs/operations/travel-beta-backend.md)   |
| Develop the website           | Next.js, Mapbox and the Web project's own environment                                                                                    | [Web setup](docs/operations/local-web.md)                      |

### Which keys enable which features?

The Mac Host generates internal secrets and accepts **one** OpenAI, DeepSeek,
OpenRouter or compatible model key. After starting the server, open **Tools** in Roamorrow Host to configure
the API providers below. See the [configuration guide](docs/operations/companion-deployment.md)
for model protocols, privacy boundaries and checks for each feature.

Hosted and private builds use [the same Companion runtime](docs/architecture/agent-orchestration.md).
New turns require DSH 0.3.0-rc.1. A fully configured account can discover
8 server tools, 20 device actions and 5 presentations. DSH chooses among
the capabilities this client supports and this account can use. To check
an upgrade, compare `runtime`, `catalog_version` (2) and the three tool lists
at authenticated `GET /v1/harness/companion-runs/capabilities`. Then verify
actual receipts with the [acceptance scenarios](docs/qa/companion-dsh-2131.md).

| Feature                                     | Configuration owner   | Requirement                                                                                                 |
| ------------------------------------------- | --------------------- | ----------------------------------------------------------------------------------------------------------- |
| Native map and location                     | iPhone or Mac         | MapKit and Core Location, with system permission for location                                               |
| Nearby food and drinks around the device    | iPhone or Mac         | MapKit, foreground access and location permission. No extra key. Availability varies by region.             |
| Nearby place cards and café data for briefs | Go API                | `HARNESS_DAILY_BRIEF_OVERPASS_URL`, an approved HTTPS OpenStreetMap Overpass endpoint. No separate map key. |
| Web results, city tips and events           | Go API                | `TAVILY_API_KEY`                                                                                            |
| Travel posts on Xiaohongshu, X and Bilibili | Go API                | `TIKHUB_API_KEY`                                                                                            |
| Named public routes outside mainland China  | Go API                | `GOOGLE_ROUTES_API_KEY` and `HARNESS_GOOGLE_ROUTES_ACCOUNT` (Host binds the private owner)                  |
| Doubao audio transcription                  | Go API                | `DOUBAO_ASR_APP_ID`, `DOUBAO_ASR_ACCESS_TOKEN` and `HARNESS_DOUBAO_ACCOUNT`                                 |
| Itinerary file reader                       | Go API                | `DEEPSEEK_API_KEY` for the file reader, independent of the chat model                                       |
| Daily Brief notifications                   | Go API and signed app | [APNs credentials and device registration](docs/operations/daily-brief.md)                                  |

Private hosting keeps the database under your control. A configured external
provider still receives the data required for its task, which can include a
search center or an audio clip. Verify provider access with a public test
location before relying on recommendations. A working map and a successful
chat do not exercise the nearby search provider.

Ask Companion “Where am I?” directly. After you allow foreground location,
the app uses the system map service to show your approximate area and a pin.
DSH selects the location tool. The device resolves the name without an
Overpass key. The display receipt excludes the name and GPS coordinates.
A nearby search can send the authorized center to the API and its place
provider. Directions from here can use a device origin. Change this choice anytime in
**Settings → Data & Privacy → Allow Companion to use location**. The app
remembers it per account on this device across conversations and restarts.
Map location, background Footprints and external Mac agents have separate permissions.

## Repo layout

| Path                                                                   | Technology and responsibility                                                            |
| ---------------------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| [apps/ios](apps/ios)                                                   | SwiftUI, MapKit and Core Location for iPhone and Mac Catalyst                            |
| [apps/mac-host](apps/mac-host/README.md)                               | SwiftUI deployment utility, macOS Keychain, Docker Compose and Tailscale Serve           |
| [apps/api](apps/api/README.md)                                         | Go, Gin and PostgreSQL for authentication, sync, persistent tasks, tool calls and briefs |
| [apps/agent-worker](apps/agent-worker/README.md)                       | Node.js and DeepSeek Harness (DSH) for model calls and tool orchestration                |
| [apps/web](apps/web), [apps/bot](apps/bot), [apps/worker](apps/worker) | Next.js and Mapbox GL JS, Telegraf, and background data jobs                             |
| [packages](packages)                                                   | Shared TypeScript domain types, AI clients, routing, data and sources                    |

## Development quickstart

The TypeScript workspace uses Node 22.13+ and pnpm 11.24.0. The native app
uses Xcode. The Agent Worker has [separate Node and npm requirements](apps/agent-worker/README.md).

```bash
git clone https://github.com/getyak/roamorrow.git
cd roamorrow
pnpm install
pnpm typecheck
```

For the website, configure the [Web environment](deploy/web.runtime-env.example)
and run `pnpm --filter @solo-compass/web dev`. For the Telegram bot, provide
`TELEGRAM_BOT_TOKEN`, `OPENAI_API_KEY` for voice transcription and either a
[model relay](docs/operations/openai-harness-capabilities.md) or a development
`DEEPSEEK_API_KEY` in the process environment, then run
`pnpm --filter @solo-compass/bot dev`.

The [root environment example](.env.example) covers development and native
build settings. Keep API and Worker credentials in separate private files.
The [Go API example](deploy/travel.runtime-env.example) and
[Worker example](deploy/travel-agent.runtime-env.example) apply to hosted
Compose deployments. The [optional tool example](deploy/companion-tools.env.example)
lists the API settings mapped by Host. The app reads saved credentials from Keychain.

See [`CONTRIBUTING.md`](./CONTRIBUTING.md) for development workflow.

- [`docs/development/map-food-accuracy-delivery.md`](./docs/development/map-food-accuracy-delivery.md): map coordinate boundaries, restaurant fact refresh, verified compatibility and acceptance evidence.
- [`docs/development/ios-testing.md`](./docs/development/ios-testing.md): local simulator selection, shared session ownership and registered test artifacts.
- [`docs/CI_TEST_MATRIX.md`](./docs/CI_TEST_MATRIX.md): native test suites and portable/macOS simulator policy gates.
- [`docs/development/dependency-security.md`](./docs/development/dependency-security.md): dependency updates, the braces mitigation and its mandatory audit checks.
- [`docs/development/harness-backend.md`](./docs/development/harness-backend.md): email account setup, optional Google sources, private database and authenticated MCP tools.
- [`docs/architecture/deepseek-onboarding-harness.md`](./docs/architecture/deepseek-onboarding-harness.md): account/context boundaries and acceptance contract.
- [`docs/qa/harness-ios-20261024/README.md`](./docs/qa/harness-ios-20261024/README.md): verified Harness results and remaining account, native and deployment acceptance.
- [`docs/design/2026-10-08-core-flow-refinement.md`](./docs/design/2026-10-08-core-flow-refinement.md): core flow design evidence and remaining native validation.

---

## Roadmap and release

See the [original roadmap](docs/PHASES.md), [App Store metadata](docs/APP_STORE_METADATA.md)
and [local publishing guide](docs/operations/local-publishing.md). Backend,
native build and distribution checks are tracked separately.

---

## Why open source?

Because the **data schema** is more valuable than the data itself, and we want the schema to become a standard.

If "experience-as-unit" is the right abstraction for travel, it should outlive any one product. The codebase here defines what an experience _is_ — anyone can fork the data layer and build a different front-end.

What we keep proprietary (in private repos):

- Curated seed experiences for each city
- Prompt engineering for content quality
- User-generated experience corpus

---

## Secret scanning

Every push and pull request is automatically scanned for accidentally committed secrets using [gitleaks](https://github.com/gitleaks/gitleaks).

**Run locally before pushing:**

```bash
# Install gitleaks (macOS)
brew install gitleaks

# Scan the working tree (no git history required)
gitleaks detect --source . --no-git
```

**What the `.gitleaks.toml` allowlist exempts — and why:**

| Pattern             | File           | Reason                                                                                   |
| ------------------- | -------------- | ---------------------------------------------------------------------------------------- |
| `pk.eyJ…`           | `.env.example` | Mapbox public-token placeholder; not a real secret, intentionally shown as a format hint |
| `xxxxx.supabase.co` | `.env.example` | Supabase placeholder URL; `xxxxx` is obviously not a real project ID                     |
| `sk-replace-me`     | `.env.example` | Literal placeholder string; not a key that could authenticate against any API            |

Keep real credentials out of Git, client bundles, screenshots and logs.

---

## License

MIT — see [`LICENSE`](./LICENSE).

---

## Status

Pre-alpha. Don't use this in production. The schema will change.

If you're a solo traveler in Chiang Mai and want to be a seed user, open an issue tagged `seed-user`.

---

_Built by [@cubxxw](https://github.com/cubxxw) and friends. Started 2026._
