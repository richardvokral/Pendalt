import type { Db } from "@/db/types";
import { summaryProvider, transcriptionProvider } from "@/providers/registry";
import type { AudioInput, Deps } from "@/providers/types";
import { requireKey } from "./keys";
import { getTranscript, saveSummary, saveTranscript } from "./records";
import type { Settings } from "./settings";

/** Transcribes with the chosen provider/model and stores the result. Returns the transcript id. */
export async function transcribeAndStore(
  db: Db,
  secret: string,
  userId: string,
  audio: AudioInput,
  opts: Settings["transcription"],
  meta: { source: string; sourceName?: string; recordedAt?: Date },
  deps?: Deps,
): Promise<string> {
  const provider = transcriptionProvider(opts.provider);
  const apiKey = await requireKey(db, secret, userId, provider.keyProvider);
  const started = Date.now();
  const result = await provider.transcribe(audio, opts, apiKey, deps);
  return saveTranscript(db, {
    userId,
    source: meta.source,
    sourceName: meta.sourceName,
    recordedAt: meta.recordedAt,
    audioBytes: audio.bytes.byteLength,
    audioMs: result.audioMs,
    provider: provider.id,
    model: opts.model,
    languages: result.languages,
    text: result.text,
    segments: result.segments ?? null,
    options: opts,
    elapsedMs: Date.now() - started,
  });
}

/** Summarizes stored transcripts (in the given order) and stores the summary. Returns its id. */
export async function summarizeAndStore(
  db: Db,
  secret: string,
  userId: string,
  transcriptIds: string[],
  opts: Settings["summary"],
  deps?: Deps,
): Promise<string> {
  const provider = summaryProvider(opts.provider);
  const texts: string[] = [];
  for (const id of transcriptIds) {
    const t = await getTranscript(db, userId, id);
    if (!t) throw new Error(`transcript ${id} not found`);
    texts.push(t.text);
  }
  const text = texts.join("\n\n");
  if (!text.trim()) throw new Error("The transcript is empty: nothing to summarize");
  const apiKey = await requireKey(db, secret, userId, provider.keyProvider);
  const started = Date.now();
  const result = await provider.summarize({ model: opts.model, instructions: opts.instructions, text, effort: opts.effort }, apiKey, deps);
  return saveSummary(db, {
    userId,
    transcriptIds,
    provider: provider.id,
    model: opts.model,
    instructions: opts.instructions,
    text: result.incomplete ? `${result.text}\n\n[cut short: ${result.incomplete}]` : result.text,
    usage: result.usage,
    elapsedMs: Date.now() - started,
  });
}
