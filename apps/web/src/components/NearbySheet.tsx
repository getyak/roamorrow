"use client";

import type { NearbyResult } from "@/app/api/experiences/nearby/route";
import { categoryLabel } from "@/lib/category";
import { healthColor, healthLabel } from "@/lib/health";
import { walkEstimate } from "@/lib/directions";
import { knownSoloScore } from "@/lib/solo-score-label";
import { TimelineList } from "@/components/TimelineList";

export type NearbyMode = "map" | "list" | "footprint";

interface NearbySheetProps {
  readonly mode: NearbyMode;
  readonly results: readonly NearbyResult[];
  readonly loading: boolean;
  readonly degraded: boolean;
  readonly sampleMode: boolean;
  readonly offline: boolean;
  /** True when results belong to an earlier request or are kept across a failed refresh. */
  readonly staleResults?: boolean;
  readonly selectedId: string | null;
  readonly onSelect: (id: string) => void;
  readonly onHighlight: (id: string | null) => void;
  readonly error?: string;
  readonly widerArea: boolean;
  readonly onWiderAreaChange: (wider: boolean) => void;
  readonly onRetry: () => void;
  readonly onModeChange: (mode: NearbyMode) => void;
}

/** The first cards are usable without knowing that a bottom sheet can be dragged. */
export function NearbySheet({
  mode,
  results,
  loading,
  degraded,
  sampleMode,
  offline,
  staleResults = false,
  selectedId,
  onSelect,
  onHighlight,
  onModeChange,
  error,
  widerArea,
  onWiderAreaChange,
  onRetry,
}: NearbySheetProps) {
  const expanded = mode !== "map";
  const footprint = mode === "footprint";
  const empty = !loading && !error && results.length === 0;
  const visible = expanded ? results : results.slice(0, 5);
  return (
    <section
      aria-label="Nearby experiences and footprint"
      className={`nearby-panel ${expanded ? "nearby-panel-expanded" : ""}`}
    >
      <header className="nearby-heading flex shrink-0 flex-wrap items-center justify-between gap-x-2 px-4 py-2">
        <div>
          <h1 className="font-serif text-xl font-medium text-ink-warm">
            {footprint ? "My footprint" : sampleMode ? "Sample experiences" : "Things to do here"}
          </h1>
          {!footprint && results.length > 0 && (
            <p className="text-sm text-ink-warm/80">
              {sampleMode ? "Preview sample · not live data" : "Availability is not live."}
            </p>
          )}
        </div>
        <button
          type="button"
          id="nearby-toggle"
          aria-expanded={expanded}
          aria-controls="nearby-panel-content"
          className="min-h-11 rounded-full bg-accent-soft px-4 text-base font-medium text-deep-teal hover:underline"
          onClick={() => onModeChange(expanded ? "map" : "list")}
        >
          {expanded ? "Back to map" : "See list"}
        </button>
      </header>
      <div
        id="nearby-panel-content"
        className="nearby-content min-h-0 overflow-y-auto overscroll-contain px-4 pb-4"
      >
        <div className="nearby-description flex flex-wrap items-center justify-between gap-x-3 py-2 text-sm text-ink-warm/80">
          <p>
            {footprint
              ? "Your saved visits"
              : results.length > 0
                ? "Choose a card for details and directions."
                : "Nearby experiences"}
          </p>
          <button
            type="button"
            aria-pressed={footprint}
            className="min-h-11 rounded-full px-2 text-deep-teal underline underline-offset-4"
            onClick={() => onModeChange(footprint ? "list" : "footprint")}
            hidden={!expanded}
          >
            {footprint ? "Nearby experiences" : "My footprint"}
          </button>
        </div>
        {!footprint && (
          <>
            {(widerArea || (empty && !offline)) && (
              <div className="mt-2 flex flex-wrap items-center gap-x-4 gap-y-1 text-base text-ink-warm">
                <p role="status">
                  {widerArea && <span className="mr-2 font-medium">Within 5 km</span>}
                  {empty && !offline && <span>No experiences found in this area.</span>}
                </p>
                <button
                  type="button"
                  onClick={() => onWiderAreaChange(!widerArea)}
                  className="min-h-11 rounded-full bg-accent-soft px-4 py-2 font-medium text-deep-teal hover:underline"
                >
                  {widerArea ? "Back to 1.5 km" : "Search within 5 km"}
                </button>
              </div>
            )}
            {offline && (
              <p role="status" className="mb-3 text-base text-ink-warm">
                {results.length === 0
                  ? "You are offline, and no results are saved for this request yet. Reconnect to load experiences."
                  : staleResults
                    ? "You are offline. Showing the previous results; your latest request will run when you reconnect."
                    : "You are offline. Showing what already loaded; reconnect to refresh."}
              </p>
            )}
            {error && (
              <div role="alert" className="mb-3 text-base text-ink-warm">
                <p>{error}</p>
                <Retry onRetry={onRetry} />
              </div>
            )}
            {loading && (
              <p role="status" className="py-3 text-base text-ink-warm">
                Loading experiences…
              </p>
            )}
            {empty && !offline && (
              <div className="mt-1 text-base text-ink-warm">
                <p className="mt-1 text-ink-warm/80">
                  Try another search or use your location to look nearby.
                </p>
                <Retry onRetry={onRetry} secondary />
              </div>
            )}
            {degraded && !sampleMode && (
              <p className="mb-3 text-sm text-ink-warm/80">
                AI ranking is unavailable. These choices use existing scores and distance.
              </p>
            )}
            {visible.length > 0 && (
              <ul
                className="nearby-choices"
                aria-label="Experience choices"
                onKeyDown={(event) => {
                  if (event.altKey || event.metaKey || event.ctrlKey || event.shiftKey) return;
                  const previous = expanded ? "ArrowUp" : "ArrowLeft";
                  const next = expanded ? "ArrowDown" : "ArrowRight";
                  if (![previous, next, "Home", "End"].includes(event.key)) return;
                  const choices = Array.from(
                    event.currentTarget.querySelectorAll<HTMLButtonElement>(
                      "[data-experience-card]",
                    ),
                  );
                  const index = choices.findIndex((card) => card === event.target);
                  if (index < 0) return;
                  event.preventDefault();
                  const target =
                    event.key === "Home"
                      ? 0
                      : event.key === "End"
                        ? choices.length - 1
                        : index + (event.key === next ? 1 : -1);
                  choices[target]?.focus();
                }}
              >
                {visible.map((result) => (
                  <li key={result.experience.id}>
                    <NearbyCard
                      result={result}
                      selected={result.experience.id === selectedId}
                      onSelect={onSelect}
                      onHighlight={onHighlight}
                      sampleMode={sampleMode}
                    />
                  </li>
                ))}
              </ul>
            )}
            {!expanded && results.length > 5 && (
              <p className="nearby-footnote pt-3 text-sm text-ink-warm/80">
                Showing 5 of {results.length} experiences. Open the list for more.
              </p>
            )}
            {results.length > 0 && (
              <p className="nearby-footnote pt-3 text-sm text-ink-warm/80">
                Check the best times and sources before you go. Availability is not live.
              </p>
            )}
          </>
        )}
        {footprint && <TimelineList onSelect={onSelect} />}
      </div>
    </section>
  );
}

