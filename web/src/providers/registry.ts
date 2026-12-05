import { anthropicSummary } from "./summary/anthropic";
import { openaiSummary } from "./summary/openai";
import { openaiTranscription } from "./transcription/openai";
import { sonioxTranscription } from "./transcription/soniox";
import type { KeyProvider, SummaryProvider, TranscriptionProvider } from "./types";

export const transcriptionProviders: TranscriptionProvider[] = [openaiTranscription, sonioxTranscription];
export const summaryProviders: SummaryProvider[] = [openaiSummary, anthropicSummary];

export const KEY_PROVIDERS: { id: KeyProvider; label: string; usedFor: string }[] = [
  { id: "openai", label: "OpenAI", usedFor: "transcription (gpt-transcribe), summaries" },
  { id: "anthropic", label: "Anthropic", usedFor: "summaries (Claude)" },
  { id: "soniox", label: "Soniox", usedFor: "transcription with speaker labels" },
];

export function transcriptionProvider(id: string): TranscriptionProvider {
  const p = transcriptionProviders.find((x) => x.id === id);
  if (!p) throw new Error(`unknown transcription provider "${id}"`);
  return p;
}

export function summaryProvider(id: string): SummaryProvider {
  const p = summaryProviders.find((x) => x.id === id);
  if (!p) throw new Error(`unknown summary provider "${id}"`);
  return p;
}
