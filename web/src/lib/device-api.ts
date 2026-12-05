import "server-only";

import { after } from "next/server";

import { getDb } from "@/db";
import type { Db } from "@/db/types";
import { authenticateDevice } from "./devices";
import { appSecret } from "./env";
import { processUser } from "./processing";

export type Device = { userId: string; tokenId: string; name: string };

/** The calling phone, or a 401 response. */
export async function deviceOr401(request: Request): Promise<{ db: Db; device: Device } | Response> {
  const authorization = request.headers.get("authorization");
  if (!authorization) return Response.json({ error: "missing Authorization: Bearer token" }, { status: 401 });
  const db = getDb();
  const device = await authenticateDevice(db, authorization);
  if (!device) return Response.json({ error: "invalid or revoked token" }, { status: 401 });
  return { db, device };
}

/**
 * Moves the user's pending work along after the response is sent (transcribe,
 * group, summarize). Best effort: whatever doesn't finish is picked up by the
 * next request, and the lease keeps parallel runs from overlapping.
 */
export function processAfterResponse(userId: string): void {
  after(async () => {
    try {
      const report = await processUser(getDb(), appSecret(), userId, { budgetMs: 240_000 });
      if (!report.busy && (report.transcribed || report.conversations || report.days || report.errors.length)) {
        console.log("processing:", JSON.stringify(report));
      }
    } catch (e) {
      console.error("processing run failed:", e);
    }
  });
}

export function serverError(where: string, e: unknown): Response {
  console.error(`${where} failed:`, e);
  return Response.json({ error: e instanceof Error ? e.message : String(e) }, { status: 500 });
}
