/**
 * The deployed web, bot and city callers use their own service credential to
 * generate text through the Roamorrow Harness. The client must stay undefined
 * when nothing is configured and must refuse every ambiguous configuration
 * instead of silently falling back to a direct provider call.
 */

import { describe, it, expect, afterEach } from "vitest";
import { createHostedHarnessClient } from "../client";

const TOKEN = "a".repeat(64);

describe("hosted harness service client", () => {
  afterEach(() => {
    delete process.env["ROAMORROW_MODEL_ORIGIN"];
    delete process.env["ROAMORROW_MODEL_SERVICE"];
    delete process.env["ROAMORROW_MODEL_TOKEN"];
  });

  it("stays undefined when no hosted model service is configured", () => {
    expect(createHostedHarnessClient()).toBeUndefined();
  });

  it("refuses insecure or ambiguous configuration", () => {
    const cases = [
      { origin: "http://roamorrow.example", service: "web", token: TOKEN },
      { origin: "https://user:secret@roamorrow.example", service: "web", token: TOKEN },
      { origin: "https://roamorrow.example/v1", service: "web", token: TOKEN },
      { origin: "https://roamorrow.example", service: "mobile", token: TOKEN },
      { origin: "https://roamorrow.example", service: "web", token: "too-short" },
      { origin: "", service: "web", token: TOKEN },
      { origin: "https://roamorrow.example", service: "", token: TOKEN },
      { origin: "https://roamorrow.example", service: "web", token: "" },
    ];
    for (const config of cases) {
      process.env["ROAMORROW_MODEL_ORIGIN"] = config.origin;
      process.env["ROAMORROW_MODEL_SERVICE"] = config.service;
      process.env["ROAMORROW_MODEL_TOKEN"] = config.token;
      expect(() => createHostedHarnessClient()).toThrow();
    }
  });

  it("points the SDK at the service-scoped harness route", () => {
    process.env["ROAMORROW_MODEL_ORIGIN"] = "https://roamorrow.example";
    process.env["ROAMORROW_MODEL_SERVICE"] = "bot";
    process.env["ROAMORROW_MODEL_TOKEN"] = TOKEN;

    const client = createHostedHarnessClient();
    expect(client?.baseURL).toBe("https://roamorrow.example/v1/harness/service-model/bot");
    expect(client?.apiKey).toBe(TOKEN);
  });
});
