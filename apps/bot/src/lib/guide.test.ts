import assert from "node:assert/strict";
import test from "node:test";
import { Context, Telegraf, type Telegram } from "telegraf";
import type { RankExperiencesInput, RankedExperience } from "@solo-compass/ai";

import { registerGuide } from "../conversation.js";
import { DEMO_EXPERIENCES } from "../demo-experiences.js";
import { resetSession } from "../session.js";
import {
  OLD_CITY,
  detailButtons,
  formatDetail,
  formatRanking,
  ideaButtons,
  oldCityPin,
} from "./guide.js";

const ideas: RankedExperience[] = DEMO_EXPERIENCES.slice(0, 3).map((experience) => ({
  experience,
  reason: "Quiet (usually).",
  score: 90,
  walkingMinutes: 12,
}));

test("all demo cards have actionable buttons, source, visit time and escaped MarkdownV2", () => {
  for (const experience of DEMO_EXPERIENCES) {
    const card = formatDetail(experience);
    assert.ok(card.length <= 4096);
    assert.match(card, /Unverified demo/);
    assert.match(card, /Sample solo score/);
    assert.ok(
      !card.replaceAll("\\", "").includes(experience.confidence.lastVerifiedAt.slice(0, 10)),
    );
    assert.match(card, /demo seed/);
    assert.match(card, /Suggested local times/);
    assert.match(card, /Before you go/);
    assert.doesNotMatch(card, /(?<!\\)[.!()\[\]+\-=|{}#>~`]/);
    for (const markup of [detailButtons(experience), ideaButtons([experience])]) {
      for (const button of markup.reply_markup.inline_keyboard.flat()) {
        assert.ok("callback_data" in button);
        assert.ok(Buffer.byteLength(button.callback_data) <= 64);
      }
    }
  }
  const saturday = DEMO_EXPERIENCES.find((exp) => exp.id.endsWith("saturday_walking_street"));
  assert.ok(saturday);
  assert.match(formatDetail(saturday), /Sat · 17:00–21:00/);
});

test("results escape reasons and fall back to seed text for excessive model output", () => {
  const text = formatRanking(ideas, false);
  assert.match(text, /From your pin/);
  assert.equal(text.match(/Sample solo score/g)?.length, ideas.length);
  assert.ok(text.includes("Quiet \\(usually\\)\\."));
  assert.doesNotMatch(text, /(?<!\\)[.!()\[\]+\-=|{}#>~`]/);
  const noisy = formatRanking(
    ideas.map((idea) => ({ ...idea, reason: "!".repeat(5000) })),
    true,
  );
  assert.match(noisy, /Old City/);
  assert.ok(noisy.length < 4096);
});

function conversation(id: number, overrides: Partial<Parameters<typeof registerGuide>[1]> = {}) {
  resetSession(id);
  const bot = new Telegraf("offline");
  const requests: RankExperiencesInput[] = [];
  const replies: string[] = [];
  const acknowledgements: string[] = [];
  const pins: number[][] = [];
  const events: string[] = [];
  registerGuide(bot, {
    rank: async (input) => {
      requests.push(input);
      return { ranked: ideas };
    },
    transcribe: async () => "private transcript",
    track: async (_id, event) => {
      events.push(event);
    },
    reportError: () => {},
    ...overrides,
  });

  // Run the real Telegraf middleware with a transport that cannot reach Telegram.
  const transport = {
    sendMessage: (_chat: number, message: string) => replies.push(message),
    sendChatAction: () => true,
    sendLocation: (_chat: number, lat: number, lon: number) => pins.push([lat, lon]),
    answerCbQuery: (_query: string, message: string) => acknowledgements.push(message),
    getFileLink: () => new URL("https://example.invalid/voice"),
  } as unknown as Telegram;
  const me = {
    id: 123,
    first_name: "Guide",
    username: "GuideBot",
    is_bot: true,
    can_join_groups: true,
    can_read_all_group_messages: false,
    supports_inline_queries: false,
  } as const;
  bot.botInfo = me;
  const from = { id, is_bot: false, first_name: "Traveler" };
  async function send(payload: object, group = false) {
    const chat = group
      ? { id: -1, type: "group", title: "Test" }
      : { id, type: "private", first_name: "Test" };
    const message = { message_id: 1, date: 0, from, chat };
    const update =
      "data" in payload
        ? { callback_query: { id: "tap", chat_instance: "1", message, from, ...payload } }
        : { message: { ...message, ...payload } };
    const ctx = new Context({ update_id: 1, ...update } as Context["update"], transport, me);
    await bot.middleware()(ctx, async () => {});
  }
  const command = (text: string) =>
    send({ text, entities: [{ type: "bot_command", offset: 0, length: text.length }] });
  return { bot, send, command, requests, replies, acknowledgements, pins, events };
}

test("a public starting point works without location access, and detail opens a destination pin", async () => {
  const { command, send, requests, replies, pins, events } = conversation(1);
  await command("/start");
  assert.match(replies.at(-1)!, /without sharing/);
  await send({ text: OLD_CITY });
  await send({ text: "coffee" });
  assert.ok(oldCityPin);
  assert.deepEqual(requests[0]?.userLocation, oldCityPin);
  assert.match(replies.at(-1)!, /From the Old City/);
  const experience = ideas[0]!.experience;
  await send({ data: `detail:${experience.id}` });
  assert.equal(replies.at(-1), formatDetail(experience));
  await send({ data: `map:${experience.id}` });
  assert.deepEqual(pins[0], [...experience.location.coordinates].reverse());
  await send({ data: `skip:${experience.id}` });
  assert.match(replies.at(-1)!, /Other ideas/);
  await send({ data: "report:unknown" });
  assert.ok(!events.includes("experience_reported"));
});

test("private voice notes respect duration limits, group boundaries, transcript privacy and reset", async () => {
  const { send, command, requests, replies } = conversation(2);
  await send({ location: { longitude: 98.97, latitude: 18.77 } });
  assert.match(replies.at(-1)!, /AI provider receives your request and the coordinates/);
  assert.equal(requests.length, 0);
  await send({ text: "ambient conversation" }, true);
  const voice = (duration: number) =>
    send({ voice: { file_id: "voice", file_unique_id: "sample", duration } });
  await voice(4);
  await voice(31);
  assert.equal(requests.length, 0);
  await voice(5);
  assert.deepEqual(requests[0]?.userLocation, [98.97, 18.77]);
  assert.equal(requests[0]?.userIntent, "private transcript");
  assert.doesNotMatch(replies.join(" "), /private transcript/);
  await command("/reset");
  await voice(30);
  assert.equal(requests.length, 1);
  assert.match(replies.at(-1)!, /starting point/);
});

test("empty and failed rankings let the traveler try again with the same origin", async () => {
  let attempts = 0;
  const { send, replies } = conversation(3, {
    rank: async () => {
      if (++attempts === 1) throw new Error("offline");
      return { ranked: [] };
    },
  });
  await send({ text: OLD_CITY });
  await send({ text: "food" });
  assert.match(replies.at(-1)!, /starting point is still set/);
  await send({ text: "food" });
  assert.match(replies.at(-1)!, /No match/);
});

test("reset during ranking suppresses a late reply", async () => {
  let started!: () => void;
  let finish!: () => void;
  const ready = new Promise<void>((resolve) => {
    started = resolve;
  });
  const pending = new Promise<void>((resolve) => {
    finish = resolve;
  });
  const { send, command, replies } = conversation(4, {
    rank: async () => {
      started();
      await pending;
      return { ranked: ideas };
    },
  });
  await send({ text: OLD_CITY });
  const request = send({ text: "coffee" });
  await ready;
  await command("/reset");
  finish();
  await request;
  assert.match(replies.at(-1)!, /cleared/);
});

test("failed replies log only a fixed stage, never an update or provider error", async (t) => {
  const { bot } = conversation(921567);
  const logs: unknown[][] = [];
  t.mock.method(console, "error", (...args: unknown[]) => {
    logs.push(args);
  });
  bot.context.reply = async () => {
    throw new Error("sensitive Telegram URL, account, or transcript");
  };
  const message = {
    message_id: 1,
    date: 0,
    from: { id: 921567, is_bot: false, first_name: "Private traveler" },
    chat: { id: 921567, type: "private", first_name: "Private traveler" },
  } as const;
  await bot.handleUpdate({
    update_id: 1,
    message: { ...message, text: "private message" },
  });
  await bot.handleUpdate({
    update_id: 2,
    message: { ...message, location: { latitude: 18.7723, longitude: 98.9723 } },
  });
  assert.deepEqual(logs, [
    ["Bot operation failed", { stage: "update" }],
    ["Bot operation failed", { stage: "update" }],
  ]);
});
