import { AwsClient } from "aws4fetch";
import { and, eq } from "drizzle-orm";
import { z } from "zod";

import { audioObjects, providerKeys } from "@/db/schema";
import type { Db } from "@/db/types";
import { decryptSecret, encryptSecret, keyHint } from "./crypto";

/**
 * Where uploaded audio lives. Neon Object Storage (S3 API) once it is set up on
 * the admin's Storage page; until then the database, so the phone can upload
 * from day one. Each chunk records which store holds it, so switching later
 * needs no migration.
 */
export type StoreKind = "db" | "s3";

export interface AudioStore {
  kind: StoreKind;
  put(key: string, bytes: Uint8Array, contentType: string): Promise<void>;
  get(key: string): Promise<Uint8Array>;
  delete(key: string): Promise<void>;
}

/** Audio in the audio_objects table, base64 (works the same on Neon HTTP and PGlite). */
export function dbAudioStore(db: Db, userId: string): AudioStore {
  return {
    kind: "db",
    async put(key, bytes, contentType) {
      const base64 = Buffer.from(bytes).toString("base64");
      await db
        .insert(audioObjects)
        .values({ key, userId, contentType, base64 })
        .onConflictDoUpdate({ target: audioObjects.key, set: { base64, contentType } });
    },
    async get(key) {
      const [row] = await db
        .select({ base64: audioObjects.base64 })
        .from(audioObjects)
        .where(and(eq(audioObjects.key, key), eq(audioObjects.userId, userId)))
        .limit(1);
      if (!row) throw new Error(`audio ${key} is missing from the database`);
      return new Uint8Array(Buffer.from(row.base64, "base64"));
    },
    async delete(key) {
      await db.delete(audioObjects).where(and(eq(audioObjects.key, key), eq(audioObjects.userId, userId)));
    },
  };
}

// --- Neon Object Storage (S3 API: SigV4, path-style URLs) -------------------

export const storageConfigSchema = z.object({
  endpoint: z
    .string()
    .trim()
    .url("the endpoint is a URL like https://br-….storage….neon.tech")
    .refine((u) => u.startsWith("https://"), "the endpoint must start with https://")
    .transform((u) => u.replace(/\/+$/, "")),
  region: z.string().trim().min(1).max(40),
  bucket: z
    .string()
    .trim()
    .regex(/^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$/, "bucket names are 3–63 lowercase letters, digits, dots or dashes"),
  accessKeyId: z.string().trim().min(8).max(200),
  secretAccessKey: z.string().trim().min(8).max(400),
});
export type StorageConfig = z.infer<typeof storageConfigSchema>;

/** Stored in provider_keys under this name, encrypted like the API keys. */
const STORAGE_ROW = "storage";
const context = (userId: string) => `provider-key:${userId}:${STORAGE_ROW}`;

export async function getStorageConfig(db: Db, secret: string, userId: string): Promise<StorageConfig | null> {
  const [row] = await db
    .select({ ciphertext: providerKeys.ciphertext })
    .from(providerKeys)
    .where(and(eq(providerKeys.userId, userId), eq(providerKeys.provider, STORAGE_ROW)))
    .limit(1);
  if (!row) return null;
  let json: string;
  try {
    json = decryptSecret(row.ciphertext, secret, context(userId));
  } catch {
    throw new Error("The stored storage settings can't be decrypted (was APP_SECRET changed?). Enter them again.");
  }
  return storageConfigSchema.parse(JSON.parse(json));
}

export async function setStorageConfig(db: Db, secret: string, userId: string, config: StorageConfig): Promise<void> {
  const ciphertext = encryptSecret(JSON.stringify(config), secret, context(userId));
  const hint = `${config.bucket} · ${keyHint(config.accessKeyId)}`;
  await db
    .insert(providerKeys)
    .values({ userId, provider: STORAGE_ROW, ciphertext, hint })
    .onConflictDoUpdate({ target: [providerKeys.userId, providerKeys.provider], set: { ciphertext, hint, updatedAt: new Date() } });
}

export async function deleteStorageConfig(db: Db, userId: string): Promise<void> {
  await db.delete(providerKeys).where(and(eq(providerKeys.userId, userId), eq(providerKeys.provider, STORAGE_ROW)));
}

export function s3AudioStore(config: StorageConfig, fetchFn: typeof fetch = fetch): AudioStore {
  const aws = new AwsClient({
    accessKeyId: config.accessKeyId,
    secretAccessKey: config.secretAccessKey,
    service: "s3",
    region: config.region,
    retries: 2,
  });
  const url = (key: string) => `${config.endpoint}/${encodeURIComponent(config.bucket)}/${key.split("/").map(encodeURIComponent).join("/")}`;
  const call = async (
    what: string,
    key: string,
    init: { method: string; body?: Uint8Array; headers?: Record<string, string> },
    ok: (s: number) => boolean = (s) => s >= 200 && s < 300,
  ) => {
    // Sign the headers only (S3 payloads go UNSIGNED-PAYLOAD), then send the
    // bytes ourselves. Never pass the signed Request to fetch: Next.js rebuilds
    // a Request from its body stream, which goes out as Transfer-Encoding:
    // chunked, and Neon Object Storage answers 501 NotImplemented. A byte body
    // goes out with a Content-Length.
    const signed = await aws.sign(url(key), { method: init.method, headers: init.headers });
    const res = await fetchFn(signed.url, {
      method: init.method,
      headers: signed.headers,
      body: init.body as BodyInit | undefined,
      cache: "no-store",
    });
    if (!ok(res.status)) {
      const body = (await res.text().catch(() => "")).slice(0, 300);
      throw new Error(`Object storage ${what} ${key}: HTTP ${res.status} ${body}`);
    }
    return res;
  };
  return {
    kind: "s3",
    async put(key, bytes, contentType) {
      await call("upload", key, { method: "PUT", body: bytes, headers: { "content-type": contentType } });
    },
    async get(key) {
      const res = await call("download", key, { method: "GET" });
      return new Uint8Array(await res.arrayBuffer());
    },
    async delete(key) {
      await call("delete", key, { method: "DELETE" }, (s) => (s >= 200 && s < 300) || s === 404);
    },
  };
}

/** Upload, read back and delete a small object: proves the settings work before they are saved. */
export async function testAudioStore(store: AudioStore): Promise<void> {
  const key = `pendalt-check/${crypto.randomUUID()}.txt`;
  const bytes = new TextEncoder().encode("pendalt storage check");
  await store.put(key, bytes, "text/plain");
  const back = await store.get(key);
  await store.delete(key);
  if (Buffer.compare(Buffer.from(back), Buffer.from(bytes)) !== 0) throw new Error("Object storage returned different bytes");
}

/** The store new uploads go to. */
export async function currentAudioStore(db: Db, secret: string, userId: string, fetchFn?: typeof fetch): Promise<AudioStore> {
  const config = await getStorageConfig(db, secret, userId);
  return config ? s3AudioStore(config, fetchFn) : dbAudioStore(db, userId);
}

/** The store that holds an existing object. */
export async function audioStoreOf(db: Db, secret: string, userId: string, kind: string, fetchFn?: typeof fetch): Promise<AudioStore> {
  if (kind === "db") return dbAudioStore(db, userId);
  if (kind === "s3") {
    const config = await getStorageConfig(db, secret, userId);
    if (!config) throw new Error("This audio is in object storage, but object storage is no longer set up (Storage page).");
    return s3AudioStore(config, fetchFn);
  }
  throw new Error(`unknown audio store "${kind}"`);
}
