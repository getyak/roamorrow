import { describe, expect, it } from "vitest";
import { formatGuideHours } from "./guide-hours";

describe("guide visit times", () => {
  it("keeps a midday gap between the two suggested times", () => {
    expect(formatGuideHours([10, 11, 16, 17])).toBe("10:00–12:00 · 16:00–18:00");
  });

  it("preserves local day boundaries and the original list", () => {
    const hours = Object.freeze([23, 0, 7, 8, 7]);
    expect(formatGuideHours(hours)).toBe("00:00–01:00 · 07:00–09:00 · 23:00–24:00");
  });

  it("does not invent a window for missing or invalid hours", () => {
    expect(formatGuideHours([])).toBeNull();
    expect(formatGuideHours([-1, 2.5, Number.NaN, 24])).toBeNull();
  });
});
