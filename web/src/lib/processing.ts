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
import { clock, dayEndMs, dayKey } from "./time";

// Uploaded chunks → transcripts → conversations → day summaries.
//
// Runs after phone requests (Next's after()), so there is no scheduler: each
// upload, and each day-list request while work is due, moves the work along.
// [nextWorkAt] tells the phone when to come back, so with nothing new it
// stays away and the database can sleep. A per-user lease keeps two runs from
// doing the same work. Every step is idempotent and keyed by content hashes,
// so a run cut off half-way only leaves work for the next one.
//
// Each step is a plan (what is due now, and when the rest will be) and the
// work on what is due; the run and [nextWorkAt] read the same plans, so the
// phone is never sent back for work a run would not do.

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

/** What one step would do now, and the earliest time it has more to do (null: nothing waits). */
type Plan<T> = { due: T[]; laterAt: number | null };

const earliest = (a: number | null, b: number): number => (a === null ? b : Math.min(a, b));

/** Sorts [candidates] by when each is due ([dueAt]): now or before, or later. */
function planOf<T>(candidates: T[], dueAt: (c: T) => number, nowMs: number): Plan<T> {
  const plan: Plan<T> = { due: [], laterAt: null };
  for (const c of candidates) {
    const at = dueAt(c);
    if (at <= nowMs) plan.due.push(c);
    else plan.laterAt = earliest(plan.laterAt, at);
  }
  return plan;
}

/** A failure is tried again [retryDelayMs] after it was recorded; a first try is due at once. */
const retryAt = (attempts: number, updatedAt: Date) => (attempts === 0 ? 0 : updatedAt.getTime() + retryDelayMs(attempts));

/**
 * When processing next has something to do for [userId]: [nowMs] if a run
 * would do something now (or one is doing it), a later time if work is waiting
 * for one (an open conversation closing, a retry, a day ending at midnight),
 * or null if nothing waits: then only new audio (or someone asking) brings
 * work. Read-only. The phone calls again at this time instead of every few
 * minutes, so with nothing new the database is not woken.
 */
export async function nextWorkAt(db: Db, userId: string, nowMs = Date.now()): Promise<number | null> {
  const settings = await getSettings(db, userId);
  const plans: Plan<unknown>[] = await Promise.all([
    planTranscription(db, userId, nowMs),
    planRebuilds(db, userId),
    planConversationSummaries(db, userId, settings, nowMs),
    planDaySummaries(db, userId, settings, nowMs),
  ]);
  if (plans.some((p) => p.due.length > 0)) return nowMs;
  return plans.reduce<number | null>((at, p) => (p.laterAt === null ? at : earliest(at, p.laterAt)), null);
}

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

/** New chunks, and failed ones whose retry time came. */
async function planTranscription(db: Db, userId: string, nowMs: number): Promise<Plan<typeof chunks.$inferSelect>> {
  const candidates = await db
    .select()
    .from(chunks)
    .where(and(eq(chunks.userId, userId), or(eq(chunks.status, "pending"), and(eq(chunks.status, "failed"), lt(chunks.attempts, MAX_ATTEMPTS)))))
    .orderBy(asc(chunks.startMs))
    .limit(30);
  return planOf(candidates, (c) => (c.status === "pending" ? 0 : retryAt(c.attempts, c.updatedAt)), nowMs);
}

