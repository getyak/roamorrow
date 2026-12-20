import { agentModel } from "./agent-model.mjs";

export const deepSeekModel = "deepseek-flash";

// Both routes terminate at a worker-owned, single-attempt relay. Only its
// temporary credential is passed to the DSH child.
export function dshModelRoute(provider, origin, { responses = false } = {}) {
  const url = new URL(origin);
  if (
    url.origin !== origin ||
    url.hostname !== "127.0.0.1" ||
    url.protocol !== "http:" ||
    !url.port
  ) {
    throw new Error("Expected a loopback model relay");
  }
  switch (provider) {
    case "deepseek":
      return {
        provider: "deepseek-official",
        model: deepSeekModel,
        credential: "DEEPSEEK_API_KEY",
        patches: [
          {
            id: "llm-deepseek",
            config: { baseURL: origin, apiKeyEnv: "DEEPSEEK_API_KEY", thinking: "disabled" },
          },
        ],
      };
    case "openai":
      return {
        provider: "roamorrow-openai",
        model: agentModel,
        credential: "ROAMORROW_MODEL_RELAY_TOKEN",
        patches: [
          { id: "llm-deepseek", disabled: true },
          {
            insert: [
              {
                id: "model-openai",
                name: "@deepseek-ai/dsh-llm-pi-ai",
                config: {
                  providers: {
                    "roamorrow-openai": {
                      api: responses ? "openai-responses" : "openai-completions",
                      apiKeyEnv: "ROAMORROW_MODEL_RELAY_TOKEN",
                      baseURL: origin + "/v1",
                      models: [{ id: agentModel, name: agentModel }],
                      retryPolicy: { mode: "normal", maxRetries: 0 },
                    },
                  },
                },
              },
            ],
          },
        ],
      };
    default:
      throw new Error("Unsupported DSH model route");
  }
}
