import { createHash } from "node:crypto";

import { and, asc, desc, eq, gt, inArray, isNull, lt, lte, ne, or, sql } from "drizzle-orm";

import { chunks, conversations, days, leases, transcripts } from "@/db/schema";
import type { Db } from "@/db/types";
import { summaryProvider } from "@/providers/registry";
import type { Deps } from "@/providers/types";
import { audioStoreOf } from "./audio-store";
import { markDaysDirty } from "./chunks";
import { requireKey } from "./keys";
import { logServer } from "./logs";
import { transcribeAndStore } from "./pipeline";
import { getSettings, type Settings } from "./settings";
import { clock, dayKey } from "./time";

// Uploaded chunks → transcripts → conversations → day summaries.
//
// Runs after every phone request (Next's after()), so there is no scheduler:
// the phone syncs every few minutes and each sync moves the work along. A
// per-user lease keeps two runs from doing the same work. Every step is
// idempotent and keyed by content hashes, so a run cut off half-way only
// leaves work for the next one.

export const MAX_ATTEMPTS = 5;
/** 2, 4, 8, 16, 32 minutes between retries. */
export const retryDelayMs = (attempts: number) => Math.min(2 ** attempts, 60) * 60_000;
const LEASE_MS = 5 * 60_000;
/** Text of the previous chunk given to the transcriber as context. */
const CONTEXT_CHARS = 500;

export type ProcessOptions = {
  /** Stop starting new work after this long (a Vercel function may run 300 s). */
  budgetMs?: number;
  deps?: Deps;
  now?: () => number;
};

export type ProcessReport = {
  busy?: boolean;
  transcribed: number;
  failed: number;
  rebuiltDays: number;
  conversations: number;
  days: number;
  errors: string[];
};

const sha = (s: string) => createHash("sha256").update(s, "utf8").digest("hex");
const message = (e: unknown) => (e instanceof Error ? e.message : String(e)).slice(0, 1000);

export async function processUser(db: Db, secret: string, userId: string, opts: ProcessOptions = {}): Promise<ProcessReport> {
  const now = opts.now ?? Date.now;
  const report: ProcessReport = { transcribed: 0, failed: 0, rebuiltDays: 0, conversations: 0, days: 0, errors: [] };
  if (!(await claimLease(db, userId, "process", now()))) return { ...report, busy: true };
  const started = now();
  const budget = opts.budgetMs ?? 240_000;
  try {
    const settings = await getSettings(db, userId);
    const ctx: Ctx = { db, secret, userId, settings, report, deps: opts.deps, now };
    for (let round = 0; round < 100 && now() - started < budget; round++) {
      let did = 0;
      did += await transcribePending(ctx);
      did += await rebuildDirtyDays(ctx);
      did += await summarizeConversations(ctx);
      did += await summarizeDays(ctx);
      if (!did) break;
    }
  } finally {
    await db.delete(leases).where(and(eq(leases.userId, userId), eq(leases.name, "process")));
  }
  return report;
}

type Ctx = { db: Db; secret: string; userId: string; settings: Settings; report: ProcessReport; deps?: Deps; now: () => number };

/** True if this caller now holds the lease (free, or the holder's ran out). */
export async function claimLease(db: Db, userId: string, name: string, nowMs: number): Promise<boolean> {
  const until = new Date(nowMs + LEASE_MS);
  const rows = await db
    .insert(leases)
    .values({ userId, name, until })
    .onConflictDoUpdate({ target: [leases.userId, leases.name], set: { until }, setWhere: lt(leases.until, new Date(nowMs)) })
    .returning({ until: leases.until });
  return rows.length > 0;
}

// --- 1. Transcription ---------------------------------------------------------

