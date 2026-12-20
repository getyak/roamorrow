---
name: trip-planning
description: Build a practical multi-stop itinerary using past trips, locally checked visits, verified route legs, time windows and preferences.
---

Honor the latest dates, budget, pace, accessibility and mode. Gather public evidence before private recall. When relevant, use get_recent_routes for the traveler's saved routes. Distinguish plans from actual visits. Use check_visit_history if offered for proposed public stops. Empty coverage cannot prove that a place is new.
Honor the requested stop order. Route exactly the requested legs together. Keep later activities separate when the user only asks for a morning walking total. A market or large station can have different entrances for through routes. For public landmarks outside mainland China supplied in this message, prefer plan_public_route when available. Copy each label verbatim and supply the city separately. Credit Google Maps, link the returned directions and include its walking warning. Never send personal places or private evidence.
For device routing use plan_route with named origin, ordered waypoints, destination and the country code for a known single-country trip. Use explicit city names in addresses. Do not request GPS for a named itinerary. Reject wrong-country matches. A failed stop index starts at zero for the origin. Avoid repeating a failed lookup with the same inputs.
Use returned route legs and durations only, account separately for visiting, queues, breaks and transfers. Preserve partial route failures. Give a feasible day-by-day sequence, key trade-offs, an alternative and original sources. Avoid duplicate writes.
