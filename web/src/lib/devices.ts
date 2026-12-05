import { and, desc, eq, isNull, lt, or } from "drizzle-orm";

import { deviceTokens } from "@/db/schema";
import type { Db } from "@/db/types";
import { newDeviceToken, sha256Hex } from "./crypto";

/** Creates a token for the phone. The plain token is returned once and never stored. */
export async function createDeviceToken(db: Db, userId: string, name: string): Promise<string> {
  const token = newDeviceToken();
  await db.insert(deviceTokens).values({
    userId,
    name: name.trim() || "Phone",
    tokenHash: sha256Hex(token),
    prefix: token.slice(0, 10),
  });
  return token;
}

export async function listDeviceTokens(db: Db, userId: string) {
  return db.select().from(deviceTokens).where(eq(deviceTokens.userId, userId)).orderBy(desc(deviceTokens.createdAt));
}

export async function revokeDeviceToken(db: Db, userId: string, id: string): Promise<void> {
  await db
    .update(deviceTokens)
    .set({ revokedAt: new Date() })
    .where(and(eq(deviceTokens.id, id), eq(deviceTokens.userId, userId), isNull(deviceTokens.revokedAt)));
}

/** `Authorization: Bearer pdt_…` → the token's user, or null. */
export async function authenticateDevice(db: Db, authorization: string | null): Promise<{ userId: string; tokenId: string; name: string } | null> {
  const m = /^Bearer\s+(pdt_[A-Za-z0-9_-]{20,})$/.exec(authorization ?? "");
  if (!m) return null;
  const [row] = await db
    .select()
    .from(deviceTokens)
    .where(and(eq(deviceTokens.tokenHash, sha256Hex(m[1])), isNull(deviceTokens.revokedAt)))
    .limit(1);
  if (!row) return null;
  // Record use, at most every 5 minutes.
  const fiveMinAgo = new Date(Date.now() - 5 * 60_000);
  await db
    .update(deviceTokens)
    .set({ lastUsedAt: new Date() })
    .where(and(eq(deviceTokens.id, row.id), or(isNull(deviceTokens.lastUsedAt), lt(deviceTokens.lastUsedAt, fiveMinAgo))));
  return { userId: row.userId, tokenId: row.id, name: row.name };
}