async function transcribePending(ctx: Ctx): Promise<number> {
  const due = (await planTranscription(ctx.db, ctx.userId, ctx.now())).due.slice(0, 3);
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

/** Days whose chunks changed since their conversations were built: always due. */
async function planRebuilds(db: Db, userId: string): Promise<Plan<{ day: string; version: number }>> {
  const dirty = await db
    .select({ day: days.day, version: days.version })
    .from(days)
    .where(and(eq(days.userId, userId), eq(days.dirty, true)))
    .limit(5);
  return { due: dirty, laterAt: null };
}

async function rebuildDirtyDays(ctx: Ctx): Promise<number> {
  const dirty = (await planRebuilds(ctx.db, ctx.userId)).due;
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

const conversationToSummarize = {
  id: conversations.id,
  day: conversations.day,
  startMs: conversations.startMs,
  endMs: conversations.endMs,
  chunkIds: conversations.chunkIds,
  contentHash: conversations.contentHash,
  attempts: conversations.attempts,
  updatedAt: conversations.updatedAt,
};
type ConversationToSummarize = { [K in keyof typeof conversationToSummarize]: (typeof conversations.$inferSelect)[K] };

/** Transcribed conversations without a current summary, due once closed (and past any retry wait). */
async function planConversationSummaries(db: Db, userId: string, settings: Settings, nowMs: number): Promise<Plan<ConversationToSummarize>> {
  const gapMs = settings.days.conversationGapMinutes * 60_000;
  const forcedDays = new Set(
    (await db.select({ day: days.day }).from(days).where(and(eq(days.userId, userId), eq(days.summarizeNow, true)))).map((d) => d.day),
  );
  const candidates = await db
    .select(conversationToSummarize)
    .from(conversations)
    .where(
      and(
        eq(conversations.userId, userId),
        eq(conversations.transcribed, true),
        or(isNull(conversations.summarizedHash), ne(conversations.summarizedHash, conversations.contentHash)),
        lt(conversations.attempts, MAX_ATTEMPTS),
      ),
    )
    .orderBy(asc(conversations.startMs))
    .limit(50);
  // Closed: no speech for a whole gap since it ended (or its day is asked for now).
  const closedAt = (c: ConversationToSummarize) => (forcedDays.has(c.day) ? 0 : c.endMs + gapMs + 1);
  return planOf(candidates, (c) => Math.max(closedAt(c), retryAt(c.attempts, c.updatedAt)), nowMs);
}

async function summarizeConversations(ctx: Ctx): Promise<number> {
  const due = (await planConversationSummaries(ctx.db, ctx.userId, ctx.settings, ctx.now())).due.slice(0, 2);
  for (const c of due) await summarizeConversation(ctx, c);
  return due.length;
}

async function summarizeConversation(ctx: Ctx, c: ConversationToSummarize): Promise<void> {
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

const conversationOfDay = {
  day: conversations.day,
  startMs: conversations.startMs,
  endMs: conversations.endMs,
  title: conversations.title,
  summary: conversations.summary,
  empty: conversations.empty,
  contentHash: conversations.contentHash,
  summarizedHash: conversations.summarizedHash,
};
type ConversationOfDay = { [K in keyof typeof conversationOfDay]: (typeof conversations.$inferSelect)[K] };
type DayToSummarize = { day: typeof days.$inferSelect; convs: ConversationOfDay[]; hash: string };

/**
 * Days whose conversations are all summarized and whose summary is missing or
 * older than them: due after the day's midnight in the user's time zone (or
 * now, when asked for) and past any retry wait. [upToDate]: days asked for
 * whose summary is already current (their request is cleared).
 */
async function planDaySummaries(
  db: Db,
  userId: string,
  settings: Settings,
  nowMs: number,
): Promise<Plan<DayToSummarize> & { upToDate: string[] }> {
  const tz = settings.days.timezone;
  const candidates = await db
    .select()
    .from(days)
    .where(and(eq(days.userId, userId), eq(days.dirty, false), gt(days.chunkCount, 0), lt(days.attempts, MAX_ATTEMPTS)))
    .orderBy(desc(days.day))
    .limit(21);
  if (!candidates.length) return { due: [], laterAt: null, upToDate: [] };
  const convRows = await db
    .select(conversationOfDay)
    .from(conversations)
    .where(and(eq(conversations.userId, userId), inArray(conversations.day, candidates.map((d) => d.day))))
    .orderBy(asc(conversations.startMs));
  const ready: DayToSummarize[] = [];
  const upToDate: string[] = [];
  for (const d of candidates) {
    const convs = convRows.filter((c) => c.day === d.day);
    if (!convs.length || convs.some((c) => c.summarizedHash !== c.contentHash)) continue; // its conversations come first
    const hash = dayContentHash(convs);
    if (d.summarizedHash === hash) {
      if (d.summarizeNow) upToDate.push(d.day);
      continue;
    }
    ready.push({ day: d, convs, hash });
  }
  const endedAt = (x: DayToSummarize) => (x.day.summarizeNow ? 0 : dayEndMs(x.day.day, tz));
  return { ...planOf(ready, (x) => Math.max(endedAt(x), retryAt(x.day.attempts, x.day.updatedAt)), nowMs), upToDate };
}

async function summarizeDays(ctx: Ctx): Promise<number> {
  const { db, userId } = ctx;
  const plan = await planDaySummaries(db, userId, ctx.settings, ctx.now());
  for (const day of plan.upToDate) await db.update(days).set({ summarizeNow: false }).where(and(eq(days.userId, userId), eq(days.day, day)));
  const due = plan.due.slice(0, 2);
  for (const x of due) await summarizeDay(ctx, x.day, x.convs, x.hash);
  return due.length;
}

async function summarizeDay(ctx: Ctx, d: typeof days.$inferSelect, convs: ConversationOfDay[], hash: string): Promise<void> {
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
