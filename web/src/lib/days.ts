import { and, asc, desc, eq, inArray, sql } from "drizzle-orm";

import { chunks, conversations, days, transcripts } from "@/db/schema";
import type { Db } from "@/db/types";
import { dayContentHash, MAX_ATTEMPTS } from "./processing";
import { getSettings } from "./settings";
import { dayKey } from "./time";

// What the app and the admin show. Both read these functions, so a day's and a
// conversation's summary are the same text in both places.

export type DayStatus =
  /** Audio is still being transcribed. */
  | "transcribing"
  /** Conversations are waiting to end or being summarized. */
  | "summarizing"
  /** The day isn't over; its summary is written after midnight (or on request). */
  | "collecting"
  | "done"
  /** Something failed for good; see `error`. */
  | "failed";

export type ConversationStatus = "transcribing" | "open" | "summarizing" | "done" | "empty" | "failed";

export type DayListItem = {
  day: string;
  title: string | null;
  status: DayStatus;
  audioMs: number;
  chunkCount: number;
  conversationCount: number;
  startMs: number | null;
  endMs: number | null;
  /** Changes whenever anything shown for the day changes. */
  updatedAt: string;
  /** Transcription progress: chunks in total, transcribed, waiting (or retrying), failed for good. */
  chunks: ChunkProgress;
};

export type ChunkProgress = { total: number; transcribed: number; pending: number; failed: number };

export type ConversationView = {
  id: string;
  startMs: number;
  endMs: number;
  title: string | null;
  summary: string | null;
  status: ConversationStatus;
  /** The summary is from before the conversation last changed; a new one is coming. */
  stale: boolean;
  provider: string | null;
  model: string | null;
  error: string | null;
  transcript: { startMs: number; endMs: number; text: string | null; status: string }[];
};

export type DayDetail = DayListItem & {
  timezone: string;
  summary: string | null;
  provider: string | null;
  model: string | null;
  /** The summary is from before the day last changed. */
  stale: boolean;
  error: string | null;
  conversations: ConversationView[];
};

function listStatus(d: typeof days.$inferSelect, counts: ChunkProgress | undefined, today: string): DayStatus {
  if (counts?.pending) return "transcribing";
  if (d.attempts >= MAX_ATTEMPTS) return "failed";
  if (d.summarizedHash) return d.dirty ? "summarizing" : "done";
  return d.day >= today && !d.summarizeNow ? "collecting" : "summarizing";
}

async function chunkCounts(db: Db, userId: string, dayKeys?: string[]): Promise<Map<string, ChunkProgress>> {
  const rows = await db
    .select({
      day: chunks.day,
      total: sql<number>`count(*)`.mapWith(Number),
      transcribed: sql<number>`count(*) filter (where ${chunks.status} = 'done')`.mapWith(Number),
      pending: sql<number>`count(*) filter (where ${chunks.status} = 'pending' or (${chunks.status} = 'failed' and ${chunks.attempts} < ${MAX_ATTEMPTS}))`.mapWith(Number),
      failed: sql<number>`count(*) filter (where ${chunks.status} = 'failed' and ${chunks.attempts} >= ${MAX_ATTEMPTS})`.mapWith(Number),
    })
    .from(chunks)
    .where(dayKeys ? and(eq(chunks.userId, userId), inArray(chunks.day, dayKeys)) : eq(chunks.userId, userId))
    .groupBy(chunks.day);
  return new Map(rows.map((r) => [r.day, { total: r.total, transcribed: r.transcribed, pending: r.pending, failed: r.failed }]));
}

const NO_CHUNKS: ChunkProgress = { total: 0, transcribed: 0, pending: 0, failed: 0 };

const item = (d: typeof days.$inferSelect, status: DayStatus, progress: ChunkProgress = NO_CHUNKS): DayListItem => ({
  day: d.day,
  title: d.title,
  status,
  audioMs: d.audioMs,
  chunkCount: d.chunkCount,
  conversationCount: d.conversationCount,
  startMs: d.startMs,
  endMs: d.endMs,
  updatedAt: `${d.updatedAt.toISOString()}#${d.version}`,
  chunks: progress,
});

