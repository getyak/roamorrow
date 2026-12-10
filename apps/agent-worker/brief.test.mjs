import assert from "node:assert/strict";
import test from "node:test";
import { requestBody, runServer } from "./brief-test-support.mjs";

test("ranks projected public candidates and returns the canonical cafe ID", async (t) => {
  const request = await runServer(t, async (input) => {
    const prompt = JSON.stringify(input);
    assert.doesNotMatch(prompt, /place:[ab]|mapsURL|attribution|source|visits/);
    assert.equal(input.cafes[0].name, "甲咖啡馆");
    assert.equal(input.footprintCoverage, "partial");
    return JSON.stringify({ pick: input.cafes[1].pick });
  });
  const response = await request();
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { cafeId: "place:b" });
});

test("rejects a request with the wrong credentials before asking the model", async (t) => {
  const request = await runServer(t, () => assert.fail("unexpected model call"));
  assert.equal((await request(requestBody, "invalid")).status, 401);
});

test("rejects invalid evidence and unsupported private input", async (t) => {
  const request = await runServer(t, () => assert.fail("unexpected model call"));
  const input = { ...requestBody, privateCoordinates: [1, 2] };
  assert.equal((await request(input)).status, 400);
  const oversized = { ...requestBody, destination: "z".repeat(40_000) };
  assert.equal((await request(oversized)).status, 413);
});

test("rejects unknown selections and never reflects unverified model text", async (t) => {
  const request = await runServer(
    t,
    async () => '{"pick":999,"text":"It opens at 6:00"}',
  );
  const response = await request();
  assert.equal(response.status, 502);
  assert.doesNotMatch(await response.text(), /999|6:00/);
});

test("aborts timed-out work and returns a fallback response", async (t) => {
  let aborted = false;
  const request = await runServer(
    t,
    (_, signal) =>
      new Promise((_, reject) => {
        signal.addEventListener("abort", () => {
          aborted = true;
          reject(signal.reason);
        });
      }),
    { timeoutMs: 25 },
  );
  assert.equal((await request()).status, 504);
  assert.ok(aborted);
});
