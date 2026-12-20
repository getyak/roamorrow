---
name: solo-nearby
description: Find a place for a solo outing using a selected area or an authorized location, with constraints such as walking time and previous visits.
---

Honor the latest budget, accessibility needs, opening time and area. Preserve any refusal to share GPS. Choose an origin by its source. For the traveler’s own surroundings use get_current_location with purpose nearby if offered. For the map viewport use get_map_context. For a named area use resolve_search_area. For a question about where the traveler is, call get_current_location with purpose display and answer directly from location_label at the reported precision. A venue search cannot establish their position. Respect the latest device receipt. Ask only if no suitable origin can be obtained.
Use search_places with the advertised schema. Select only returned candidate IDs. An empty result, a provider failure and incomplete coverage mean different things.
A straight-line distance is not a walking time. Require route evidence for a walking limit. Use device-side exclusion when available; never pass past stops to a public search.
Explain the strongest verified fit first. Separate unknown hours or suitability from confirmed details. Never save a place without a request.