async function transcribePending(ctx: Ctx): Promise<number> {
  const { db, userId, now } = ctx;
  const candidates = await db
    .select()
    .from(chunks)
    .where(and(eq(chunks.userId, userId), or(eq(chunks.status, "pending"), and(eq(chunks.status, "failed"), lt(chunks.attempts, MAX_ATTEMPTS)))))
    .orderBy(asc(chunks.startMs))
    .limit(30);
  const due = candidates
    .filter((c) => c.status === "pending" || c.updatedAt.getTime() <= now() - retryDelayMs(c.attempts))
    .slice(0, 3);
  // One at a time, in time order: each chunk gets the previous one's text as context.
  for (const c of due) await transcribeChunk(ctx, c);
  return due.length;
}

async function transcribeChunk(ctx: Ctx, c: typeof chunks.$inferSelect): Promise<void> {
  const { db, secret, userId, settings, report, deps, now } = ctx;
  try {
    const bytes = await (await audioStoreOf(db, secret, userId, c.audioStore, deps?.fetch)).get(c.audioKey);
    const previous = await previousText(db, userId, c.startMs, settings.days.conversationGapMinutes * 60_000);
    const opts = { ...settings.transcription, prompt: [settings.transcription.prompt, previous].filter(Boolean).join("\n\n") };
    const transcriptId = await transcribeAndStore(
      db,
      secret,
      userId,
      { bytes, filename: `${c.startMs}.ogg`, mimeType: "audio/ogg" },
      opts,
      { source: "phone", sourceName: c.id, recordedAt: new Date(c.startMs) },
      deps,
    );
    const updated = await db
      .update(chunks)
      .set({ status: "done", transcriptId, error: null, updatedAt: new Date(now()) })
      .where(and(eq(chunks.id, c.id), eq(chunks.userId, userId)))
      .returning({ id: chunks.id });
    // Replaced by a newer upload while we were transcribing: drop the orphan.
    if (!updated.length) await db.delete(transcripts).where(eq(transcripts.id, transcriptId));
    report.transcribed++;
  } catch (e) {
    const msg = message(e);
    await logServer(db, userId, "error", `processing: transcribing chunk ${c.day} ${clock(c.startMs, settings.days.timezone)} failed`, e, {
      chunkId: c.id,
      attempt: c.attempts + 1,
    });
    await db
      .update(chunks)
      .set({ status: "failed", attempts: sql`${chunks.attempts} + 1`, error: msg, updatedAt: new Date(now()) })
      .where(eq(chunks.id, c.id));
    report.failed++;
    report.errors.push(`transcription ${c.day} ${clock(c.startMs, settings.days.timezone)}: ${msg}`);
  }
  await markDaysDirty(db, userId, [c.day]);
}

/** The end of the previous chunk's transcript, if it is part of the same conversation. */
async function previousText(db: Db, userId: string, startMs: number, gapMs: number): Promise<string> {
  const [prev] = await db
    .select({ text: transcripts.text })
    .from(chunks)
    .innerJoin(transcripts, eq(transcripts.id, chunks.transcriptId))
    .where(and(eq(chunks.userId, userId), lte(chunks.endMs, startMs), gt(chunks.endMs, startMs - gapMs)))
    .orderBy(desc(chunks.endMs))
    .limit(1);
  const text = prev?.text.trim() ?? "";
  return text.length > CONTEXT_CHARS ? `…${text.slice(-CONTEXT_CHARS)}` : text;
}

// --- 2. Conversations ---------------------------------------------------------

export type ChunkRow = {
  id: string;
  startMs: number;
  endMs: number;
  status: string;
  attempts: number;
  transcriptId: string | null;
};

export type ChunkGroup = { startMs: number; endMs: number; chunkIds: string[]; contentHash: string; transcribed: boolean };

const gaveUp = (c: ChunkRow) => c.status === "failed" && c.attempts >= MAX_ATTEMPTS;

/**
 * Chunks (sorted by start) → conversations: a new one starts when the silence
 * since the previous chunk is at least [gapMs]. The hash covers the chunks and
 * their transcripts, so it changes exactly when the summary would.
 */
