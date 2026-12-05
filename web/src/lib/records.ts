import { and, desc, eq, ne, sql } from "drizzle-orm";

import { summaries, transcripts } from "@/db/schema";
import type { Db } from "@/db/types";

export type NewTranscript = typeof transcripts.$inferInsert;
export type NewSummary = typeof summaries.$inferInsert;

export async function saveTranscript(db: Db, t: NewTranscript): Promise<string> {
  const [row] = await db.insert(transcripts).values(t).returning({ id: transcripts.id });
  return row.id;
}

export async function saveSummary(db: Db, s: NewSummary): Promise<string> {
  const [row] = await db.insert(summaries).values(s).returning({ id: summaries.id });
  return row.id;
}

export async function recentTranscripts(db: Db, userId: string, limit = 30) {
  return db
    .select({
      id: transcripts.id,
      sourceName: transcripts.sourceName,
      provider: transcripts.provider,
      model: transcripts.model,
      audioBytes: transcripts.audioBytes,
      elapsedMs: transcripts.elapsedMs,
      createdAt: transcripts.createdAt,
    })
    .from(transcripts)
    // Phone audio is listed on the Days page, piece by piece.
    .where(and(eq(transcripts.userId, userId), ne(transcripts.source, "phone")))
    .orderBy(desc(transcripts.createdAt))
    .limit(limit);
}

export async function getTranscript(db: Db, userId: string, id: string) {
  const [row] = await db
    .select()
    .from(transcripts)
    .where(and(eq(transcripts.id, id), eq(transcripts.userId, userId)))
    .limit(1);
  return row ?? null;
}

/** Summaries made from this transcript, newest first. */
export async function summariesOf(db: Db, userId: string, transcriptId: string) {
  return db
    .select()
    .from(summaries)
    .where(and(eq(summaries.userId, userId), sql`${summaries.transcriptIds} @> ${JSON.stringify([transcriptId])}::jsonb`))
    .orderBy(desc(summaries.createdAt));
}
