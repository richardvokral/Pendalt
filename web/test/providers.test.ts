import { describe, expect, it } from "vitest";

import { listModels } from "@/providers/list-models";
import { anthropicSummary } from "@/providers/summary/anthropic";
import { openaiSummary } from "@/providers/summary/openai";
import { openaiTranscription } from "@/providers/transcription/openai";
import { renderSegments, sonioxTranscription, tokensToSegments } from "@/providers/transcription/soniox";
import { json, mockFetch } from "./helpers";

const audio = { bytes: new Uint8Array([0x4f, 0x67, 0x67, 0x53, 1, 2, 3]), filename: "chunk.ogg", mimeType: "audio/ogg" };
const opts = { model: "gpt-transcribe", languages: ["cs", "en"], keywords: ["Pendalt"], prompt: "Předchozí věta.", diarization: true };

describe("OpenAI transcription", () => {
  it("sends the file, model, languages, keywords and prompt; reads text and languages", async () => {
    const m = mockFetch(() => json({ text: "Ahoj světe", languages: [{ code: "cs" }], usage: { type: "tokens", input_tokens: 5, output_tokens: 3, total_tokens: 8 } }));
    const r = await openaiTranscription.transcribe(audio, opts, "sk-test", { fetch: m.fetch });

    expect(r).toMatchObject({ text: "Ahoj světe", languages: ["cs"] });
    const call = m.calls[0];
    expect(call.url).toBe("https://api.openai.com/v1/audio/transcriptions");
    expect(call.headers.get("authorization")).toBe("Bearer sk-test");
    const form = call.body as FormData;
    expect(form.get("model")).toBe("gpt-transcribe");
    expect(form.get("prompt")).toBe("Předchozí věta.");
    expect(form.getAll("languages[]")).toEqual(["cs", "en"]);
    expect(form.getAll("keywords[]")).toEqual(["Pendalt"]);
    expect((form.get("file") as File).name).toBe("chunk.ogg");
    expect(form.has("language")).toBe(false);
  });

  it("turns an API error into a readable message", async () => {
    const m = mockFetch(() => json({ error: { message: "Invalid API key", type: "invalid_request_error" } }, 401));
    await expect(openaiTranscription.transcribe(audio, opts, "bad", { fetch: m.fetch })).rejects.toThrow(/OpenAI: .*Invalid API key/);
  });
});

describe("Soniox transcription", () => {
  const tokens = [
    { text: "Ahoj", start_ms: 0, end_ms: 300, speaker: "1", language: "cs" },
    { text: " jak", start_ms: 300, end_ms: 500, speaker: "1", language: "cs" },
    { text: " se", start_ms: 500, end_ms: 600, speaker: "1", language: "cs" },
    { text: " máš?", start_ms: 600, end_ms: 900, speaker: "1", language: "cs" },
    { text: " Dobře", start_ms: 1200, end_ms: 1500, speaker: "2", language: "cs" },
    { text: ", thanks.", start_ms: 1500, end_ms: 1900, speaker: "2", language: "en" },
  ];

  it("uploads, creates, polls, reads speaker turns, then deletes both", async () => {
    let polls = 0;
    const m = mockFetch(({ url, method }) => {
      if (url.endsWith("/v1/files") && method === "POST") return json({ id: "file-1" }, 201);
      if (url.endsWith("/v1/transcriptions") && method === "POST") return json({ id: "tr-1", status: "queued" }, 201);
      if (url.endsWith("/v1/transcriptions/tr-1") && method === "GET")
        return json(++polls < 3 ? { status: "processing" } : { status: "completed", audio_duration_ms: 1900 });
      if (url.endsWith("/transcript")) return json({ id: "tr-1", text: "Ahoj jak se máš? Dobře, thanks.", tokens });
      if (method === "DELETE") return new Response(null, { status: 204 });
      return json({ error: `unexpected ${method} ${url}` }, 500);
    });
    const r = await sonioxTranscription.transcribe(audio, { ...opts, model: "stt-async-v6" }, "sx-key", { fetch: m.fetch, sleep: async () => {} });

    expect(r.text).toBe("Speaker 1: Ahoj jak se máš?\nSpeaker 2: Dobře, thanks.");
    expect(r.segments).toEqual([
      { speaker: "1", startMs: 0, endMs: 900, text: "Ahoj jak se máš?", language: "cs" },
      { speaker: "2", startMs: 1200, endMs: 1900, text: "Dobře, thanks.", language: "cs" },
    ]);
    expect(r.languages).toEqual(["cs", "en"]);
    expect(r.audioMs).toBe(1900);

    const create = m.calls.find((c) => c.url.endsWith("/v1/transcriptions") && c.method === "POST")!;
    expect(create.body).toEqual({
      model: "stt-async-v6",
      file_id: "file-1",
      language_hints: ["cs", "en"],
      enable_speaker_diarization: true,
      enable_language_identification: true,
      context: { text: "Předchozí věta.", terms: ["Pendalt"] },
    });
    expect(create.headers.get("authorization")).toBe("Bearer sx-key");
    expect(m.calls.filter((c) => c.method === "DELETE").map((c) => c.url)).toEqual([
      "https://api.soniox.com/v1/transcriptions/tr-1",
      "https://api.soniox.com/v1/files/file-1",
    ]);
  });

  it("a failed transcription is reported and the uploaded file still deleted", async () => {
    const m = mockFetch(({ url, method }) => {
      if (url.endsWith("/v1/files") && method === "POST") return json({ id: "file-2" }, 201);
      if (url.endsWith("/v1/transcriptions") && method === "POST") return json({ id: "tr-2" }, 201);
      if (method === "GET") return json({ status: "error", error_type: "invalid_audio", error_message: "cannot decode" });
      return new Response(null, { status: 204 });
    });
    await expect(sonioxTranscription.transcribe(audio, { ...opts, model: "stt-async-v6" }, "k", { fetch: m.fetch, sleep: async () => {} })).rejects.toThrow(
      /invalid_audio: cannot decode/,
    );
    expect(m.calls.some((c) => c.method === "DELETE" && c.url.endsWith("/files/file-2"))).toBe(true);
  });

  it("without diarization, plain text", () => {
    const segs = tokensToSegments(tokens.map((t) => ({ ...t, speaker: undefined })));
    expect(segs).toHaveLength(1);
    expect(renderSegments(segs)).toBe("Ahoj jak se máš? Dobře, thanks.");
  });
});