export function groupChunks(rows: ChunkRow[], gapMs: number): ChunkGroup[] {
  const groups: ChunkRow[][] = [];
  let endMs = -Infinity;
  for (const r of rows) {
    if (!groups.length || r.startMs - endMs >= gapMs) groups.push([]);
    groups[groups.length - 1].push(r);
    endMs = Math.max(endMs, r.endMs);
  }
  return groups.map((g) => ({
    startMs: g[0].startMs,
    endMs: Math.max(...g.map((r) => r.endMs)),
    chunkIds: g.map((r) => r.id),
    contentHash: sha(g.map((r) => `${r.id}:${r.transcriptId ?? (gaveUp(r) ? "x" : "-")}`).join(",")),
    transcribed: g.every((r) => r.status === "done" || gaveUp(r)),
  }));
}

async function rebuildDirtyDays(ctx: Ctx): Promise<number> {
  const dirty = await ctx.db
    .select({ day: days.day, version: days.version })
    .from(days)
    .where(and(eq(days.userId, ctx.userId), eq(days.dirty, true)))
    .limit(5);
  for (const d of dirty) {
    await rebuildDay(ctx, d.day, d.version);
    ctx.report.rebuiltDays++;
  }
  return dirty.length;
}

async function rebuildDay(ctx: Ctx, day: string, version: number): Promise<void> {
  const { db, userId, settings, now } = ctx;
  const inDay = and(eq(chunks.userId, userId), eq(chunks.day, day));
  const rows = await db
    .select({ id: chunks.id, startMs: chunks.startMs, endMs: chunks.endMs, audioMs: chunks.audioMs, status: chunks.status, attempts: chunks.attempts, transcriptId: chunks.transcriptId })
    .from(chunks)
    .where(inDay)
    .orderBy(asc(chunks.startMs));
  const old = await db.select().from(conversations).where(and(eq(conversations.userId, userId), eq(conversations.day, day)));

  if (!rows.length) {
    if (old.length) await db.delete(conversations).where(inArray(conversations.id, old.map((c) => c.id)));
    await db.delete(days).where(and(eq(days.userId, userId), eq(days.day, day), eq(days.version, version)));
    return;
  }

  const groups = groupChunks(rows, settings.days.conversationGapMinutes * 60_000);
  for (const g of groups) {
    if (old.some((o) => o.contentHash === g.contentHash)) continue;
    // Keep showing the old summary of the conversation this grew from until the new one is ready.
    const prev = old
      .filter((o) => o.summary)
      .map((o) => ({ o, shared: o.chunkIds.filter((id) => g.chunkIds.includes(id)).length }))
      .filter((x) => x.shared > 0)
      .sort((a, b) => b.shared - a.shared)[0]?.o;
    await db
      .insert(conversations)
      .values({
        userId,
        day,
        startMs: g.startMs,
        endMs: g.endMs,
        chunkIds: g.chunkIds,
        contentHash: g.contentHash,
        transcribed: g.transcribed,
        title: prev?.title ?? null,
        summary: prev?.summary ?? null,
        provider: prev?.provider ?? null,
        model: prev?.model ?? null,
        summarizedHash: prev?.summarizedHash ?? null,
      })
      // Same chunks under another day (the time zone changed): move the row here, summary and all.
      .onConflictDoUpdate({
        target: [conversations.userId, conversations.contentHash],
        set: { day, startMs: g.startMs, endMs: g.endMs, transcribed: g.transcribed },
      });
  }
  const keep = new Set(groups.map((g) => g.contentHash));
  const stale = old.filter((o) => !keep.has(o.contentHash)).map((o) => o.id);
  if (stale.length) await db.delete(conversations).where(inArray(conversations.id, stale));

  // Clears dirty only if no upload or transcript changed the day meanwhile.
  await db
    .update(days)
    .set({
      dirty: false,
      startMs: rows[0].startMs,
      endMs: Math.max(...rows.map((r) => r.endMs)),
      audioMs: rows.reduce((sum, r) => sum + r.audioMs, 0),
      chunkCount: rows.length,
      conversationCount: groups.length,
      updatedAt: new Date(now()),
    })
    .where(and(eq(days.userId, userId), eq(days.day, day), eq(days.version, version)));
}

