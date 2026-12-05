import OpenAI, { toFile } from "openai";

import { describeError, type TranscriptionProvider } from "../types";

/**
 * OpenAI `gpt-transcribe` (POST /v1/audio/transcriptions). Returns text and
 * detected languages only: no timestamps, no speaker labels. OpenAI shut the
 * older whisper/gpt-4o transcribe models (incl. the diarize one) on
 * 2027-02-26. Accepts ogg, up to 25 MB per file.
 */
export const openaiTranscription: TranscriptionProvider = {
  id: "openai",
  label: "OpenAI",
  keyProvider: "openai",
  defaultModel: "gpt-transcribe",
  suggestedModels: ["gpt-transcribe"],
  supportsDiarization: false,

  async transcribe(audio, opts, apiKey, deps) {
    const client = new OpenAI({ apiKey, fetch: deps?.fetch, maxRetries: 1, timeout: 240_000 });
    try {
      const res = await client.audio.transcriptions.create({
        file: await toFile(audio.bytes, audio.filename, { type: audio.mimeType }),
        model: opts.model,
        ...(opts.languages.length > 0 ? { languages: opts.languages } : {}),
        ...(opts.keywords.length > 0 ? { keywords: opts.keywords } : {}),
        ...(opts.prompt ? { prompt: opts.prompt } : {}),
      });
      return {
        text: res.text,
        languages: (res.languages ?? []).map((l) => l.code),
        usage: res.usage,
      };
    } catch (e) {
      throw describeError("OpenAI", e);
    }
  },
};
