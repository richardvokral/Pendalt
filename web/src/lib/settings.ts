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

export const DEFAULT_CONVERSATION_INSTRUCTIONS = `You summarize one conversation recorded by a wearable microphone.
Each block of the transcript starts with the local time it was recorded ([HH:MM], one block per piece of audio).
The transcript may contain recognition errors and fragments. It has no names. Lines may start with speaker labels ("Speaker 1:"); the numbers start again in each block, so the same number in two blocks can be a different person.
Write in the language of the transcript (usually Czech).
Answer in exactly this shape:
- First line: a short title (at most 8 words), without "#" or quotes.
- Then an empty line.
- Then Markdown: 2–6 bullet points with what was discussed, decided or planned. If there are tasks or follow-ups, list them separately, with who and when if it was said.
Do not invent anything that is not in the transcript. If it is only noise or fragments, say so in the title.`;

export const DEFAULT_DAY_INSTRUCTIONS = `You write the summary of one day from the summaries of its conversations.
Each conversation starts with its time range and title.
Write in the language of the summaries (usually Czech).
Answer in exactly this shape:
- First line: a short title for the day (at most 8 words), without "#" or quotes.
- Then an empty line.
- Then Markdown: an overview in 2–4 sentences, then the most important points, decisions and tasks of the day as bullet points, with times where useful.
Do not invent anything that is not in the summaries.`;

/** True for IANA names like Europe/Prague. */
export function isTimeZone(tz: string): boolean {
  try {
    new Intl.DateTimeFormat("en", { timeZone: tz });
    return true;
  } catch {
    return false;
  }
}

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
  /** How uploaded audio becomes conversations and days (uses the summary provider/model). */
  days: z.object({
    timezone: z.string().trim().refine(isTimeZone, "use a time zone name like Europe/Prague"),
    conversationGapMinutes: z.number().int().min(1).max(240),
    conversationInstructions: z.string().trim().min(1).max(10000),
    dayInstructions: z.string().trim().min(1).max(10000),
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
  days: {
    timezone: "Europe/Prague",
    conversationGapMinutes: 10,
    conversationInstructions: DEFAULT_CONVERSATION_INSTRUCTIONS,
    dayInstructions: DEFAULT_DAY_INSTRUCTIONS,
  },
};

/** Stored JSON that no longer fits the schema (an older version) falls back per section. */
export function parseSettings(value: unknown): Settings {
  const v = (typeof value === "object" && value !== null ? value : {}) as Record<string, unknown>;
  const t = settingsSchema.shape.transcription.safeParse({ ...DEFAULT_SETTINGS.transcription, ...(v.transcription as object) });
  const s = settingsSchema.shape.summary.safeParse({ ...DEFAULT_SETTINGS.summary, ...(v.summary as object) });
  const d = settingsSchema.shape.days.safeParse({ ...DEFAULT_SETTINGS.days, ...(v.days as object) });
  return {
    transcription: t.success ? t.data : DEFAULT_SETTINGS.transcription,
    summary: s.success ? s.data : DEFAULT_SETTINGS.summary,
    days: d.success ? d.data : DEFAULT_SETTINGS.days,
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
