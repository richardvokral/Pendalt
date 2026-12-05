// One interface per job, so the transcription and summary models are
// switchable from the admin page (and new providers are one file each).

export type KeyProvider = "openai" | "anthropic" | "soniox";

export type AudioInput = { bytes: Uint8Array; filename: string; mimeType: string };

export type TranscriptSegment = {
  speaker?: string;
  startMs?: number;
  endMs?: number;
  text: string;
  language?: string;
};

export type TranscriptionOptions = {
  model: string;
  /** ISO 639-1 hints, e.g. ["cs", "en"]. */
  languages: string[];
  /** Names and terms that should be spelled right. */
  keywords: string[];
  /** Context, e.g. the previous chunk's text. */
  prompt: string;
  /** Speaker labels, where the provider can. */
  diarization: boolean;
};

export type TranscriptResult = {
  text: string;
  languages: string[];
  segments?: TranscriptSegment[];
  audioMs?: number;
  usage?: unknown;
};

/** Injected in tests. */
export type Deps = { fetch?: typeof fetch; sleep?: (ms: number) => Promise<void> };

export interface TranscriptionProvider {
  id: "openai" | "soniox";
  label: string;
  keyProvider: KeyProvider;
  defaultModel: string;
  suggestedModels: string[];
  supportsDiarization: boolean;
  transcribe(audio: AudioInput, opts: TranscriptionOptions, apiKey: string, deps?: Deps): Promise<TranscriptResult>;
}

export type Effort = "low" | "medium" | "high";

export type SummaryRequest = {
  model: string;
  instructions: string;
  /** The transcript text, as the user message. */
  text: string;
  /** Empty: the model's default. */
  effort: Effort | "";
};

export type SummaryResult = {
  text: string;
  usage: { inputTokens?: number; outputTokens?: number };
  /** Set when the answer was cut short (length limit, content filter...). */
  incomplete?: string;
};

export interface SummaryProvider {
  id: "openai" | "anthropic";
  label: string;
  keyProvider: KeyProvider;
  defaultModel: string;
  suggestedModels: string[];
  summarize(req: SummaryRequest, apiKey: string, deps?: Deps): Promise<SummaryResult>;
}

/** A provider call failed; the message is safe to show on the admin page. */
export class ProviderError extends Error {
  constructor(
    message: string,
    readonly provider: string,
    readonly status?: number,
  ) {
    super(message);
    this.name = "ProviderError";
  }
}

export function describeError(provider: string, e: unknown): ProviderError {
  if (e instanceof ProviderError) return e;
  const status = typeof e === "object" && e !== null && "status" in e ? Number((e as { status: unknown }).status) : undefined;
  const msg = e instanceof Error ? e.message : String(e);
  return new ProviderError(`${provider}: ${msg}`, provider, Number.isFinite(status) ? status : undefined);
}
