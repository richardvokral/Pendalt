import Anthropic from "@anthropic-ai/sdk";
import OpenAI from "openai";

import { describeError, ProviderError, type Deps, type KeyProvider } from "./types";

/**
 * The model ids a key can use, straight from the provider. Doubles as the
 * "Test" button for a key and as suggestions on the models page.
 */
export async function listModels(provider: KeyProvider, apiKey: string, deps?: Deps): Promise<string[]> {
  try {
    switch (provider) {
      case "openai": {
        const client = new OpenAI({ apiKey, fetch: deps?.fetch, maxRetries: 0, timeout: 20_000 });
        const ids: string[] = [];
        for await (const m of client.models.list()) ids.push(m.id);
        return ids.sort();
      }
      case "anthropic": {
        const client = new Anthropic({ apiKey, fetch: deps?.fetch, maxRetries: 0, timeout: 20_000 });
        const ids: string[] = [];
        for await (const m of client.models.list()) ids.push(m.id);
        return ids;
      }
      case "soniox": {
        const res = await (deps?.fetch ?? fetch)("https://api.soniox.com/v1/models", {
          headers: { Authorization: `Bearer ${apiKey}` },
        });
        if (!res.ok) {
          throw new ProviderError(`Soniox models failed (${res.status}): ${(await res.text()).slice(0, 300)}`, "Soniox", res.status);
        }
        const body = (await res.json()) as { models?: { id: string }[] };
        return (body.models ?? []).map((m) => m.id);
      }
    }
  } catch (e) {
    throw describeError(provider, e);
  }
}
