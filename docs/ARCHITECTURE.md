# Roamorrow architecture

Roamorrow uses `Experience` as the recommendation and discovery unit. A place
anchors geographic evidence. The app composes this evidence with the current
conversation, map, itinerary and account surfaces.

## iOS entry and navigation

`SoloCompassApp` opens `CompanionHomeView` after terms acceptance. Account
setup and the route seed must be ready before the home consumes the newest
pending navigation request. Conversation, draft and map selection survive
navigation. The account owns its transcript and tool journal.

- `NotificationService` accepts the registered app URL scheme and explicit
  notification taps. Background delivery and dismiss actions do not navigate.
- The home owns one sheet and the tab selection. Location and route links open
  a local record. Friends and messages route into Me. Daily Brief opens the
  report and reads it using the current verified account.
- Starting a saved route uses `CompanionRouteSession` and the existing durable
  RouteStore progress. A repeated start reveals the current stop. An active
  route continues from its saved progress. A late result cannot override a
  newer navigation decision.
- The companion home is the release entry point. Today, Studio and legacy
  onboarding are retired. Me keeps the owner’s saved conversations. The
  previous map and voice-chat screens are compiled only for Debug fixtures.

On iPhone, `AtlasHome` opens the illustrated map. Its view identity follows
journal access, so changing dates preserves the map and switching accounts
discards the old view. It reads the selected day from local storage and
prepares the adjacent days without network requests. The overview fits the
day’s recorded segments and leaves room for the date controls. Its date
card opens the journal and includes a direct Companion button. The magnifier
opens the existing street map with search focused. The menu still opens the
street map without activating search. These actions never submit a query.

The welcome illustration is decorative. The travel companion uses the same
explicit send action as chat for guided requests. An empty destination offers
a nearby request with the normal location consent flow. Guests can open the
map and itinerary without signing in. A daily brief still requires review and
confirmation before scheduling. Opening a saved brief does not submit a
message. Its optional walk question sends the displayed request on tap,
using only the destination if one was selected. The report keeps source
links and coverage notes separate from chat.

Online streets require explicit consent. `AtlasTiles` requests public vector
tiles for the visible area only. A protected, bounded cache stores tile bytes
separately by journal. Disabling online streets clears that journal’s tiles.
The app composes the route and photos in memory. Location recording, uploading
and downloading history have separate controls.

The day timeline is computed locally from saved fixes and visits on the history
reader. A long silence with significant displacement splits the route. Its
endpoints are shown separately and their separation is excluded from mileage.
Repeated nearby fixes are grouped without inserting a visit. Conflicting
movement leaves the visit duration uncertain. Local venue hints require a
precise, unambiguous match outside protected places.

Passive recording uses the existing location subscription. Resting reduces
precision and a credible movement signal restores it. Activity observations
are keyed to accepted local point IDs and never enter the sync payload.
Automatic Motion & Fitness assistance defaults off for each journal. It stops
when passive recording loses access, the owner changes or a manual journey
takes over. History can still estimate walking and transport from GPS alone.

The active map view owns its camera and screen composition. The footprint map
state owns the selected journal, filters and draw data. A filter or account
reset invalidates in-flight results, including a return to an earlier filter.
Map gestures and meaningful viewport changes use the shared
`MapInteractionCoordinator`.

## Agent execution

The [Agent orchestration decision](architecture/agent-orchestration.md) defines
the target architecture and migration checks. The description below covers the
current runtime.

Hosted Companion uses [DSH for travel research](architecture/dsh-travel-runtime.md)
when a private worker and provider are configured. Go persists encrypted progress.
iOS computes route legs and compares proposed stops against local visit labels.
The [live tests](qa/dsh-travel-research.md) document the device fixtures and evidence limits.

The local companion and debug map adapters share the device Agent models, bounded
model-planning policy, durable tool executor and memory interfaces. The scoped
nearby and route flows keep their own smaller tool catalogs. A completed
operation retains its receipt and interrupted effects remain uncertain. The
service running the tool owns consent, scope checks and execution.

See the [device execution design](architecture/unified-agent-runtime.md) and
[account Harness architecture](architecture/deepseek-onboarding-harness.md).
The account Harness remains a separate trust boundary.

## Backend and schema ownership

- Web, the evidence Worker and iOS sync use the Supabase API. Shared business
  tables and policies are defined in
  [Supabase migrations](../infra/supabase/migrations). The local stack starts
  from the same migration history. The old developer Drizzle history is
  recoverable from Git for one-off export of legacy data.
- Go runs account Harness, travel planning, footprints and Daily Brief in a
  single process. Startup injects the private database explicitly. Its
  migration history lives under `apps/api/migrations/harness`. The API owns
  first-party sign-in and holds provider credentials for the authenticated
  model relay. Local travel records remain readable while their owner signs
  in again. See the [Singapore migration](operations/singapore-migration.md)
  for account import and rollout requirements.
- The travel HTTP package declares each owner route once. Gin mounts those
  handlers with verified identity and rate limiting. Public source reads have
  a separate entry point and do not access account storage.
- The evidence Worker adds its OSM adapter at startup. Source interfaces and
  provenance remain shared across the Worker and the AI parsing packages.
- Web API handlers compose the data and AI packages. Core domain types are
  platform-agnostic. Apps consume shared packages independently.

## Verification boundaries

`pnpm parity:check` checks TypeScript against Swift and SwiftData and checks
Supabase sync fields against Swift payloads. The PostgreSQL CI job replays the
full canonical history in an isolated database and tests geographic queries,
owner access and deletion constraints. Go integration
tests use a separate isolated Harness database. The simulator suites cover
native navigation and durable route behavior independently of service
deployment.
