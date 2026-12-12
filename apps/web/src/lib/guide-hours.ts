/** The guide stores individual local hours. A gap is not a recommended visit time. */
export function formatGuideHours(hours: readonly number[]): string | null {
  const unique = [...new Set(hours.filter((h) => Number.isInteger(h) && h >= 0 && h < 24))];
  unique.sort((a, b) => a - b);
  const windows: { start: number; end: number }[] = [];
  for (const hour of unique) {
    const last = windows.at(-1);
    if (last?.end === hour) last.end = hour + 1;
    else windows.push({ start: hour, end: hour + 1 });
  }
  if (!windows.length) return null;
  const time = (hour: number) => `${String(hour).padStart(2, "0")}:00`;
  return windows.map(({ start, end }) => `${time(start)}–${time(end)}`).join(" · ");
}
