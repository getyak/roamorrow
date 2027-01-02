import { Markup } from "telegraf";
import type { RankedExperience } from "@solo-compass/ai";
import type { Experience, TimeWindow } from "@solo-compass/core";

import { DEMO_EXPERIENCES } from "../demo-experiences.js";
import { escapeMarkdown as escape } from "./markdown.js";

export const OLD_CITY = "Start in the Old City";
export const oldCityPin = DEMO_EXPERIENCES.find(
  (exp) => exp.id === "exp_cmi_old_city_temple_chedis_walk",
)?.location.coordinates;

export const locationPrompt = [
  "Roamorrow · Chiang Mai",
  "",
  "Where would you like to start?",
  "Choose the Old City without sharing your location, or send a pin via Attach → Location.",
  "",
  "When you ask for ideas, the AI provider receives your starting point and request. /privacy",
].join("\n");

export const locationKeyboard = Markup.keyboard([
  [OLD_CITY],
  [Markup.button.locationRequest("Share my location")],
])
  .oneTime()
  .resize();

export const intentKeyboard = Markup.keyboard([
  ["Quiet coffee", "Local food"],
  ["A short walk", "An evening out"],
])
  .oneTime()
  .resize()
  .placeholder("What would you like to do?");

export function intentPrompt(fromOldCity: boolean): string {
  return [
    fromOldCity ? "Starting in Chiang Mai’s Old City" : "Starting from your pin",
    "",
    "What would you like to do? Pick an idea or tell me how much time you have.",
    "",
    "You can also send a 5–30 second voice note. OpenAI transcribes the audio.",
    fromOldCity
      ? "The AI provider receives your request and the public Old City pin. /privacy"
      : "The AI provider receives your request and the coordinates of your pin. /privacy",
  ].join("\n");
}

function duration(exp: Experience): string {
  const { min, max } = exp.durationMinutes;
  return min === max ? `${min} min` : `${min}–${max} min`;
}

function soloScore(exp: Experience): string {
  const label = exp.soloScore.basedOnCount === 0 ? "Sample solo score" : "Solo score";
  return `${label} ${exp.soloScore.overall}/10`;
}

const weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

function visitWindow(time: TimeWindow): string {
  const days = time.dayOfWeek?.map((d) => weekdays[d]).join(", ");
  const season = time.season?.map((m) => months[m - 1]).join(", ");
  const hour = (n: number) => `${String(n).padStart(2, "0")}:00`;
  const hours = `${hour(time.startHour)}–${hour(time.endHour)}`;
  return [season, days, hours, time.note].filter(Boolean).join(" · ");
}

// Telegram caps message length. Bound model output before escaping it, and
// never copy an entire request or voice transcript into the results.
function reasonFor({ reason, experience }: RankedExperience): string {
  const line = typeof reason === "string" ? reason.replace(/\s+/g, " ").trim() : "";
  return line && line.length <= 200 ? line : experience.oneLiner;
}

export function formatRanking(ranked: RankedExperience[], fromOldCity: boolean): string {
  const origin = fromOldCity ? "the Old City" : "your pin";
  const rows = ranked.map((item, index) => {
    const exp = item.experience;
    const walk = item.walkingMinutes === 0 ? "At the pin" : `≈ ${item.walkingMinutes} min walk`;
    return [
      `*${escape(`${index + 1}. ${exp.title}`)}*`,
      escape(`${walk} · ${duration(exp)} visit · ${soloScore(exp)}`),
      escape(reasonFor(item)),
    ].join("\n");
  });
  return [
    `*Chiang Mai · From ${origin}*\n_Unverified demo ideas · Walking times are estimates_`,
    ...rows,
    escape("Choose an idea for steps and a map, or send a new request."),
  ].join("\n\n");
}

export function ideaButtons(experiences: readonly Experience[]) {
  return Markup.inlineKeyboard(
    experiences.map((exp, i) => {
      const title = exp.title.length > 40 ? `${exp.title.slice(0, 37)}…` : exp.title;
      return Markup.button.callback(`${i + 1}. ${title}`, `detail:${exp.id}`);
    }),
    { columns: 1 },
  );
}

export function formatDetail(exp: Experience): string {
  const { placeNameLocal, placeNameRomanized, addressHint } = exp.location;
  const name = [placeNameRomanized, placeNameLocal].filter(Boolean).join(" · ");
  const lines = [
    `*${escape(exp.title)}*`,
    escape(`${duration(exp)} · ${soloScore(exp)}`),
    "_Unverified demo_",
    "",
    escape(exp.whyItMatters),
  ];
  if (name || addressHint) {
    lines.push("", "*Where*", ...[name, addressHint].filter(Boolean).map((s) => escape(s ?? "")));
  }
  if (exp.bestTimes.length) {
    lines.push("", "*Suggested local times*", ...exp.bestTimes.map((t) => escape(visitWindow(t))));
  }
  lines.push("", "*How to go*", ...exp.howTo.map((step) => escape(`${step.order}. ${step.text}`)));
  if (exp.realInconveniences.length) {
    lines.push("", "*Before you go*");
    for (const inc of exp.realInconveniences) {
      lines.push(`• _${escape(inc.category)}_ · ${escape(inc.text)}`);
    }
  }
  if (exp.soloScore.hint) lines.push("", "*Going solo*", escape(exp.soloScore.hint));
  if (exp.sources.length) {
    lines.push("", "*Sources*");
    for (const source of exp.sources) {
      lines.push(
        escape([source.attribution ?? source.type, source.url].filter(Boolean).join(" · ")),
      );
    }
  }
  return lines.join("\n");
}

export function detailButtons(exp: Experience) {
  return Markup.inlineKeyboard([
    [Markup.button.callback("Show on map", `map:${exp.id}`)],
    [
      Markup.button.callback("Did it (feedback)", `did:${exp.id}`),
      Markup.button.callback("Skip", `skip:${exp.id}`),
    ],
    [Markup.button.callback("Report an issue (feedback)", `report:${exp.id}`)],
  ]);
}
