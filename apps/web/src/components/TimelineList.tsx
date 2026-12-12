"use client";

import { useMemo } from "react";
import type { CompletionEntry } from "@solo-compass/data";
import { useCompletions } from "@/lib/use-completions";
import { categoryLabel } from "@/lib/category";

interface TimelineListProps {
  readonly onSelect?: (experienceId: string) => void;
}

export function TimelineList({ onSelect }: TimelineListProps) {
  const { data, isLoading, isError, isFetching, refetch } = useCompletions();
  const entries = data?.entries ?? [];
  const groups = useMemo(() => groupByRecency(entries), [entries]);

  if (isLoading && entries.length === 0) {
    return <EmptyState>Loading your footprint…</EmptyState>;
  }
  if (isError) {
    return (
      <div role="alert">
        <EmptyState>Could not load your footprint.</EmptyState>
        <button
          type="button"
          disabled={isFetching}
          onClick={() => {
            void refetch();
          }}
          className="mx-auto block min-h-[44px] rounded-full bg-deep-teal px-5 py-2 text-sm text-on-accent disabled:opacity-60"
        >
          {isFetching ? "Trying again…" : "Try again"}
        </button>
      </div>
    );
  }
  if (entries.length === 0) {
    return (
      <EmptyState>Your footprint will appear here after you mark experiences as done.</EmptyState>
    );
  }

  return (
    <div className="space-y-5">
      {groups.map(({ label, items }) => (
        <section key={label}>
          <h3 className="border-b border-border-default pb-2 text-base font-semibold text-ink-warm">
            {label}
            <span className="ml-1.5 font-normal tabular-nums text-ink-warm/80">
              · {items.length}
            </span>
          </h3>
          <ul className="divide-y divide-border-subtle">
            {items.map((e) => (
              <li key={`${e.experience.id}-${e.completedAt}`}>
                <TimelineCard entry={e} onSelect={onSelect} />
              </li>
            ))}
          </ul>
        </section>
      ))}
    </div>
  );
}

function TimelineCard({
  entry,
  onSelect,
}: {
  readonly entry: CompletionEntry;
  readonly onSelect?: (experienceId: string) => void;
}) {
  const exp = entry.experience;
  const completed = new Date(entry.completedAt);

  return (
    <button
      type="button"
      onClick={() => onSelect?.(exp.id)}
      className="group block min-h-11 w-full py-4 text-left hover:text-deep-teal"
    >
      <span className="flex flex-wrap items-baseline gap-x-3 gap-y-1 text-sm text-ink-warm/80">
        <span className="font-medium text-deep-teal">{categoryLabel[exp.category]}</span>
        <time dateTime={entry.completedAt}>{formatRelative(completed)}</time>
        {entry.rating !== null && (
          <span className="ml-auto tabular-nums">Rated {entry.rating}/5</span>
        )}
      </span>
      <span className="mt-1 block font-serif text-xl leading-snug text-ink-warm group-hover:underline">
        {exp.title}
      </span>
      <span className="mt-2 block text-sm text-ink-warm/80">{exp.oneLiner}</span>
      {entry.note && (
        <span className="mt-3 block border-l-2 border-accent-border pl-3 text-base italic text-ink-warm">
          {entry.note}
        </span>
      )}
    </button>
  );
}

function EmptyState({ children }: { readonly children: React.ReactNode }) {
  return (
    <div
      role="status"
      className="flex min-h-32 items-center justify-center px-4 py-6 text-center text-base text-ink-warm/80"
    >
      {children}
    </div>
  );
}

interface Group {
  readonly label: string;
  readonly items: readonly CompletionEntry[];
}

function groupByRecency(entries: readonly CompletionEntry[]): readonly Group[] {
  const now = new Date();
  const startOfToday = atMidnight(now);
  const startOfThisWeek = startOfIsoWeek(now);
  const startOfLastWeek = addDays(startOfThisWeek, -7);
  const startOfThisMonth = new Date(now.getFullYear(), now.getMonth(), 1);

  const today: CompletionEntry[] = [];
  const thisWeek: CompletionEntry[] = [];
  const lastWeek: CompletionEntry[] = [];
  const thisMonth: CompletionEntry[] = [];
  const earlier: CompletionEntry[] = [];

  for (const e of entries) {
    const t = new Date(e.completedAt);
    if (t >= startOfToday) today.push(e);
    else if (t >= startOfThisWeek) thisWeek.push(e);
    else if (t >= startOfLastWeek) lastWeek.push(e);
    else if (t >= startOfThisMonth) thisMonth.push(e);
    else earlier.push(e);
  }

  const groups: Group[] = [];
  if (today.length > 0) groups.push({ label: "Today", items: today });
  if (thisWeek.length > 0) groups.push({ label: "This week", items: thisWeek });
  if (lastWeek.length > 0) groups.push({ label: "Last week", items: lastWeek });
  if (thisMonth.length > 0) groups.push({ label: "Earlier this month", items: thisMonth });
  if (earlier.length > 0) groups.push({ label: "Earlier", items: earlier });
  return groups;
}

function atMidnight(d: Date): Date {
  return new Date(d.getFullYear(), d.getMonth(), d.getDate());
}

// ISO week: Monday is the first day. JS getDay(): Sun=0, Mon=1, ..., Sat=6.
function startOfIsoWeek(d: Date): Date {
  const midnight = atMidnight(d);
  const dow = midnight.getDay();
  const daysFromMonday = (dow + 6) % 7;
  return addDays(midnight, -daysFromMonday);
}

function addDays(d: Date, n: number): Date {
  const copy = new Date(d);
  copy.setDate(copy.getDate() + n);
  return copy;
}

function formatRelative(date: Date): string {
  const now = new Date();
  const diffMs = now.getTime() - date.getTime();
  const diffMin = Math.round(diffMs / 60_000);
  if (diffMin < 1) return "just now";
  if (diffMin < 60) return `${diffMin} min ago`;
  const diffHr = Math.round(diffMin / 60);
  if (diffHr < 24) return `${diffHr} hr ago`;
  const diffDays = Math.round(diffHr / 24);
  if (diffDays < 7) return `${diffDays}d ago`;
  return date.toLocaleDateString(undefined, { month: "short", day: "numeric" });
}
