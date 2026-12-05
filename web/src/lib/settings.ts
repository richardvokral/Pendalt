import { eq } from "drizzle-orm";
import { z } from "zod";

import { userSettings } from "@/db/schema";
import type { Db } from "@/db/types";

export const DEFAULT_SUMMARY_INSTRUCTIONS = `You summarize transcripts of everyday conversations recorded by a wearable microphone.
The transcript may contain recognition errors, fragments and several speakers.
Write in the language of the transcript (usually Czech).
Give:
- a short title,
- 3–7 bullet points: what was discussed, decided or planned,
- people, places and things mentioned,
- tasks or follow-ups, with who and when if it was said.
Do not invent anything that is not in the transcript. If something is unclear, say so.`;

// Keywords go to OpenAI as-is; it rejects the whole request for these characters.
const keyword = z
  .string()
  .trim()
  .min(1)
  .max(100)
  .refine((k) => !/[<>\r\n]/.test(k), "keywords can't contain <, > or line breaks");

const languageCode = z
  .string()
  .trim()
  .toLowerCase()
  .regex(/^[a-z]{2,3}(-[a-z]{2})?$/, "use ISO codes like cs, en, zh-tw");

export const settingsSchema = z.object({
  transcription: z.object({
    provider: z.enum(["openai", "soniox"]),
    model: z.string().trim().min(1).max(64),
    languages: z.array(languageCode).max(10),
    keywords: z.array(keyword).max(100),
    prompt: z.string().max(2000),
    diarization: z.boolean(),
  }),
  summary: z.object({
    provider: z.enum(["openai", "anthropic"]),
    model: z.string().trim().min(1).max(64),
    instructions: z.string().trim().min(1).max(10000),
    effort: z.enum(["", "low", "medium", "high"]),
  }),
});

export type Settings = z.infer<typeof settingsSchema>;

/** Start with OpenAI for both (the key that exists); everything is switchable. */
export const DEFAULT_SETTINGS: Settings = {
  transcription: {
    provider: "openai",
    model: "gpt-transcribe",
    languages: ["cs", "en"],
    keywords: [],
    prompt: "",
    diarization: true,
  },
  summary: {
    provider: "openai",
    model: "gpt-6.2-sol",
    instructions: DEFAULT_SUMMARY_INSTRUCTIONS,
    effort: "",
  },
};

/** Stored JSON that no longer fits the schema (an older version) falls back per section. */
export function parseSettings(value: unknown): Settings {
  const v = (typeof value === "object" && value !== null ? value : {}) as Record<string, unknown>;
  const t = settingsSchema.shape.transcription.safeParse({ ...DEFAULT_SETTINGS.transcription, ...(v.transcription as object) });
  const s = settingsSchema.shape.summary.safeParse({ ...DEFAULT_SETTINGS.summary, ...(v.summary as object) });
  return {
    transcription: t.success ? t.data : DEFAULT_SETTINGS.transcription,
    summary: s.success ? s.data : DEFAULT_SETTINGS.summary,
  };
}

export async function getSettings(db: Db, userId: string): Promise<Settings> {
  const [row] = await db.select().from(userSettings).where(eq(userSettings.userId, userId)).limit(1);
  return parseSettings(row?.value);
}

export async function saveSettings(db: Db, userId: string, settings: Settings): Promise<void> {
  const value = settingsSchema.parse(settings);
  await db
    .insert(userSettings)
    .values({ userId, value })
    .onConflictDoUpdate({ target: userSettings.userId, set: { value, updatedAt: new Date() } });
}

/** Comma- or newline-separated form input → list. */
export function splitList(s: string): string[] {
  return s
    .split(/[,\n]/)
    .map((x) => x.trim())
    .filter((x) => x.length > 0);
}