// --- 3. Conversation summaries -----------------------------------------------

async function summarizeConversations(ctx: Ctx): Promise<number> {
  const { db, userId, settings, now } = ctx;
  const gapMs = settings.days.conversationGapMinutes * 60_000;
  const forcedDays = (
    await db.select({ day: days.day }).from(days).where(and(eq(days.userId, userId), eq(days.summarizeNow, true)))
  ).map((d) => d.day);
  const candidates = await db
    .select()
    .from(conversations)
    .where(
      and(
        eq(conversations.userId, userId),
        eq(conversations.transcribed, true),
        or(isNull(conversations.summarizedHash), ne(conversations.summarizedHash, conversations.contentHash)),
        lt(conversations.attempts, MAX_ATTEMPTS),
        // Closed: no speech for a whole gap since it ended (or the day is asked for now).
        forcedDays.length ? or(lt(conversations.endMs, now() - gapMs), inArray(conversations.day, forcedDays)) : lt(conversations.endMs, now() - gapMs),
      ),
    )
    .orderBy(asc(conversations.startMs))
    .limit(10);
  const due = candidates.filter((c) => c.attempts === 0 || c.updatedAt.getTime() <= now() - retryDelayMs(c.attempts)).slice(0, 2);
  for (const c of due) await summarizeConversation(ctx, c);
  return due.length;
}

async function summarizeConversation(ctx: Ctx, c: typeof conversations.$inferSelect): Promise<void> {
  const { db, secret, userId, settings, report, deps, now } = ctx;
  const tz = settings.days.timezone;
  const current = and(eq(conversations.id, c.id), eq(conversations.contentHash, c.contentHash));
  try {
    const parts = await db
      .select({ startMs: chunks.startMs, text: transcripts.text })
      .from(chunks)
      .leftJoin(transcripts, eq(transcripts.id, chunks.transcriptId))
      .where(and(eq(chunks.userId, userId), inArray(chunks.id, c.chunkIds)))
      .orderBy(asc(chunks.startMs));
    const lines = parts.filter((p) => p.text?.trim()).map((p) => `[${clock(p.startMs, tz)}] ${p.text!.trim()}`);
    if (!lines.length) {
      await db
        .update(conversations)
        .set({ empty: true, title: null, summary: null, provider: null, model: null, summarizedHash: c.contentHash, attempts: 0, error: null, updatedAt: new Date(now()) })
        .where(current);
    } else {
      const provider = summaryProvider(settings.summary.provider);
      const apiKey = await requireKey(db, secret, userId, provider.keyProvider);
      const result = await provider.summarize(
        { model: settings.summary.model, instructions: settings.days.conversationInstructions, text: lines.join("\n"), effort: settings.summary.effort },
        apiKey,
        deps,
      );
      const { title, body } = splitTitle(result.text);
      await db
        .update(conversations)
        .set({
          empty: false,
          title,
          summary: result.incomplete ? `${body}\n\n[cut short: ${result.incomplete}]` : body,
          provider: provider.id,
          model: settings.summary.model,
          summarizedHash: c.contentHash,
          attempts: 0,
          error: null,
          updatedAt: new Date(now()),
        })
        .where(current);
    }
    report.conversations++;
  } catch (e) {
    const msg = message(e);
    await logServer(db, userId, "error", `processing: summarizing conversation ${c.day} ${clock(c.startMs, tz)} failed`, e, {
      conversationId: c.id,
    });
    await db
      .update(conversations)
      .set({ attempts: sql`${conversations.attempts} + 1`, error: msg, updatedAt: new Date(now()) })
      .where(current);
    report.errors.push(`conversation ${c.day} ${clock(c.startMs, tz)}: ${msg}`);
  }
  await touchDay(db, userId, c.day, now());
}