export async function listDays(db: Db, userId: string, nowMs = Date.now()): Promise<{ timezone: string; days: DayListItem[] }> {
  const { days: s } = await getSettings(db, userId);
  const today = dayKey(nowMs, s.timezone);
  const rows = await db.select().from(days).where(eq(days.userId, userId)).orderBy(desc(days.day));
  const counts = await chunkCounts(db, userId);
  return { timezone: s.timezone, days: rows.map((d) => item(d, listStatus(d, counts.get(d.day), today), counts.get(d.day))) };
}

export async function getDay(db: Db, userId: string, day: string, nowMs = Date.now()): Promise<DayDetail | null> {
  const { days: s } = await getSettings(db, userId);
  const [d] = await db.select().from(days).where(and(eq(days.userId, userId), eq(days.day, day))).limit(1);
  if (!d) return null;
  const gapMs = s.conversationGapMinutes * 60_000;
  const today = dayKey(nowMs, s.timezone);

  const convRows = await db
    .select()
    .from(conversations)
    .where(and(eq(conversations.userId, userId), eq(conversations.day, day)))
    .orderBy(asc(conversations.startMs));
  const chunkRows = await db
    .select({ id: chunks.id, startMs: chunks.startMs, endMs: chunks.endMs, status: chunks.status, attempts: chunks.attempts, text: transcripts.text })
    .from(chunks)
    .leftJoin(transcripts, eq(transcripts.id, chunks.transcriptId))
    .where(and(eq(chunks.userId, userId), eq(chunks.day, day)))
    .orderBy(asc(chunks.startMs));
  const byId = new Map(chunkRows.map((c) => [c.id, c]));

  const views: ConversationView[] = convRows.map((c) => {
    let status: ConversationStatus;
    if (!c.transcribed) status = "transcribing";
    else if (c.summarizedHash === c.contentHash) status = c.empty ? "empty" : "done";
    else if (c.attempts >= MAX_ATTEMPTS) status = "failed";
    else if (c.endMs > nowMs - gapMs && !d.summarizeNow) status = "open";
    else status = "summarizing";
    return {
      id: c.id,
      startMs: c.startMs,
      endMs: c.endMs,
      title: c.title,
      summary: c.summary,
      status,
      stale: c.summary != null && c.summarizedHash !== c.contentHash,
      provider: c.provider,
      model: c.model,
      error: c.error,
      transcript: c.chunkIds.flatMap((id) => {
        const ch = byId.get(id);
        return ch ? [{ startMs: ch.startMs, endMs: ch.endMs, text: ch.text, status: ch.status }] : [];
      }),
    };
  });

  const pending = chunkRows.filter((c) => c.status === "pending" || (c.status === "failed" && c.attempts < MAX_ATTEMPTS)).length;
  const failed = chunkRows.filter((c) => c.status === "failed" && c.attempts >= MAX_ATTEMPTS).length;
  const allSummarized = convRows.length > 0 && convRows.every((c) => c.summarizedHash === c.contentHash);
  const current = allSummarized && d.summarizedHash === dayContentHash(convRows);
  let status: DayStatus;
  if (pending) status = "transcribing";
  else if (current) status = "done";
  else if (d.attempts >= MAX_ATTEMPTS) status = "failed";
  else if (!allSummarized) status = "summarizing";
  else status = d.day >= today && !d.summarizeNow ? "collecting" : "summarizing";

  const progress = { total: chunkRows.length, transcribed: chunkRows.filter((c) => c.status === "done").length, pending, failed };
  return {
    ...item(d, status, progress),
    timezone: s.timezone,
    summary: d.summary,
    provider: d.provider,
    model: d.model,
    stale: d.summary != null && !current,
    error: d.error,
    conversations: views,
  };
}
