// A Pi extension that registers the `inference-gateway` provider, an OpenAI-compatible service
// that answers chat completions. PiRuntimeAdapter loads it with `-e` only for a session whose
// model is `inference-gateway/<id>`, and sets these variables (see PiInferenceGateway).
//
// An extension rather than an entry in Pi's models.json: that file is shared by every session on
// the host and may hold an operator's own providers.
export default function (pi) {
  const baseUrl = process.env.INFERENCE_GATEWAY_BASE_URL;
  const declared = process.env.ZIMMER_PI_GATEWAY_MODEL;
  if (!baseUrl || !declared) return;
  // { id, contextWindow, maxTokens, input }
  const model = JSON.parse(declared);

  pi.registerProvider("inference-gateway", {
    name: "Inference gateway",
    baseUrl,
    // Pi resolves the name from its environment on each request. The value is never written here.
    apiKey: "$INFERENCE_GATEWAY_API_KEY",
    api: "openai-completions",
    models: [
      {
        ...model,
        name: model.id,
        reasoning: false,
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        // Left alone, Pi sends an unknown provider the fields OpenAI's own API takes, and a
        // compatible service may refuse them.
        compat: {
          supportsStore: false,
          supportsDeveloperRole: false,
          supportsReasoningEffort: false,
          supportsStrictMode: false,
        },
      },
    ],
  });
}
