"use client";

import { Suspense, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useSearchParams } from "next/navigation";
import type { Experience } from "@solo-compass/core";
import type { NearbyResponse } from "@/app/api/experiences/nearby/route";
import { MapView } from "@/components/MapView";
import { MapLoading } from "@/components/MapLoading";
import { RoamorrowMark } from "@/components/brand/RoamorrowMark";
import { ExperienceSheet } from "@/components/ExperienceSheet";
import { NearbySheet, type NearbyMode } from "@/components/NearbySheet";
import { VoiceIntent } from "@/components/VoiceIntent";
import { useNearby } from "@/lib/use-nearby";
import { useCompletions } from "@/lib/use-completions";
import { resolveDetail } from "@/lib/detail-resolution";
import { track } from "@/lib/analytics";
import { useQueryClient } from "@tanstack/react-query";

/**
 * Selection state (W13): a pick can come from the live nearby list or from
 * the user's footprint, whose entries carry a full experience snapshot.
 * Unresolvable ids surface as a visible, recoverable notice — never a
 * silent no-op.
 */
type Selection =
  | { readonly kind: "nearby"; readonly experienceId: string }
  | { readonly kind: "snapshot"; readonly experience: Experience }
  | { readonly kind: "unavailable"; readonly experienceId: string };

function HomeInner() {
  const [center, setCenter] = useState<[number, number] | null>(null);
  const [widerArea, setWiderArea] = useState(false);
  const handleCenterChange = useCallback((next: [number, number]) => {
    setCenter(next);
    setWiderArea(false);
  }, []);
  const [panel, setPanel] = useState<NearbyMode | "ask">("map");
  const [highlightedId, setHighlightedId] = useState<string | null>(null);
  const askToggle = useRef<HTMLButtonElement>(null);
  const [intent, setIntent] = useState<string | null>(null);
  const [selection, setSelection] = useState<Selection | null>(null);
  const askVisible = panel === "ask" && selection === null;
  function showPanel(next: NearbyMode | "ask") {
    setHighlightedId(null);
    setPanel(next);
  }
  const [online, setOnline] = useState(true);
  useEffect(() => {
    const update = () => setOnline(navigator.onLine);
    update();
    window.addEventListener("online", update);
    window.addEventListener("offline", update);
    return () => {
      window.removeEventListener("online", update);
      window.removeEventListener("offline", update);
    };
  }, []);
  const queryClient = useQueryClient();
  const searchParams = useSearchParams();

  const { data, isLoading, isError, refetch, isPlaceholderData } = useNearby({
    center,
    intent: intent ?? undefined,
    radius: widerArea ? 5000 : 1500,
  });
  const { data: completions } = useCompletions();
  // Keep the last successful response visible after a failed refresh (for
  // example a 503 right after reconnecting), so a weak connection never
  // blanks results the traveler was just reading.
  const retained = useRef<NearbyResponse | null>(null);
  useEffect(() => {
    if (data) retained.current = data;
  }, [data]);
  const shown = data ?? retained.current;
  const results = shown?.results ?? [];
  const sampleMode = shown?.source === "sample";
  const showingPrevious = data === undefined && retained.current !== null;

  const snapshots = useMemo(
    () => (completions?.entries ?? []).map((e) => e.experience),
    [completions],
  );

  // Deep link: /app?experience=<id> selects that experience once data lands
  // (used by the city guide and experience detail pages — W16).
  const appliedDeepLink = useRef(false);
  useEffect(() => {
    if (appliedDeepLink.current) return;
    const wanted = searchParams.get("experience");
    if (!wanted) return;
    if (results.length === 0 && snapshots.length === 0) return;
    appliedDeepLink.current = true;
    const r = resolveDetail(wanted, results, snapshots);
    if (r.status === "unavailable") {
      setSelection({ kind: "unavailable", experienceId: wanted });
    } else if (r.status === "snapshot") {
      setSelection({ kind: "snapshot", experience: r.experience });
    } else {
      setSelection({ kind: "nearby", experienceId: wanted });
    }
  }, [searchParams, results, snapshots]);

  const selectedResult = useMemo(() => {
    if (selection?.kind !== "nearby") return null;
    return results.find((r) => r.experience.id === selection.experienceId) ?? null;
  }, [results, selection]);

  const handleSelect = useCallback(
    (id: string | null) => {
      if (!id) {
        setSelection(null);
        return;
      }
      const r = resolveDetail(id, results, snapshots);
      if (r.status === "unavailable") {
        setSelection({ kind: "unavailable", experienceId: id });
        return;
      }
      if (r.status === "snapshot") {
        setSelection({ kind: "snapshot", experience: r.experience });
        return;
      }
      setSelection({ kind: "nearby", experienceId: id });
      const found = results.find((x) => x.experience.id === id);
      if (found) {
        track({
          name: "marker_view",
          props: { experienceId: id, category: found.experience.category },
        });
        track({
          name: "sheet_open",
          props: { experienceId: id, category: found.experience.category },
        });
      }
    },
    [results, snapshots],
  );

  const handleIntentChange = useCallback((next: string | null) => {
    setIntent(next);
    if (next) {
      track({ name: "intent_set", props: { length: next.length, source: "voice" } });
    }
  }, []);

  const handleCheckin = useCallback(
    async (experienceId: string, rating?: number) => {
      const res = await fetch(`/api/experiences/${experienceId}/checkin`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(rating ? { rating } : {}),
      });
      if (!res.ok) throw new Error("Could not save your check-in. Your rating is kept; try again.");
      track({ name: "checkin", props: { experienceId, rated: rating !== undefined } });
      // Refresh the footprint timeline so the new entry shows up immediately.
      void queryClient.invalidateQueries({ queryKey: ["me", "completions"] });
    },
    [queryClient],
  );

  return (
    <main
      id="main"
      className="map-workspace relative h-dvh w-full overflow-hidden bg-paper-cream"
      onKeyDown={(event) => {
        if (event.key !== "Escape" || event.nativeEvent.isComposing || !askVisible) return;
        showPanel("map");
        askToggle.current?.focus();
      }}
    >
      <MapView
        results={results}
        onSelect={handleSelect}
        selectedId={selection?.kind === "nearby" ? selection.experienceId : null}
        highlightedId={highlightedId}
        onCenterChange={handleCenterChange}
        expanded={panel === "list" || panel === "footprint"}
        askVisible={askVisible}
        onExplore={() => {
          showPanel("list");
          document.getElementById("nearby-toggle")?.focus();
        }}
        sampleMode={sampleMode}
      />

      <nav
        aria-label="Map controls"
        className="absolute left-3 right-16 top-3 z-20 flex items-center justify-between gap-2 md:right-auto"
      >
        <a
          href="/"
          aria-label="Roamorrow home"
          className="map-brand inline-flex min-h-11 shrink-0 items-center gap-2 whitespace-nowrap px-3 font-serif text-xl font-medium text-ink-warm"
        >
          <span className="shrink-0">
            <RoamorrowMark strokeColor="var(--accent)" />
          </span>
          <span className="hidden md:inline">Roamorrow</span>
        </a>
        <button
          type="button"
          ref={askToggle}
          aria-expanded={askVisible}
          aria-controls="map-ask"
          onClick={() => {
            if (!askVisible) {
              requestAnimationFrame(() => document.getElementById("map-intent")?.focus());
            }
            showPanel(askVisible ? "map" : "ask");
          }}
          className="map-ask-toggle min-h-11 min-w-0 rounded-full bg-paper-cream px-3 text-base font-medium text-deep-teal"
        >
          {askVisible ? "Close Ask" : "Ask (optional)"}
        </button>
      </nav>

      <VoiceIntent
        intent={intent}
        onIntentChange={handleIntentChange}
        hidden={!askVisible}
        fallbackNotice={
          intent && data?.degraded
            ? sampleMode
              ? "This preview shows sample experiences; your request has not been ranked by AI."
              : "AI ranking is unavailable; showing nearby picks by score and distance."
            : undefined
        }
      />

      <ExperienceSheet
        sampleMode={selection?.kind === "nearby" && sampleMode}
        key={
          selection?.kind === "snapshot"
            ? `snap-${selection.experience.id}`
            : (selectedResult?.experience.id ?? "none")
        }
        result={
          selectedResult ??
          (selection?.kind === "snapshot"
            ? {
                experience: selection.experience,
                health: undefined,
                reason: undefined,
                walkingMinutes: undefined,
                fromFootprint: true,
              }
            : null)
        }
        onOpenChange={(open) => !open && setSelection(null)}
        onCheckin={handleCheckin}
      />

      {selection?.kind === "unavailable" && (
        <div
          role="status"
          className="absolute inset-x-4 top-20 z-30 mx-auto max-w-md rounded-xl bg-paper-cream/95 p-4 text-sm text-ink-warm shadow-lg"
        >
          That experience isn&apos;t available right now (id: {selection.experienceId}). It may have
          moved out of range — try another pick from the list.
          <button
            type="button"
            onClick={() => setSelection(null)}
            className="mt-2 block min-h-[44px] w-full rounded-full bg-deep-teal px-4 py-2 font-medium text-paper-cream"
          >
            Back to the map
          </button>
        </div>
      )}

      <NearbySheet
        mode={panel === "ask" ? "map" : panel}
        results={results}
        sampleMode={sampleMode}
        loading={isLoading || center === null}
        degraded={shown?.degraded === true}
        offline={!online}
        staleResults={isPlaceholderData || showingPrevious || (isError && results.length > 0)}
        selectedId={selection?.kind === "nearby" ? selection.experienceId : null}
        onSelect={handleSelect}
        error={
          isError
            ? results.length > 0
              ? "Could not refresh experiences. Showing the previous results; try again when you reconnect."
              : "Could not load experiences. Check your connection and try again."
            : undefined
        }
        widerArea={widerArea}
        onWiderAreaChange={setWiderArea}
        onRetry={() => {
          void refetch();
        }}
        onHighlight={setHighlightedId}
        onModeChange={showPanel}
      />
    </main>
  );
}

export default function Home() {
  return (
    <Suspense fallback={<MapLoading />}>
      <HomeInner />
    </Suspense>
  );
}
