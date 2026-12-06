import { createHash } from "node:crypto";

import { and, eq, gt, inArray, lt, sql } from "drizzle-orm";

import { chunks, days, transcripts } from "@/db/schema";
import type { Db } from "@/db/types";
import { audioStoreOf, currentAudioStore } from "./audio-store";
import { logServer } from "./logs";
import { getSettings } from "./settings";
import { dayKey } from "./time";

/** Vercel accepts request bodies up to 4.5 MB; a phone chunk is a few hundred kB. */
export const MAX_CHUNK_BYTES = 4_000_000;
/** The phone cuts chunks far shorter; this only rejects nonsense times. */
const MAX_CHUNK_SPAN_MS = 3 * 60 * 60 * 1000;
const EARLIEST_MS = Date.UTC(2020, 0, 1);

export type ChunkMeta = { startMs: number; endMs: number; frames: number; audioMs: number };

export type IngestResult = {
  id: string;
  /** 'exists': the same audio for the same times was already here (a retried upload). */
  status: "new" | "exists";
  day: string;
  /** Chunks this one replaced (they overlapped it: the phone's view of that time changed). */
  replaced: number;
};

export class BadChunk extends Error {}

export function checkChunk(meta: ChunkMeta, bytes: Uint8Array, nowMs: number): void {
  const ints = [meta.startMs, meta.endMs, meta.frames, meta.audioMs];
  if (!ints.every((n) => Number.isSafeInteger(n))) throw new BadChunk("startMs, endMs, frames and audioMs must be integers");
  if (meta.startMs < EARLIEST_MS || meta.endMs > nowMs + 10 * 60 * 1000) throw new BadChunk("the chunk's times are outside the plausible range");
  if (meta.endMs <= meta.startMs || meta.endMs - meta.startMs > MAX_CHUNK_SPAN_MS) throw new BadChunk("endMs must be after startMs, within 3 hours");
  if (meta.frames < 1 || meta.audioMs < 1) throw new BadChunk("an empty chunk");
  if (meta.audioMs > meta.endMs - meta.startMs + 1000) throw new BadChunk("audioMs is longer than the chunk's time span");
  if (bytes.byteLength === 0 || bytes.byteLength > MAX_CHUNK_BYTES) throw new BadChunk(`the audio must be 1 byte to ${MAX_CHUNK_BYTES} bytes`);
  if (Buffer.from(bytes.subarray(0, 4)).toString("latin1") !== "OggS") throw new BadChunk("the audio is not an Ogg file");
}

/**
 * Stores one uploaded chunk. Idempotent: the same audio for the same times
 * returns the existing chunk. A chunk that overlaps older ones replaces them:
 * the phone re-cuts a stretch of time when late backlog fills it in, and its
 * newest view is the right one. The day is marked for rebuilding.
 */
export async function ingestChunk(
  db: Db,
  secret: string,
  userId: string,
  deviceId: string | null,
  meta: ChunkMeta,
  bytes: Uint8Array,
  opts: { nowMs?: number; fetch?: typeof fetch } = {},
): Promise<IngestResult> {
  const nowMs = opts.nowMs ?? Date.now();
  checkChunk(meta, bytes, nowMs);
  const sha256 = createHash("sha256").update(bytes).digest("hex");
  const { days: daySettings } = await getSettings(db, userId);
  const day = dayKey(meta.startMs, daySettings.timezone);

  const [same] = await db
    .select({ id: chunks.id, day: chunks.day })
    .from(chunks)
    .where(and(eq(chunks.userId, userId), eq(chunks.startMs, meta.startMs), eq(chunks.endMs, meta.endMs), eq(chunks.sha256, sha256)))
    .limit(1);
  if (same) return { id: same.id, status: "exists", day: same.day, replaced: 0 };

  const overlapping = await db
    .select({ id: chunks.id, day: chunks.day, audioStore: chunks.audioStore, audioKey: chunks.audioKey, transcriptId: chunks.transcriptId })
    .from(chunks)
    .where(and(eq(chunks.userId, userId), lt(chunks.startMs, meta.endMs), gt(chunks.endMs, meta.startMs)));

  // Store the new audio and row first: a failure part-way leaves a duplicate, never a hole.
  const store = await currentAudioStore(db, secret, userId, opts.fetch);
  const audioKey = `audio/${userId}/${day}/${meta.startMs}-${sha256.slice(0, 16)}.ogg`;
  await store.put(audioKey, bytes, "audio/ogg");
  const [row] = await db
    .insert(chunks)
    .values({
      userId,
      deviceId,
      startMs: meta.startMs,
      endMs: meta.endMs,
      day,
      frames: meta.frames,
      audioMs: meta.audioMs,
      bytes: bytes.byteLength,
      sha256,
      audioStore: store.kind,
      audioKey,
    })
    .returning({ id: chunks.id });

  if (overlapping.length) {
    await db.delete(chunks).where(inArray(chunks.id, overlapping.map((c) => c.id)));
    const transcriptIds = overlapping.flatMap((c) => (c.transcriptId ? [c.transcriptId] : []));
    if (transcriptIds.length) await db.delete(transcripts).where(and(eq(transcripts.userId, userId), inArray(transcripts.id, transcriptIds)));
    for (const c of overlapping) {
      try {
        await (await audioStoreOf(db, secret, userId, c.audioStore, opts.fetch)).delete(c.audioKey);
      } catch (e) {
        // The row is gone; an orphaned object only costs space. Logged, not fatal.
        await logServer(db, userId, "warning", `ingestChunk: could not delete replaced audio ${c.audioKey}`, e);
      }
    }
  }

  await markDaysDirty(db, userId, [day, ...overlapping.map((c) => c.day)]);
  return { id: row.id, status: "new", day, replaced: overlapping.length };
}

/** Rebuild these days' conversations on the next processing run. */
export async function markDaysDirty(db: Db, userId: string, dayKeys: string[]): Promise<void> {
  for (const d of new Set(dayKeys)) {
    await db
      .insert(days)
      .values({ userId, day: d, dirty: true })
      .onConflictDoUpdate({
        target: [days.userId, days.day],
        set: { dirty: true, version: sql`${days.version} + 1`, updatedAt: new Date() },
      });
  }
}