/** The app re-fetches a day when its updatedAt changes. */
async function touchDay(db: Db, userId: string, day: string, nowMs: number): Promise<void> {
  await db.update(days).set({ updatedAt: new Date(nowMs) }).where(and(eq(days.userId, userId), eq(days.day, day)));
}

/** The model is asked for "title line, empty line, Markdown". Tolerates "# Title" or "**Title**". */
export function splitTitle(text: string): { title: string | null; body: string } {
  const lines = text.trim().split(/\r?\n/);
  const first = (lines[0] ?? "")
    .replace(/^#+\s*/, "")
    .replace(/^\*\*(.*)\*\*$/, "$1")
    .replace(/^(title|název|nadpis)\s*:\s*/i, "")
    .replace(/^["„“'](.*)["“”']$/, "$1")
    .trim();
  const body = lines.slice(1).join("\n").trim();
  if (!body) return { title: null, body: text.trim() };
  return { title: first.slice(0, 160) || null, body };
}

// --- 4. Day summaries ---------------------------------------------------------

/** Changes when any conversation of the day changes or gets a new summary. */
export function dayContentHash(convs: { contentHash: string; empty: boolean; summary: string | null }[]): string {
  return sha(convs.map((c) => `${c.contentHash}:${c.empty ? "E" : sha(c.summary ?? "")}`).join(","));
}

async function summarizeDays(ctx: Ctx): Promise<number> {
  const { db, userId, settings, now } = ctx;
  const today = dayKey(now(), settings.days.timezone);
  const candidates = await db
    .select()
    .from(days)
    .where(
      and(
        eq(days.userId, userId),
        eq(days.dirty, false),
        gt(days.chunkCount, 0),
        lt(days.attempts, MAX_ATTEMPTS),
        or(lt(days.day, today), eq(days.summarizeNow, true)),
      ),
    )
    .orderBy(desc(days.day))
    .limit(20);
  let did = 0;
  for (const d of candidates) {
    if (did >= 2) break;
    if (d.attempts > 0 && d.updatedAt.getTime() > now() - retryDelayMs(d.attempts)) continue;
    const convs = await db
      .select()
      .from(conversations)
      .where(and(eq(conversations.userId, userId), eq(conversations.day, d.day)))
      .orderBy(asc(conversations.startMs));
    if (!convs.length || convs.some((c) => c.summarizedHash !== c.contentHash)) continue; // not ready yet
    const hash = dayContentHash(convs);
    if (d.summarizedHash === hash) {
      if (d.summarizeNow) await db.update(days).set({ summarizeNow: false }).where(and(eq(days.userId, userId), eq(days.day, d.day)));
      continue;
    }
    did++;
    await summarizeDay(ctx, d, convs, hash);
  }
  return did;
}

async function summarizeDay(ctx: Ctx, d: typeof days.$inferSelect, convs: (typeof conversations.$inferSelect)[], hash: string): Promise<void> {
  const { db, secret, userId, settings, report, deps, now } = ctx;
  const tz = settings.days.timezone;
  const where = and(eq(days.userId, userId), eq(days.day, d.day));
  try {
    const material = convs
      .filter((c) => !c.empty && c.summary)
      .map((c) => `[${clock(c.startMs, tz)}–${clock(c.endMs, tz)}] ${c.title ?? ""}\n${c.summary}`);
    if (!material.length) {
      await db
        .update(days)
        .set({ title: null, summary: null, provider: null, model: null, summarizedHash: hash, summarizeNow: false, attempts: 0, error: null, updatedAt: new Date(now()) })
        .where(where);
    } else {
      const provider = summaryProvider(settings.summary.provider);
      const apiKey = await requireKey(db, secret, userId, provider.keyProvider);
      const result = await provider.summarize(
        { model: settings.summary.model, instructions: settings.days.dayInstructions, text: `${d.day}\n\n${material.join("\n\n")}`, effort: settings.summary.effort },
        apiKey,
        deps,
      );
      const { title, body } = splitTitle(result.text);
      await db
        .update(days)
        .set({
          title,
          summary: result.incomplete ? `${body}\n\n[cut short: ${result.incomplete}]` : body,
          provider: provider.id,
          model: settings.summary.model,
          summarizedHash: hash,
          summarizeNow: false,
          attempts: 0,
          error: null,
          updatedAt: new Date(now()),
        })
        .where(where);
    }
    report.days++;
  } catch (e) {
    const msg = message(e);
    await logServer(db, userId, "error", `processing: summarizing day ${d.day} failed`, e);
    await db
      .update(days)
      .set({ attempts: sql`${days.attempts} + 1`, error: msg, updatedAt: new Date(now()) })
      .where(where);
    report.errors.push(`day ${d.day}: ${msg}`);
  }
}

// --- Manual actions (admin and app) ------------------------------------------

/** Summarize this day (and its open conversations) on the next run, even if it isn't over. */
export async function requestDaySummary(db: Db, userId: string, day: string): Promise<boolean> {
  const rows = await db
    .update(days)
    .set({ summarizeNow: true, attempts: 0, error: null, updatedAt: new Date() })
    .where(and(eq(days.userId, userId), eq(days.day, day)))
    .returning({ day: days.day });
  return rows.length > 0;
}

/**
 * Transcribes a day's audio again with the current transcription settings
 * (e.g. to compare providers on the same audio). Its transcripts are deleted;
 * conversations and the day summary are rebuilt from the new ones. Returns
 * how many chunks will be transcribed.
 */
export async function retranscribeDay(db: Db, userId: string, day: string): Promise<number> {
  const ofDay = and(eq(chunks.userId, userId), eq(chunks.day, day));
  const rows = await db.select({ transcriptId: chunks.transcriptId }).from(chunks).where(ofDay);
  if (!rows.length) return 0;
  await db.update(chunks).set({ status: "pending", attempts: 0, error: null, transcriptId: null, updatedAt: new Date() }).where(ofDay);
  const ids = rows.flatMap((r) => (r.transcriptId ? [r.transcriptId] : []));
  if (ids.length) await db.delete(transcripts).where(and(eq(transcripts.userId, userId), inArray(transcripts.id, ids)));
  await db.update(days).set({ attempts: 0, error: null }).where(and(eq(days.userId, userId), eq(days.day, day)));
  await markDaysDirty(db, userId, [day]);
  return rows.length;
}

/** Give everything that failed for good a fresh set of attempts. */
export async function retryFailed(db: Db, userId: string): Promise<void> {
  await db.update(chunks).set({ attempts: 0, status: "pending" }).where(and(eq(chunks.userId, userId), eq(chunks.status, "failed")));
  await db.update(conversations).set({ attempts: 0 }).where(and(eq(conversations.userId, userId), gt(conversations.attempts, 0)));
  await db.update(days).set({ attempts: 0 }).where(and(eq(days.userId, userId), gt(days.attempts, 0)));
}

/** After the time zone or the conversation gap changed: recompute every chunk's day and rebuild all days. */
export async function rebuildAll(db: Db, userId: string, timezone: string): Promise<void> {
  const rows = await db.select({ id: chunks.id, startMs: chunks.startMs, day: chunks.day }).from(chunks).where(eq(chunks.userId, userId));
  const moved = rows.filter((r) => dayKey(r.startMs, timezone) !== r.day);
  for (const r of moved) await db.update(chunks).set({ day: dayKey(r.startMs, timezone) }).where(eq(chunks.id, r.id));
  const all = new Set([...rows.map((r) => r.day), ...rows.map((r) => dayKey(r.startMs, timezone))]);
  await markDaysDirty(db, userId, [...all]);
}
