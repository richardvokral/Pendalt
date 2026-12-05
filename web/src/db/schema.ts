import { sql } from "drizzle-orm";
import {
  index,
  integer,
  jsonb,
  pgTable,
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
    /** 'playground' now; 'phone' once the phone uploads. */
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