describe("summaries", () => {
  const req = { model: "m", instructions: "Summarize.", text: "Speaker 1: Ahoj.", effort: "low" as const };

  it("OpenAI: Responses API with instructions, input and effort", async () => {
    const m = mockFetch(() =>
      json({
        id: "resp_1",
        object: "response",
        status: "completed",
        output: [{ type: "message", role: "assistant", content: [{ type: "output_text", text: "Shrnutí.", annotations: [] }] }],
        usage: { input_tokens: 20, output_tokens: 4, total_tokens: 24 },
      }),
    );
    const r = await openaiSummary.summarize({ ...req, model: "gpt-6.2-sol" }, "sk", { fetch: m.fetch });
    expect(r).toEqual({ text: "Shrnutí.", usage: { inputTokens: 20, outputTokens: 4 }, incomplete: undefined });
    const body = m.calls[0].body as Record<string, unknown>;
    expect(m.calls[0].url).toBe("https://api.openai.com/v1/responses");
    expect(body).toMatchObject({ model: "gpt-6.2-sol", instructions: "Summarize.", input: "Speaker 1: Ahoj.", reasoning: { effort: "low" } });
  });

  it("Claude: streamed Messages call with system prompt and effort; refusals are errors", async () => {
    const sse = (stopReason: string) =>
      [
        ["message_start", { type: "message_start", message: { id: "msg_1", type: "message", role: "assistant", model: "claude-sonnet-5-5", content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 30, output_tokens: 0 } } }],
        ["content_block_start", { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } }],
        ["content_block_delta", { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "Shrnutí od Clauda." } }],
        ["content_block_stop", { type: "content_block_stop", index: 0 }],
        ["message_delta", { type: "message_delta", delta: { stop_reason: stopReason, stop_sequence: null }, usage: { output_tokens: 7 } }],
        ["message_stop", { type: "message_stop" }],
      ]
        .map(([e, d]) => `event: ${e}\ndata: ${JSON.stringify(d)}\n\n`)
        .join("");
    const stream = (reason: string) => () => new Response(sse(reason), { headers: { "content-type": "text/event-stream" } });

    const ok = mockFetch(stream("end_turn"));
    const r = await anthropicSummary.summarize({ ...req, model: "claude-sonnet-5-5" }, "sk-ant", { fetch: ok.fetch });
    expect(r.text).toBe("Shrnutí od Clauda.");
    expect(r.usage).toEqual({ inputTokens: 30, outputTokens: 7 });
    const body = ok.calls[0].body as Record<string, unknown>;
    expect(ok.calls[0].url).toBe("https://api.anthropic.com/v1/messages");
    // SDK 1.17 sends the key as a bearer token, on API version 2026-10-21.
    expect(ok.calls[0].headers.get("authorization")).toBe("Bearer sk-ant");
    expect(ok.calls[0].headers.get("anthropic-version")).toBe("2026-10-21");
    expect(body).toMatchObject({ model: "claude-sonnet-5-5", system: "Summarize.", stream: true, output_config: { effort: "low" } });
    expect(body).not.toHaveProperty("temperature");

    const refused = mockFetch(stream("refusal"));
    await expect(anthropicSummary.summarize(req, "sk-ant", { fetch: refused.fetch })).rejects.toThrow(/declined/);
  });
});

describe("listing models (key test)", () => {
  it("reads each provider's model list", async () => {
    const m = mockFetch(({ url }) => {
      if (url.includes("openai")) return json({ object: "list", data: [{ id: "gpt-transcribe", object: "model", created: 1, owned_by: "openai" }] });
      if (url.includes("anthropic")) return json({ data: [{ id: "claude-sonnet-5-5", type: "model", display_name: "Claude Sonnet 5.5", created_at: "2026-01-01T00:00:00Z" }], has_more: false, first_id: "a", last_id: "a" });
      return json({ models: [{ id: "stt-async-v6" }, { id: "stt-rt-v6" }] });
    });
    expect(await listModels("openai", "k", { fetch: m.fetch })).toEqual(["gpt-transcribe"]);
    expect(await listModels("anthropic", "k", { fetch: m.fetch })).toEqual(["claude-sonnet-5-5"]);
    expect(await listModels("soniox", "k", { fetch: m.fetch })).toEqual(["stt-async-v6", "stt-rt-v6"]);
  });
});