function Retry({
  onRetry,
  secondary,
}: {
  readonly onRetry: () => void;
  readonly secondary?: boolean;
}) {
  return (
    <button
      type="button"
      onClick={onRetry}
      className={
        secondary
          ? "min-h-11 text-deep-teal underline underline-offset-4"
          : "mt-3 min-h-11 rounded-full bg-accent-interactive px-5 py-2 font-medium text-on-accent"
      }
    >
      Try again
    </button>
  );
}

function NearbyCard({
  result,
  selected,
  onSelect,
  onHighlight,
  sampleMode,
}: {
  readonly result: NearbyResult;
  readonly selected: boolean;
  readonly onHighlight: (id: string | null) => void;
  readonly onSelect: (id: string) => void;
  readonly sampleMode: boolean;
}) {
  const exp = result.experience;
  const location = exp.location;
  const place =
    location.placeNameRomanized ||
    location.placeNameLocal ||
    location.addressHint ||
    location.cityCode;
  const score = knownSoloScore(exp.soloScore);
  return (
    <button
      type="button"
      data-experience-card={exp.id}
      onClick={() => onSelect(exp.id)}
      onFocus={() => onHighlight(exp.id)}
      onBlur={() => onHighlight(null)}
      onMouseEnter={() => onHighlight(exp.id)}
      onMouseLeave={() => onHighlight(null)}
      aria-pressed={selected}
      className={`nearby-card w-full text-left ${selected ? "nearby-card-selected" : ""}`}
    >
      <span className="block text-sm text-ink-warm/80">
        <span className="font-semibold text-deep-teal">{categoryLabel[exp.category]}</span> ·{" "}
        {place}
      </span>
      <span className="nearby-card-title mt-1 block font-serif text-xl font-medium leading-snug text-ink-warm">
        {exp.title}
      </span>
      <span className="mt-2 block text-sm text-ink-warm/80">
        {walkEstimate(result.walkingMinutes)}
      </span>
      <span className="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 text-sm text-ink-warm/80">
        <span>
          {score !== null
            ? sampleMode
              ? `Sample score ${score}/10`
              : `Solo score ${score}/10`
            : "Solo score not rated"}
        </span>
        {sampleMode ? (
          <span>Unverified sample</span>
        ) : (
          <span className="inline-flex items-center gap-1.5">
            <span
              className="h-2 w-2 rounded-full"
              style={{ backgroundColor: healthColor[result.health] }}
              aria-hidden="true"
            />
            {healthLabel[result.health]}
          </span>
        )}
      </span>
      <span className="nearby-card-action mt-2 flex items-center gap-2 text-base font-medium text-deep-teal">
        Details &amp; directions
        <svg
          aria-hidden="true"
          width="18"
          height="18"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.5"
        >
          <path d="M4 12h16m-6-6 6 6-6 6" />
        </svg>
      </span>
    </button>
  );
}
