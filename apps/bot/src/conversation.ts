import { Markup, type Context, type Telegraf } from "telegraf";
import type { RankExperiencesInput, RankExperiencesResult } from "@solo-compass/ai";
import type { Coordinates } from "@solo-compass/core";

import { DEMO_EXPERIENCES } from "./demo-experiences.js";
import { getSession, isPending, resetSession } from "./session.js";
import { optIn, optOut, isOptedOut, type track } from "./lib/analytics.js";
import {
  OLD_CITY,
  oldCityPin,
  locationPrompt,
  locationKeyboard,
  intentPrompt,
  intentKeyboard,
  formatRanking,
  formatDetail,
  ideaButtons,
  detailButtons,
} from "./lib/guide.js";

const VOICE_MIN_SECONDS = 5;
const VOICE_MAX_SECONDS = 30;

interface Services {
  rank(input: RankExperiencesInput): Promise<RankExperiencesResult>;
  transcribe(fileUrl: string): Promise<string>;
  track: typeof track;
  reportError(stage: "transcribe" | "rank"): void;
}

async function chooseOrigin(
  ctx: Context,
  userId: number,
  point: Coordinates,
  fromOldCity: boolean,
) {
  resetSession(userId);
  const session = getSession(userId);
  session.location = point;
  session.fromOldCity = fromOldCity;
  await ctx.reply(intentPrompt(fromOldCity), intentKeyboard);
}

