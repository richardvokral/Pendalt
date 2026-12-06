import { and, desc, eq, inArray, lt } from "drizzle-orm";
import { z } from "zod";

import { logs, users } from "@/db/schema";
import type { Db } from "@/db/types";

/**
 * One place for problems and events from the server and the phone (the
 * `logs` table): admin → Logs shows them, and they can be read with SQL.
 * Writing a log never throws; a failed write goes to the console.
 */

export const LOG_LEVELS = ["debug", "info", "warning", "error"] as const;
export type LogLevel = (typeof LOG_LEVELS)[number];
export type LogSource = "server" | "app";

/** Entries older than this are deleted. */
export const LOG_KEEP_DAYS = 30;
export const MAX_LOG_MESSAGE = 4000;
export const MAX_LOG_CONTEXT = 8000;

export type LogEntry = {
  source: LogSource;
  level: LogLevel;
  message: string;
  /** When it happened; now if left out. */
  at?: Date;
  deviceId?: string | null;
  context?: Record<string, unknown> | null;
};

export type LogRow = typeof logs.$inferSelect;

const clip = (s: string, max: number) => (s.length > max ? `${s.slice(0, max - 1)}…` : s);

function clipContext(context: Record<string, unknown> | null | undefined): Record<string, unknown> | null {
  if (!context) return null;
  const text = JSON.stringify(context);
  return text.length <= MAX_LOG_CONTEXT ? context : { truncated: clip(text, MAX_LOG_CONTEXT) };
}

/** An error's message, and its stack and causes for the context. */
export function errorDetails(e: unknown): { message: string; context: Record<string, unknown> } {
  if (!(e instanceof Error)) return { message: String(e), context: {} };
  const context: Record<string, unknown> = {};
  if (e.stack) context.stack = clip(e.stack, 3000);
  const causes: string[] = [];
  for (let c: unknown = e.cause, i = 0; c && i < 3; c = c instanceof Error ? c.cause : undefined, i++) {
    causes.push(c instanceof Error ? c.message : String(c));
  }
  if (causes.length) context.cause = causes;
  return { message: e.message, context };
}

export async function writeLogs(db: Db, userId: string, entries: LogEntry[]): Promise<number> {
  const rows = entries.map((e) => ({
    userId,
    source: e.source,
    deviceId: e.deviceId ?? null,
    level: e.level,
    at: e.at ?? new Date(),
    message: clip(e.message, MAX_LOG_MESSAGE),
    context: clipContext(e.context),
  }));
  for (let i = 0; i < rows.length; i += 100) await db.insert(logs).values(rows.slice(i, i + 100));
  return rows.length;
}

/** The owner: who server problems outside any request (admin, background) belong to. */
async function ownerId(db: Db): Promise<string | null> {
  const [owner] = await db.select({ id: users.id }).from(users).where(eq(users.role, "owner")).limit(1);
  return owner?.id ?? null;
}

/**
 * Records a server problem or event: on the console (Vercel's logs) and in
 * the logs table. [what] says where ("api/v1/chunks", "processing: …"); an
 * error adds its message, stack and causes. Never throws.
 */
export async function logServer(
  db: Db,
  userId: string | null,
  level: LogLevel,
  what: string,
  error?: unknown,
  context?: Record<string, unknown>,
): Promise<void> {
  const consoleFn = level === "error" ? console.error : level === "warning" ? console.warn : console.log;
  if (error === undefined) consoleFn(what, context ?? "");
  else consoleFn(`${what}:`, error, context ?? "");
  try {
    const owner = userId ?? (await ownerId(db));
    if (!owner) return;
    const details = error === undefined ? null : errorDetails(error);
    await writeLogs(db, owner, [
      {
        source: "server",
        level,
        message: details ? `${what}: ${details.message}` : what,
        context: { ...details?.context, ...context },
      },
    ]);
  } catch (e) {
    console.error("logs: could not record a server log entry:", e);
  }
}

/** Deletes entries older than [LOG_KEEP_DAYS]. */
export async function pruneLogs(db: Db, userId: string, nowMs = Date.now()): Promise<number> {
  const cutoff = new Date(nowMs - LOG_KEEP_DAYS * 24 * 3600 * 1000);
  const gone = await db
    .delete(logs)
    .where(and(eq(logs.userId, userId), lt(logs.at, cutoff)))
    .returning({ id: logs.id });
  return gone.length;
}

/** The newest entries, optionally only one source and at least one level. */
export async function listLogs(
  db: Db,
  userId: string,
  opts: { source?: LogSource; minLevel?: LogLevel; limit?: number } = {},
): Promise<LogRow[]> {
  const conditions = [eq(logs.userId, userId)];
  if (opts.source) conditions.push(eq(logs.source, opts.source));
  if (opts.minLevel) conditions.push(inArray(logs.level, LOG_LEVELS.slice(LOG_LEVELS.indexOf(opts.minLevel))));
  return db
    .select()
    .from(logs)
    .where(and(...conditions))
    .orderBy(desc(logs.at), desc(logs.createdAt))
    .limit(Math.min(opts.limit ?? 300, 1000));
}

/** One upload from the phone: its newest log lines (debug lines stay on the phone). */
export const MAX_APP_LOG_ENTRIES = 500;

const appLogBatch = z.object({
  /** About the phone and app, added to every entry's context. */
  app: z.record(z.string(), z.unknown()).optional(),
  entries: z
    .array(
      z.object({
        at: z.number().int(),
        level: z.enum(LOG_LEVELS),
        message: z.string(),
        context: z.record(z.string(), z.unknown()).optional(),
      }),
    )
    .max(MAX_APP_LOG_ENTRIES),
});

export class BadLogs extends Error {}

/**
 * Stores a batch of the phone's log lines and deletes entries past
 * [LOG_KEEP_DAYS]. A line stamped implausibly (phone clock off) is stored at
 * the receive time, with the phone's time in its context.
 */
export async function ingestAppLogs(db: Db, userId: string, deviceId: string | null, body: unknown, nowMs = Date.now()): Promise<number> {
  const parsed = appLogBatch.safeParse(body);
  if (!parsed.success) throw new BadLogs(`not a log batch: ${parsed.error.issues.map((i) => `${i.path.join(".")} ${i.message}`).join("; ")}`);
  const { app, entries } = parsed.data;
  const earliest = nowMs - LOG_KEEP_DAYS * 24 * 3600 * 1000;
  const stored = await writeLogs(
    db,
    userId,
    entries.map((e) => {
      const plausible = e.at >= earliest && e.at <= nowMs + 10 * 60 * 1000;
      const context = { ...e.context, ...(app ? { app } : {}), ...(plausible ? {} : { phoneAt: e.at }) };
      return {
        source: "app" as const,
        deviceId,
        level: e.level,
        at: new Date(plausible ? e.at : nowMs),
        message: e.message,
        context: Object.keys(context).length ? context : null,
      };
    }),
  );
  await pruneLogs(db, userId, nowMs);
  return stored;
}
