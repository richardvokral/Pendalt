import OpenAI from "openai";

import { describeError, type SummaryProvider } from "../types";

/** OpenAI Responses API (`client.responses.create`). */
export const openaiSummary: SummaryProvider = {
  id: "openai",
  label: "OpenAI",
  keyProvider: "openai",
  defaultModel: "gpt-6.2-sol",
  // From OpenAI's model page (2026-12): Astra = most capable, Sol = everyday
  // balance, Terra = fast, Luna = cheapest.
  suggestedModels: ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6-luna"],

  async summarize(req, apiKey, deps) {
    const client = new OpenAI({ apiKey, fetch: deps?.fetch, maxRetries: 1, timeout: 240_000 });
    try {
      const res = await client.responses.create({
        model: req.model,
        instructions: req.instructions,
        input: req.text,
        ...(req.effort ? { reasoning: { effort: req.effort } } : {}),
      });
      return {
        text: res.output_text,
        usage: { inputTokens: res.usage?.input_tokens, outputTokens: res.usage?.output_tokens },
        incomplete: res.status === "incomplete" ? (res.incomplete_details?.reason ?? "incomplete") : undefined,
      };
    } catch (e) {
      throw describeError("OpenAI", e);
    }
  },
};