export function registerGuide(bot: Telegraf, services: Services) {
  const { track } = services;

  // Telegraf's default error handler logs the entire incoming update. Even
  // a failed reply can expose coordinates, a private message, or the bot URL.
  bot.catch(() => {
    console.error("Bot operation failed", { stage: "update" });
  });

  // A user ID can occur in a private chat and many groups. Never reuse a
  // private pin, request location, or process ambient group chat as an intent.
  bot.use(async (ctx, next) => {
    if (ctx.chat?.type === "private") return next();
    if (ctx.callbackQuery) {
      await ctx.answerCbQuery("Open Roamorrow privately to explore.");
    } else if (ctx.message && "text" in ctx.message) {
      const command = /^\/(start|nearby|help|privacy|reset|optout|optin)(?:@(\w+))?(?:\s|$)/i.exec(
        ctx.message.text,
      );
      if (!command || (command[2] && command[2].toLowerCase() !== ctx.me.toLowerCase())) return;
      await ctx.reply(
        "Explore Chiang Mai in a private chat so your starting point stays private.",
        Markup.inlineKeyboard([
          Markup.button.url("Open Roamorrow", `https://t.me/${ctx.me}?start=nearby`),
        ]),
      );
    }
  });

  bot.start(async (ctx) => {
    resetSession(ctx.from.id);
    await ctx.reply(locationPrompt, locationKeyboard);
    await track(ctx.from.id, "session_start");
  });

  bot.command("reset", async (ctx) => {
    resetSession(ctx.from.id);
    await ctx.reply(
      "Starting point and suggestions cleared from this session. Use /nearby to start again.",
      Markup.removeKeyboard(),
    );
  });

  bot.command("privacy", async (ctx) => {
    await ctx.reply(
      [
        "Privacy",
        "",
        "Your Telegram ID links your starting point and latest suggestion IDs in memory. /reset clears these, but leaves Telegram, server and provider records unchanged.",
        "",
        "OpenAI transcribes voice notes. The AI provider receives your request and starting coordinates for recommendations. Choose the Old City to use a public pin instead.",
        "",
        "Product analytics use a salted hash of your ID. /optout clears this session and turns off analytics for this account; the choice is saved across restarts. /optin turns analytics back on.",
        "",
        "Deletion requests · privacy@roamorrow.com",
        "https://roamorrow.com/privacy/policy",
      ].join("\n"),
      { link_preview_options: { is_disabled: true } },
    );
  });

  bot.command("optout", async (ctx) => {
    const id = ctx.from.id;
    const first = !isOptedOut(id);
    const saved = optOut(id);
    resetSession(id);
    await ctx.reply(
      saved
        ? "Session cleared. Product analytics are off for this account (saved across restarts). You can still use /nearby."
        : "Session cleared. Product analytics are off for now, but the preference could not be saved. Send /optout again after the bot restarts.",
      Markup.removeKeyboard(),
    );
    if (first) await track(id, "opted_out");
  });

  bot.command("optin", async (ctx) => {
    const id = ctx.from.id;
    const wasOptedOut = isOptedOut(id);
    const saved = optIn(id);
    if (!saved) {
      await ctx.reply(
        wasOptedOut
          ? "Product analytics could not be re-enabled right now. Try /optin again later."
          : "Product analytics are already on, but this preference could not be saved. Try /optin again later.",
      );
      return;
    }
    await ctx.reply(
      wasOptedOut
        ? "Product analytics are on again for this account."
        : "Product analytics are already on for this account.",
    );
  });

  bot.command("nearby", async (ctx) => {
    const session = getSession(ctx.from.id);
    if (!session.location) {
      await ctx.reply(locationPrompt, locationKeyboard);
      return;
    }
    await ctx.reply(intentPrompt(!!session.fromOldCity), intentKeyboard);
  });

  bot.on("location", async (ctx) => {
    const { latitude, longitude } = ctx.message.location;
    await chooseOrigin(ctx, ctx.from.id, [longitude, latitude], false);
  });

  bot.on("voice", async (ctx) => {
    const id = ctx.from.id;
    const session = getSession(id);
    if (!session.location) {
      await ctx.reply(locationPrompt, locationKeyboard);
      return;
    }
    const { duration, file_id } = ctx.message.voice;
    if (duration < VOICE_MIN_SECONDS || duration > VOICE_MAX_SECONDS) {
      await ctx.reply(
        `Please send a ${VOICE_MIN_SECONDS}–${VOICE_MAX_SECONDS} second voice note, type a request or pick an idea.`,
        intentKeyboard,
      );
      return;
    }
    const pending = Symbol();
    session.pending = pending;
    let transcript: string;
    try {
      await ctx.sendChatAction("typing");
      const link = await ctx.telegram.getFileLink(file_id);
      if (!isPending(id, pending)) return;
      transcript = await services.transcribe(link.toString());
    } catch {
      services.reportError("transcribe");
      if (isPending(id, pending)) {
        await ctx.reply(
          "I couldn’t transcribe that note. Try again, type a request or pick an idea.",
          intentKeyboard,
        );
      }
      return;
    }
    if (!isPending(id, pending)) return;
    if (!transcript) {
      await ctx.reply(
        "I couldn’t hear any words. Try a quieter spot or type what you’d like to do.",
        intentKeyboard,
      );
      return;
    }
    await handleIntent(ctx, id, transcript);
  });

  bot.on("text", async (ctx) => {
    const id = ctx.from.id;
    const text = ctx.message.text.trim();
    if (text.startsWith("/")) {
      await ctx.reply(
        "Explore with /nearby, clear this session with /reset or read /privacy. Use /optout to turn off analytics and /optin to turn it back on.",
      );
      return;
    }
    if (text === OLD_CITY && oldCityPin) {
      await chooseOrigin(ctx, id, oldCityPin, true);
      return;
    }
    await handleIntent(ctx, id, text);
  });

  bot.on("callback_query", async (ctx) => {
    const data = "data" in ctx.callbackQuery ? ctx.callbackQuery.data : "";
    const [action, expId] = data.split(":");
    const exp = DEMO_EXPERIENCES.find((e) => e.id === expId);
    if (!exp || !action || data !== `${action}:${exp.id}`) {
      await ctx.answerCbQuery("That idea is no longer available. Try /nearby.");
      return;
    }
    const id = ctx.from.id;
    if (action === "map") {
      await ctx.answerCbQuery("Approximate demo pin. Check the destination before going.");
      const [longitude, latitude] = exp.location.coordinates;
      await ctx.sendLocation(latitude, longitude);
      return;
    }
    if (action === "detail") {
      await ctx.answerCbQuery();
      await ctx.reply(formatDetail(exp), {
        parse_mode: "MarkdownV2",
        link_preview_options: { is_disabled: true },
        ...detailButtons(exp),
      });
      await track(id, "experience_opened", { experience_id: exp.id });
      return;
    }
    if (action !== "did" && action !== "skip" && action !== "report") {
      await ctx.answerCbQuery();
      return;
    }
    const feedback = {
      did: [
        "experience_completed",
        "Feedback only — this demo bot does not save a visit record. Try /nearby for another idea.",
      ],
      skip: ["experience_skipped", "Skipped. Send a new request any time."],
      report: [
        "experience_reported",
        "Thanks — this demo bot records reports as feedback only; no case is opened.",
      ],
    } as const;
    const [event, message] = feedback[action];
    await ctx.answerCbQuery(
      isOptedOut(id) && action !== "skip" ? "Analytics are off. No feedback was sent." : message,
    );
    if (action === "skip") {
      const session = getSession(id);
      if (session.lastRankedIds?.includes(exp.id)) {
        session.lastRankedIds = session.lastRankedIds.filter((savedId) => savedId !== exp.id);
        const others = session.lastRankedIds.flatMap((savedId) =>
          DEMO_EXPERIENCES.filter((entry) => entry.id === savedId),
        );
        if (others.length) {
          await ctx.reply("Other ideas from this search", ideaButtons(others));
        } else {
          await ctx.reply("Try a different plan from the same starting point.", intentKeyboard);
        }
      }
    }
    await track(id, event, { experience_id: exp.id });
  });

  async function handleIntent(ctx: Context, userId: number, intent: string) {
    const session = getSession(userId);
    if (!session.location) {
      await ctx.reply(
        "Choose the Old City or send a Chiang Mai pin via Attach → Location. Place names aren’t supported. /privacy",
        locationKeyboard,
      );
      return;
    }
    const pending = Symbol();
    session.pending = pending;
    await ctx.sendChatAction("typing");
    await track(userId, "intent_submitted");
    if (!isPending(userId, pending)) return;

    let result;
    try {
      result = await services.rank({
        userLocation: session.location,
        userIntent: intent,
        availableExperiences: [...DEMO_EXPERIENCES],
        currentHour: (new Date().getUTCHours() + 7) % 24, // Chiang Mai
      });
    } catch {
      services.reportError("rank");
      if (isPending(userId, pending)) {
        await ctx.reply(
          "I couldn’t get suggestions. Your starting point is still set. Send your request again or pick an idea.",
          intentKeyboard,
        );
      }
      return;
    }

    if (!isPending(userId, pending)) return;
    const ranked = result.ranked.filter(
      (r, i, all) => all.findIndex((item) => item.experience.id === r.experience.id) === i,
    );
    session.lastRankedIds = ranked.map((r) => r.experience.id);
    if (!ranked.length) {
      await ctx.reply(
        "No match in the Chiang Mai demo. Try another idea or send a different pin.",
        intentKeyboard,
      );
      return;
    }
    await ctx.reply(formatRanking(ranked, !!session.fromOldCity), {
      parse_mode: "MarkdownV2",
      link_preview_options: { is_disabled: true },
      ...ideaButtons(ranked.map((r) => r.experience)),
    });
    await track(userId, "recommendations_shown", { count: ranked.length });
  }
}
