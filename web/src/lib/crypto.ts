import { createCipheriv, createDecipheriv, createHash, createHmac, hkdfSync, randomBytes, timingSafeEqual } from "node:crypto";

// Pure helpers (no Next.js imports) so they are unit-tested directly.

function key(secret: string, purpose: string): Buffer {
  return Buffer.from(hkdfSync("sha256", Buffer.from(secret, "utf8"), Buffer.from("pendalt"), Buffer.from(purpose), 32));
}

const b64 = (b: Buffer) => b.toString("base64url");
const unb64 = (s: string) => Buffer.from(s, "base64url");

/**
 * AES-256-GCM with a key derived from APP_SECRET. [context] (e.g. user id and
 * provider) is authenticated, so a ciphertext copied to another row won't
 * decrypt. Format: `v1.<iv>.<tag>.<ciphertext>`.
 */
export function encryptSecret(plaintext: string, secret: string, context: string): string {
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key(secret, "provider-keys"), iv);
  cipher.setAAD(Buffer.from(context, "utf8"));
  const ct = Buffer.concat([cipher.update(plaintext, "utf8"), cipher.final()]);
  return ["v1", b64(iv), b64(cipher.getAuthTag()), b64(ct)].join(".");
}

/** Throws if the value was changed, belongs to another context, or APP_SECRET changed. */
export function decryptSecret(token: string, secret: string, context: string): string {
  const [v, iv, tag, ct] = token.split(".");
  if (v !== "v1" || !iv || !tag || ct === undefined) throw new Error("unknown encrypted key format");
  const decipher = createDecipheriv("aes-256-gcm", key(secret, "provider-keys"), unb64(iv));
  decipher.setAAD(Buffer.from(context, "utf8"));
  decipher.setAuthTag(unb64(tag));
  return Buffer.concat([decipher.update(unb64(ct)), decipher.final()]).toString("utf8");
}

export type SessionPayload = {
  /** 'owner' (ADMIN_PASSWORD login) or a user id, once there are more users. */
  sub: string;
  iat: number;
  exp: number;
};

/** `<payload>.<hmac>`, HMAC-SHA256 with a key derived from APP_SECRET. */
export function signSession(payload: SessionPayload, secret: string): string {
  const body = b64(Buffer.from(JSON.stringify(payload), "utf8"));
  const mac = createHmac("sha256", key(secret, "session")).update(body).digest();
  return `${body}.${b64(mac)}`;
}

export function verifySession(token: string | undefined, secret: string, nowSec: number): SessionPayload | null {
  if (!token) return null;
  const [body, mac] = token.split(".");
  if (!body || !mac) return null;
  const expected = createHmac("sha256", key(secret, "session")).update(body).digest();
  const given = unb64(mac);
  if (given.length !== expected.length || !timingSafeEqual(given, expected)) return null;
  try {
    const p = JSON.parse(unb64(body).toString("utf8")) as SessionPayload;
    if (typeof p.sub !== "string" || typeof p.exp !== "number" || p.exp <= nowSec) return null;
    return p;
  } catch {
    return null; // a valid MAC over invalid JSON can't happen unless APP_SECRET leaked
  }
}

/** Constant-time string comparison (hashes first, so lengths don't leak). */
export function safeEqual(a: string, b: string): boolean {
  const ha = createHash("sha256").update(a, "utf8").digest();
  const hb = createHash("sha256").update(b, "utf8").digest();
  return timingSafeEqual(ha, hb);
}

export const sha256Hex = (s: string) => createHash("sha256").update(s, "utf8").digest("hex");

/** A device token: shown once, stored only as its SHA-256. */
export function newDeviceToken(): string {
  return `pdt_${b64(randomBytes(32))}`;
}

/** Last 4 characters, to recognise a key without showing it. */
export const keyHint = (k: string) => (k.length <= 8 ? "…" : `…${k.slice(-4)}`);
