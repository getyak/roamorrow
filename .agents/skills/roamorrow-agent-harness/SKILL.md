---
name: roamorrow-agent-harness
description: Use when implementing, debugging, or evaluating Roamorrow Agent journeys involving permission cards, task resumption, recommendations, memory, connectors, or multi-agent handoffs.
---

# Roamorrow Agent Harness

Select the case ID in [the acceptance catalog](../../../scripts/evals/agent-harness/cases.json). The fixture setup and follow-up actions describe how to reproduce the case. Use the evidence requirements to decide what to instrument or assert. The [runner guide](../../../scripts/evals/agent-harness/README.md) has commands and the receipt format.

1. Trace the normal product entry point to the owner of the state or side effect. Reproduce against that path with controlled accounts, time, data, and callback ordering. A connector fixture can drive a real code path. MapKit, provider, device, or cross-account claims need evidence from their respective boundaries.
2. Change the smallest owning boundary that fixes the failing invariant. Keep request, actor, resource, account, and delivery IDs attributable across yields. Check authorization before protected reads or delivery and use readback for writes. Test stale or duplicate callbacks where they can affect the result.
3. Record what happened to the original task and grade behavior independently. For factual invariants, use program checks against events and independent state readback. Assess explanatory quality, source attribution, and grounding with rubric-based model review or human review.
4. Rerun the affected cases and their failure variants. Report exact evidence and unresolved dependencies. Keep component evidence scoped to what it exercised. Missing connectors, unavailable test identities, or absent journeys leave the affected cases unverified.

Use repository test and artifact procedures for the surface under test. Follow the authorization for the run when exercising external writes, payments, access changes, or account selection.
