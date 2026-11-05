# Link-to-trip evals

52 scenarios cover reading, scoped context, evidence, editable drafts, confirmed
plan/calendar changes, recovery and compatibility. `cases.json` is the gate;
`run.py` cannot substitute a fixture for a required native, real source, live
model, PostgreSQL or provider layer. Missing, stale and skipped evidence stays
`unverified`; any observed failure wins. Evidence binds the Git revision and a
hash of the implementation, schemas, tests, localization and build configuration.

The implementation and current limitations are recorded in
[the implementation record](../../../docs/superpowers/specs/2026-11-02-link-to-trip-implementation.md).

Run deterministic checks with the repository's pinned Go and pnpm versions:

```sh
python3 scripts/evals/link-to-trip/verify.py \
  --artifact-dir /absolute/private/fresh-run \
  --go /absolute/path/to/go \
  --pnpm-js /absolute/path/to/pnpm/bin/pnpm.mjs \
  --postgres-dsn-file /absolute/private/task-owned-dsn.txt
```

The PostgreSQL tests refuse databases other than `travel_eval_*` on `127.0.0.1`.
Use an isolated database. The test schema and RLS role are created only there.
No real user database, account or calendar is used by deterministic tests.

Add `--real-sources` for real public pages. Supply the original share URL through
`TRAVEL_EVAL_MUSE_URL` in the process environment or `--muse-url-file` pointing to a private file; do not put a signed share URL
into a command line, report or committed fixture. A 403 remains a blocked source,
with no fabricated body. Real-source coverage does not prove model planning.

Add `--live-model --model-env-file /absolute/private/existing.env` to explicitly
use the existing configured model. Only `DEEPSEEK_API_KEY`, `DEEPSEEK_BASE_URL` and
`DEEPSEEK_MODEL` are read. No provider/account/model substitution is performed.
The live semantic probe uses the production prompt, schemas, coordinator and
workspace with a test HTTP transport and labelled fixture public providers; it
checks decisions and saved draft behavior, not production transport or real
venue verification. At most six model requests are admitted in 90 active seconds.
Provider errors remain unverified; a model completing without a useful draft is
a failure. Responses contain only synthetic eval material and stay in the private
artifact directory. Never upload credential files with evidence.

Run the isolated native component probe separately, after the host resource gate:

```sh
dev-storage-guard resources
dev-storage-guard audit
python3 scripts/evals/link-to-trip/native-probe.py \
  --artifact-dir /absolute/private/fresh-native-run
```

It reuses `dev-ios-session` and the existing Primary iPhone. The dedicated
`com.solocompass.travel-eval` app isolates fixture data from Roamorrow. Account,
model and search boundaries are inert; draft/edit/preview/storage/system-calendar
UI are production files. It opens then cancels Apple's trusted editor, never
saves an event or requests calendar read permission. Large font, keyboard,
44pt control, rejection and restart checks are partial A45 evidence; compact
profile and VoiceOver acceptance are still required. This does not replace the
complete-app XCTest suite. Preserve sources and xcresult evidence before removing
only the task-owned DerivedData or eval app; leave a borrowed Simulator running.

Pass `--native-evidence /absolute/private/fresh-native-run/native-evidence.json`
to `verify.py`. The code fingerprint must match; generate both after the final
code commit. Exit codes: `0` all required layers passed, `1` a check/scenario
failed, `2` at least one scenario unverified, `3` source changed during a run.
No Google write acceptance is generated automatically: it requires a separate
real account with the necessary consent and an explicitly confirmed preview.
