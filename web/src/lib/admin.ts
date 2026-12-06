import "server-only";

import { after } from "next/server";

import { getDb } from "@/db";
import type { Db } from "@/db/types";
import { appSecret } from "./env";
import { logServer } from "./logs";
import { requireSession } from "./session";
import { userForSession, type AppUser } from "./users";

export type AdminContext = { db: Db; user: AppUser; secret: string };

/**
 * For every admin page and Server Action: checks the session (redirects to
 * /login without one) and resolves the user. Throws a readable error when the
 * database isn't migrated yet (the overview page says what to do).
 */
export async function adminContext(): Promise<AdminContext> {
  const session = await requireSession();
  const db = getDb();
  let user: AppUser | null;
  try {
    user = await userForSession(db, session.sub);
  } catch (e) {
    throw new Error(`The database isn't ready (${e instanceof Error ? e.message : e}). Apply migrations on the Overview page.`, {
      cause: e,
    });
  }
  if (!user) throw new Error("This session's user no longer exists; log in again.");
  return { db, user, secret: appSecret() };
}

/** Error text for an action result; the error goes to the logs table (the owner's) after the response. */
export function failure(what: string, e: unknown): { error: string } {
  after(() => logServer(getDb(), null, "error", `admin: ${what} failed`, e));
  const msg = e instanceof Error ? e.message : String(e);
  return { error: `${what} failed: ${msg}` };
}
