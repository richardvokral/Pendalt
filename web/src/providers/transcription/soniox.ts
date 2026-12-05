import { describeError, ProviderError, type TranscriptSegment, type TranscriptionProvider } from "../types";

// Soniox async API (docs.soniox.com): upload the file, create a
// transcription, poll until completed, read the tokens, then delete both
// (Soniox keeps them 30 days otherwise and caps stored files at 1000).

const BASE = "https://api.soniox.com/v1";
const POLL_MS = 1500;
const TIMEOUT_MS = 270_000;

type Token = { text: string; start_ms?: number; end_ms?: number; speaker?: string; language?: string };

/** Consecutive tokens of one speaker become one segment (tokens carry their own leading spaces). */
export function tokensToSegments(tokens: Token[]): TranscriptSegment[] {
  const out: TranscriptSegment[] = [];
  for (const t of tokens) {
    const last = out[out.length - 1];
    if (last && last.speaker === t.speaker) {
      last.text += t.text;
      if (t.end_ms !== undefined) last.endMs = t.end_ms;
    } else {
      out.push({ speaker: t.speaker, startMs: t.start_ms, endMs: t.end_ms, text: t.text, language: t.language });
    }
  }
  for (const s of out) s.text = s.text.trim();
  return out.filter((s) => s.text.length > 0);
}

/** "Speaker 1: …" lines when there are speakers, plain text otherwise. */
export function renderSegments(segments: TranscriptSegment[]): string {
  if (!segments.some((s) => s.speaker)) return segments.map((s) => s.text).join(" ");
  return segments.map((s) => `${s.speaker ? `Speaker ${s.speaker}: ` : ""}${s.text}`).join("\n");
}

export const sonioxTranscription: TranscriptionProvider = {
  id: "soniox",
  label: "Soniox",
  keyProvider: "soniox",
  defaultModel: "stt-async-v6",
  suggestedModels: ["stt-async-v6"],
  supportsDiarization: true,

  async transcribe(audio, opts, apiKey, deps) {
    const f = deps?.fetch ?? fetch;
    const sleep = deps?.sleep ?? ((ms: number) => new Promise<void>((r) => setTimeout(r, ms)));
    const auth = { Authorization: `Bearer ${apiKey}` };

    async function call<T>(path: string, init: RequestInit, what: string): Promise<T> {
      const res = await f(`${BASE}${path}`, { ...init, headers: { ...auth, ...(init.headers ?? {}) } });
      if (!res.ok) {
        const body = await res.text().catch(() => "");
        throw new ProviderError(`Soniox ${what} failed (${res.status}): ${body.slice(0, 500)}`, "Soniox", res.status);
      }
      return (res.status === 204 ? undefined : await res.json()) as T;
    }

    let fileId: string | undefined;
    let transcriptionId: string | undefined;
    try {
      const form = new FormData();
      form.append("file", new Blob([Buffer.from(audio.bytes)], { type: audio.mimeType }), audio.filename);
      fileId = (await call<{ id: string }>("/files", { method: "POST", body: form }, "file upload")).id;

      const context =
        opts.prompt || opts.keywords.length > 0
          ? { ...(opts.prompt ? { text: opts.prompt } : {}), ...(opts.keywords.length ? { terms: opts.keywords } : {}) }
          : undefined;
      const created = await call<{ id: string }>(
        "/transcriptions",
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            model: opts.model,
            file_id: fileId,
            ...(opts.languages.length ? { language_hints: opts.languages } : {}),
            enable_speaker_diarization: opts.diarization,
            enable_language_identification: true,
            ...(context ? { context } : {}),
          }),
        },
        "create transcription",
      );
      transcriptionId = created.id;

      const started = Date.now();
      let status: { status: string; error_type?: string | null; error_message?: string | null; audio_duration_ms?: number | null };
      for (;;) {
        status = await call(`/transcriptions/${transcriptionId}`, { method: "GET" }, "status");
        if (status.status === "completed") break;
        if (status.status === "error") {
          throw new ProviderError(`Soniox: ${status.error_type ?? "error"}: ${status.error_message ?? ""}`, "Soniox");
        }
        if (Date.now() - started > TIMEOUT_MS) {
          throw new ProviderError(`Soniox: still "${status.status}" after ${TIMEOUT_MS / 1000} s`, "Soniox");
        }
        await sleep(POLL_MS);
      }

      const transcript = await call<{ text: string; tokens: Token[] }>(
        `/transcriptions/${transcriptionId}/transcript`,
        { method: "GET" },
        "get transcript",
      );
      const segments = tokensToSegments(transcript.tokens ?? []);
      const languages = [...new Set(transcript.tokens.map((t) => t.language).filter((l): l is string => !!l))];
      return {
        text: opts.diarization ? renderSegments(segments) : transcript.text,
        languages,
        segments,
        audioMs: status.audio_duration_ms ?? undefined,
      };
    } catch (e) {
      throw describeError("Soniox", e);
    } finally {
      // Best effort: a leftover file is deleted by Soniox after 30 days.
      if (transcriptionId) {
        await f(`${BASE}/transcriptions/${transcriptionId}`, { method: "DELETE", headers: auth }).catch((e) =>
          console.error("Soniox: deleting transcription failed", transcriptionId, e),
        );
      }
      if (fileId) {
        await f(`${BASE}/files/${fileId}`, { method: "DELETE", headers: auth }).catch((e) =>
          console.error("Soniox: deleting file failed", fileId, e),
        );
      }
    }
  },
};
