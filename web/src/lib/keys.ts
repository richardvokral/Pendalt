import { and, eq } from "drizzle-orm";

import { providerKeys } from "@/db/schema";
import type { Db } from "@/db/types";
import type { KeyProvider } from "@/providers/types";
import { decryptSecret, encryptSecret, keyHint } from "./crypto";

const context = (userId: string, provider: string) => `provider-key:${userId}:${provider}`;

export type KeyInfo = { provider: string; hint: string; updatedAt: Date };

export async function listKeys(db: Db, userId: string): Promise<KeyInfo[]> {
  return db
    .select({ provider: providerKeys.provider, hint: providerKeys.hint, updatedAt: providerKeys.updatedAt })
    .from(providerKeys)
    .where(eq(providerKeys.userId, userId));
}

export async function setKey(db: Db, secret: string, userId: string, provider: KeyProvider, apiKey: string): Promise<void> {
  const key = apiKey.trim();
  if (key.length < 8 || /\s/.test(key)) throw new Error("That doesn't look like an API key");
  const ciphertext = encryptSecret(key, secret, context(userId, provider));
  const hint = keyHint(key);
  await db
    .insert(providerKeys)
    .values({ userId, provider, ciphertext, hint })
    .onConflictDoUpdate({
      target: [providerKeys.userId, providerKeys.provider],
      set: { ciphertext, hint, updatedAt: new Date() },
    });
}

export async function deleteKey(db: Db, userId: string, provider: KeyProvider): Promise<void> {
  await db.delete(providerKeys).where(and(eq(providerKeys.userId, userId), eq(providerKeys.provider, provider)));
}

/** The plain key, or null if none is stored. Throws a readable error if it can't be decrypted. */
export async function getKey(db: Db, secret: string, userId: string, provider: KeyProvider): Promise<string | null> {
  const [row] = await db
    .select({ ciphertext: providerKeys.ciphertext })
    .from(providerKeys)
    .where(and(eq(providerKeys.userId, userId), eq(providerKeys.provider, provider)))
    .limit(1);
  if (!row) return null;
  try {
    return decryptSecret(row.ciphertext, secret, context(userId, provider));
  } catch {
    throw new Error(`The stored ${provider} key can't be decrypted (was APP_SECRET changed?). Enter it again.`);
  }
}

export async function requireKey(db: Db, secret: string, userId: string, provider: KeyProvider): Promise<string> {
  const k = await getKey(db, secret, userId, provider);
  if (!k) throw new Error(`No ${provider} API key yet: add it on the API keys page`);
  return k;
}
