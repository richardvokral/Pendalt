import { describe, expect, it } from "vitest";

import { setKey } from "@/lib/keys";
import { getTranscript, summariesOf } from "@/lib/records";
import { DEFAULT_SETTINGS } from "@/lib/settings";
import { summarizeAndStore, transcribeAndStore } from "@/lib/pipeline";
import { ensureOwner } from "@/lib/users";
import { json, migratedDb, mockFetch, SECRET } from "./helpers";

const audio = { bytes: new Uint8Array([0x4f, 0x67, 0x67, 0x53, 9, 9]), filename: "a.ogg", mimeType: "audio/ogg" };

describe("pipeline", () => {
  it("transcribes with the stored key, stores the transcript, then summarizes it with another provider", async () => {
    const { db } = await migratedDb();
    const u = await ensureOwner(db);
    await setKey(db, SECRET, u.id, "openai", "sk-openai-key-0000");
    await setKey(db, SECRET, u.id, "anthropic", "sk-ant-key-1111");

    const stt = mockFetch(() => json({ text: "Zítra v deset porada s Janou.", languages: [{ code: "cs" }] }));
    const tId = await transcribeAndStore(db, SECRET, u.id, audio, DEFAULT_SETTINGS.transcription, { source: "playground", sourceName: "a.ogg" }, { fetch: stt.fetch });
    expect(stt.calls[0].headers.get("authorization")).toBe("Bearer sk-openai-key-0000");

    const t = await getTranscript(db, u.id, tId);
    expect(t).toMatchObject({ text: "Zítra v deset porada s Janou.", provider: "openai", model: "gpt-transcribe", languages: ["cs"], audioBytes: 6 });

    const sse = [
      ["message_start", { type: "message_start", message: { id: "m1", type: "message", role: "assistant", model: "claude-sonnet-5-5", content: [], stop_reason: null, usage: { input_tokens: 40, output_tokens: 0 } } }],
      ["content_block_start", { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } }],
      ["content_block_delta", { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "Porada zítra v 10:00 s Janou." } }],
      ["content_block_stop", { type: "content_block_stop", index: 0 }],
      ["message_delta", { type: "message_delta", delta: { stop_reason: "max_tokens" }, usage: { output_tokens: 12 } }],
      ["message_stop", { type: "message_stop" }],
    ]
      .map(([e, d]) => `event: ${e}\ndata: ${JSON.stringify(d)}\n\n`)
      .join("");
    const llm = mockFetch(() => new Response(sse, { headers: { "content-type": "text/event-stream" } }));
    const summary = { ...DEFAULT_SETTINGS.summary, provider: "anthropic" as const, model: "claude-sonnet-5-5" };
    await summarizeAndStore(db, SECRET, u.id, [tId], summary, { fetch: llm.fetch });

    const [s] = await summariesOf(db, u.id, tId);
    expect(s).toMatchObject({ provider: "anthropic", model: "claude-sonnet-5-5", usage: { inputTokens: 40, outputTokens: 12 } });
    expect(s.text).toMatch(/^Porada zítra v 10:00 s Janou\.\n\n\[cut short: /);
    expect(JSON.stringify((llm.calls[0].body as { messages: unknown }).messages)).toContain("Zítra v deset porada s Janou.");
  });

  it("says which key is missing before calling any provider", async () => {
    const { db } = await migratedDb();
    const u = await ensureOwner(db);
    const m = mockFetch(() => json({}));
    await expect(
      transcribeAndStore(db, SECRET, u.id, audio, { ...DEFAULT_SETTINGS.transcription, provider: "soniox", model: "stt-async-v6" }, { source: "playground" }, { fetch: m.fetch }),
    ).rejects.toThrow(/No soniox API key/);
    expect(m.calls).toHaveLength(0);
  });

  it("refuses to summarize another user's or an unknown transcript", async () => {
    const { db } = await migratedDb();
    const u = await ensureOwner(db);
    await expect(summarizeAndStore(db, SECRET, u.id, ["00000000-0000-0000-0000-000000000000"], DEFAULT_SETTINGS.summary)).rejects.toThrow(/not found/);
  });
});
