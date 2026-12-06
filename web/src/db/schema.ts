import { sql } from "drizzle-orm";
import {
  bigint,
  boolean,
  index,
  integer,
  jsonb,
  pgTable,
  primaryKey,
  text,
  timestamp,
  unique,
  uniqueIndex,
  uuid,
} from "drizzle-orm/pg-core";

// Every row that belongs to someone carries user_id, so more users can be
// added later without reshaping the data. Today there is one: the owner, who
// logs in with ADMIN_PASSWORD.

export const users = pgTable(
  "users",
  {
    id: uuid("id").primaryKey().defaultRandom(),
    name: text("name").notNull(),
    /** 'owner' (the ADMIN_PASSWORD login) or 'user'. */
    role: text("role").notNull().default("user"),
    email: text("email").unique(),
    /** For later users with their own password; the owner has none. */
    passwordHash: text("password_hash"),
    createdAt: timestamp("created_at", { withTimezone: true })
      .notNull()
      .defaultNow(),
  },
  // At most one owner, even if two first logins race.
  (t) => [
    uniqueIndex("users_one_owner")
      .on(t.role)
      .where(sql`${t.role} = 'owner'`),
  ],
);

/** Provider API keys (OpenAI, Anthropic, Soniox), AES-256-GCM encrypted with APP_SECRET. */
export const providerKeys = pgTable(
  "provider_keys",
  {
    id: uuid("id").primaryKey().defaultRandom(),
    userId: uuid("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    provider: text("provider").notNull(),
    ciphertext: text("ciphertext").notNull(),
    /** Last 4 characters, to recognise the key. */
    hint: text("hint").notNull(),
    createdAt: timestamp("created_at", { withTimezone: true })
      .notNull()
      .defaultNow(),
    updatedAt: timestamp("updated_at", { withTimezone: true })
      .notNull()
      .defaultNow(),
  },
  (t) => [unique("provider_keys_user_provider").on(t.userId, t.provider)],
);

/** Which transcription and summary provider/model to use, per user (JSON, validated in code). */
export const userSettings = pgTable("user_settings", {
  userId: uuid("user_id")
    .primaryKey()
    .references(() => users.id, { onDelete: "cascade" }),
  value: jsonb("value").notNull(),
  updatedAt: timestamp("updated_at", { withTimezone: true })
    .notNull()
    .defaultNow(),
});

/** Tokens the phone uses to call the API. Only a SHA-256 hash is stored. */
export const deviceTokens = pgTable("device_tokens", {
  id: uuid("id").primaryKey().defaultRandom(),
  userId: uuid("user_id")
    .notNull()
    .references(() => users.id, { onDelete: "cascade" }),
  name: text("name").notNull(),
  tokenHash: text("token_hash").notNull().unique(),
  /** First characters of the token, to recognise it. */
  prefix: text("prefix").notNull(),
  createdAt: timestamp("created_at", { withTimezone: true })
    .notNull()
    .defaultNow(),
  lastUsedAt: timestamp("last_used_at", { withTimezone: true }),
  revokedAt: timestamp("revoked_at", { withTimezone: true }),
});

export const transcripts = pgTable(
  "transcripts",
  {
    id: uuid("id").primaryKey().defaultRandom(),
    userId: uuid("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    /** 'playground' or 'phone'. */
    source: text("source").notNull(),
    sourceName: text("source_name"),
    /** When the audio was recorded, if known. */
    recordedAt: timestamp("recorded_at", { withTimezone: true }),
    audioBytes: integer("audio_bytes"),
    audioMs: integer("audio_ms"),
    provider: text("provider").notNull(),
    model: text("model").notNull(),
    languages: jsonb("languages")
      .$type<string[]>()
      .notNull()
      .default(sql`'[]'::jsonb`),
    text: text("text").notNull(),
    /** Speaker turns with times, when the provider returns them. */
    segments: jsonb("segments"),
    /** The options the request was made with. */
    options: jsonb("options"),
    elapsedMs: integer("elapsed_ms").notNull(),
    createdAt: timestamp("created_at", { withTimezone: true })
      .notNull()
      .defaultNow(),
  },
  (t) => [index("transcripts_user_created").on(t.userId, t.createdAt)],
);

export const summaries = pgTable(
  "summaries",
  {
    id: uuid("id").primaryKey().defaultRandom(),
    userId: uuid("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    transcriptIds: jsonb("transcript_ids").$type<string[]>().notNull(),
    provider: text("provider").notNull(),
    model: text("model").notNull(),
    instructions: text("instructions").notNull(),
    text: text("text").notNull(),
    usage: jsonb("usage"),
    elapsedMs: integer("elapsed_ms").notNull(),
    createdAt: timestamp("created_at", { withTimezone: true })
      .notNull()
      .defaultNow(),
  },
  (t) => [index("summaries_user_created").on(t.userId, t.createdAt)],
);

// ---------------------------------------------------------------------------
// Phone sync: audio chunks → transcripts → conversations → days.
// The phone uploads one stretch of speech at a time (a "chunk", Ogg Opus, up
// to a few minutes) with its exact start/end time. Everything after that is
// done here, and the app shows the same rows the admin shows.
// ---------------------------------------------------------------------------

const ms = (name: string) => bigint(name, { mode: "number" });

/** One uploaded stretch of audio, placed on the timeline by its own times. */
export const chunks = pgTable(
  "chunks",
  {
    id: uuid("id").primaryKey().defaultRandom(),
    userId: uuid("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    deviceId: uuid("device_id").references(() => deviceTokens.id, { onDelete: "set null" }),
    /** First and last audio moment, epoch ms (end = last frame's end). */
    startMs: ms("start_ms").notNull(),
    endMs: ms("end_ms").notNull(),
    /** Local date (yyyy-mm-dd) of startMs in the user's time zone. */
    day: text("day").notNull(),
    frames: integer("frames").notNull(),
    audioMs: integer("audio_ms").notNull(),
    bytes: integer("bytes").notNull(),
    sha256: text("sha256").notNull(),
    /** Where the Ogg file is: 'db' (audio_objects) or 's3' (Neon Object Storage). */
    audioStore: text("audio_store").notNull(),
    audioKey: text("audio_key").notNull(),
    /** 'pending' → 'done' | 'failed' (retried, see attempts). */
    status: text("status").notNull().default("pending"),
    attempts: integer("attempts").notNull().default(0),
    error: text("error"),
    transcriptId: uuid("transcript_id").references(() => transcripts.id, { onDelete: "set null" }),
    createdAt: timestamp("created_at", { withTimezone: true }).notNull().defaultNow(),
    updatedAt: timestamp("updated_at", { withTimezone: true }).notNull().defaultNow(),
  },
  (t) => [
    index("chunks_user_start").on(t.userId, t.startMs),
    index("chunks_user_day").on(t.userId, t.day),
    index("chunks_user_status").on(t.userId, t.status),
  ],
);

/** Audio kept in the database while no object storage is set up (base64). */
export const audioObjects = pgTable("audio_objects", {
  key: text("key").primaryKey(),
  userId: uuid("user_id")
    .notNull()
    .references(() => users.id, { onDelete: "cascade" }),
  contentType: text("content_type").notNull(),
  base64: text("base64").notNull(),
  createdAt: timestamp("created_at", { withTimezone: true }).notNull().defaultNow(),
});

/** Chunks of one day with less than the configured gap between them. */
export const conversations = pgTable(
  "conversations",
  {
    id: uuid("id").primaryKey().defaultRandom(),
    userId: uuid("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    day: text("day").notNull(),
    startMs: ms("start_ms").notNull(),
    endMs: ms("end_ms").notNull(),
    chunkIds: jsonb("chunk_ids").$type<string[]>().notNull(),
    /** Hash of the chunks and their transcripts; a new one means "summarize again". */
    contentHash: text("content_hash").notNull(),
    /** All chunks transcribed (done, or failed for good). */
    transcribed: boolean("transcribed").notNull().default(false),
    title: text("title"),
    summary: text("summary"),
    provider: text("provider"),
    model: text("model"),
    /** contentHash the summary was made from. */
    summarizedHash: text("summarized_hash"),
    /** 'empty' when the transcripts hold no words. */
    empty: boolean("empty").notNull().default(false),
    attempts: integer("attempts").notNull().default(0),
    error: text("error"),
    createdAt: timestamp("created_at", { withTimezone: true }).notNull().defaultNow(),
    updatedAt: timestamp("updated_at", { withTimezone: true }).notNull().defaultNow(),
  },
  (t) => [
    unique("conversations_user_hash").on(t.userId, t.contentHash),
    index("conversations_user_day").on(t.userId, t.day),
  ],
);

/** One row per local day with audio: stats, and the day summary. */
export const days = pgTable(
  "days",
  {
    userId: uuid("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    day: text("day").notNull(),
    /** Chunks changed since the conversations were last rebuilt. */
    dirty: boolean("dirty").notNull().default(true),
    /** +1 on every change: rebuilding clears dirty only if nothing changed meanwhile. */
    version: integer("version").notNull().default(0),
    startMs: ms("start_ms"),
    endMs: ms("end_ms"),
    audioMs: integer("audio_ms").notNull().default(0),
    chunkCount: integer("chunk_count").notNull().default(0),
    conversationCount: integer("conversation_count").notNull().default(0),
    /** Hash of the conversation summaries; a new one means "summarize the day again". */
    contentHash: text("content_hash"),
    title: text("title"),
    summary: text("summary"),
    provider: text("provider"),
    model: text("model"),
    summarizedHash: text("summarized_hash"),
    /** Summarize before the day is over (asked for in the admin or the app). */
    summarizeNow: boolean("summarize_now").notNull().default(false),
    attempts: integer("attempts").notNull().default(0),
    error: text("error"),
    /** Bumped whenever anything the app shows changes, so it knows to fetch the day again. */
    updatedAt: timestamp("updated_at", { withTimezone: true }).notNull().defaultNow(),
  },
  (t) => [primaryKey({ name: "days_pk", columns: [t.userId, t.day] })],
);

/** Short-lived locks, so two requests never process the same user at once. */
export const leases = pgTable(
  "leases",
  {
    userId: uuid("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    name: text("name").notNull(),
    until: timestamp("until", { withTimezone: true }).notNull(),
  },
  (t) => [primaryKey({ name: "leases_pk", columns: [t.userId, t.name] })],
);

/**
 * Problems and events from the server and the phone, newest first, so they
 * can be read in one place (admin → Logs, or SQL). Kept for 30 days.
 */
export const logs = pgTable(
  "logs",
  {
    id: uuid("id").primaryKey().defaultRandom(),
    userId: uuid("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    /** 'server' or 'app'. */
    source: text("source").notNull(),
    /** The phone that sent it (app entries). */
    deviceId: uuid("device_id").references(() => deviceTokens.id, { onDelete: "set null" }),
    /** 'debug' | 'info' | 'warning' | 'error'. */
    level: text("level").notNull(),
    /** When it happened (the phone's clock for app entries). */
    at: timestamp("at", { withTimezone: true }).notNull(),
    message: text("message").notNull(),
    /** Details: where, stack, ids, app build. */
    context: jsonb("context"),
    createdAt: timestamp("created_at", { withTimezone: true }).notNull().defaultNow(),
  },
  (t) => [index("logs_user_at_idx").on(t.userId, t.at)],
);
