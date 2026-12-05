import "server-only";

import { cookies } from "next/headers";
import { redirect } from "next/navigation";

import { signSession, verifySession, type SessionPayload } from "./crypto";
import { appSecret } from "./env";

const COOKIE = "pendalt_session";
const MAX_AGE_SEC = 30 * 24 * 3600;

export async function startSession(sub: string): Promise<void> {
  const now = Math.floor(Date.now() / 1000);
  const token = signSession({ sub, iat: now, exp: now + MAX_AGE_SEC }, appSecret());
  (await cookies()).set(COOKIE, token, {
    httpOnly: true,
    secure: process.env.NODE_ENV === "production",
    sameSite: "lax",
    path: "/",
    maxAge: MAX_AGE_SEC,
  });
}

export async function endSession(): Promise<void> {
  (await cookies()).delete(COOKIE);
}

export async function readSession(): Promise<SessionPayload | null> {
  const token = (await cookies()).get(COOKIE)?.value;
  let secret: string;
  try {
    secret = appSecret();
  } catch {
    return null; // misconfigured: the login page explains
  }
  return verifySession(token, secret, Math.floor(Date.now() / 1000));
}

/** For admin pages and actions: the session, or a redirect to the login page. */
export async function requireSession(): Promise<SessionPayload> {
  const s = await readSession();
  if (!s) redirect("/login");
  return s;
}
