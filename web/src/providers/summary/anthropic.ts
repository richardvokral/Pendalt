import Anthropic from "@anthropic-ai/sdk";

import { describeError, ProviderError, type SummaryProvider } from "../types";

/** Claude Messages API, streamed (long transcripts) and collected with finalMessage(). */
export const anthropicSummary: SummaryProvider = {
  id: "anthropic",
  label: "Anthropic (Claude)",
  keyProvider: "anthropic",
  defaultModel: "claude-sonnet-5-5",
  suggestedModels: ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-5-5"],

  async summarize(req, apiKey, deps) {
    const client = new Anthropic({ apiKey, fetch: deps?.fetch, maxRetries: 1, timeout: 240_000 });
    try {
      const stream = client.messages.stream({
        model: req.model,
        max_tokens: 16000,
        system: req.instructions,
        messages: [{ role: "user", content: `<transcript>\n${req.text}\n</transcript>` }],
        ...(req.effort ? { output_config: { effort: req.effort } } : {}),
      });
      const msg = await stream.finalMessage();
      if (msg.stop_reason === "refusal") {
        throw new ProviderError("Claude declined to summarize this transcript (stop_reason: refusal)", "Anthropic");
      }
      const text = msg.content.flatMap((b) => (b.type === "text" ? [b.text] : [])).join("");
      return {
        text,
        usage: { inputTokens: msg.usage.input_tokens, outputTokens: msg.usage.output_tokens },
        incomplete: msg.stop_reason === "max_tokens" ? "max_tokens" : undefined,
      };
    } catch (e) {
      throw describeError("Anthropic", e);
    }
  },
};
