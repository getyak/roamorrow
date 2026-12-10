import { once } from "node:events";
import { createBriefServer } from "./server.mjs";

const token = "synthetic-test-token-32-chars-long";
export const requestBody = {
  localDate: "2026-11-29",
  timeZone: "Asia/Shanghai",
  destination: "黄浦",
  footprintCoverage: "partial",
  visitCount: 1,
  cafes: [
    {
      id: "place:a",
      name: "甲咖啡馆",
      source: "fixture",
      attributionURL: "https://example.invalid/attribution",
    },
    { id: "place:b", name: "乙咖啡馆", source: "fixture" },
  ],
};

export async function runServer(t, select, options = {}) {
  const server = createBriefServer({ token, select, ...options });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(async () => {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
  });
  const baseURL = "http://127.0.0.1:" + server.address().port;
  return (input = requestBody, authorization = token) =>
    fetch(baseURL + "/v1/brief-suggestions", {
      method: "POST",
      headers: {
        Authorization: "Bearer " + authorization,
        "Content-Type": "application/json",
      },
      body: JSON.stringify(input),
    });
}
