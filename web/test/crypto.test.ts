import { describe, expect, it } from "vitest";

import { decryptSecret, encryptSecret, keyHint, newDeviceToken, safeEqual, signSession, verifySession } from "@/lib/crypto";

const S = "a-secret-long-enough-for-tests-0123456789";

describe("stored API keys", () => {
  it("round-trip, and differ every time", () => {
    const a = encryptSecret("sk-live-123", S, "u1:openai");
    const b = encryptSecret("sk-live-123", S, "u1:openai");
    expect(a).not.toBe(b);
    expect(a).not.toContain("sk-live");
    expect(decryptSecret(a, S, "u1:openai")).toBe("sk-live-123");
  });

  it("can't be moved to another user or provider, or read with another APP_SECRET", () => {
    const c = encryptSecret("sk-live-123", S, "u1:openai");
    expect(() => decryptSecret(c, S, "u2:openai")).toThrow();
    expect(() => decryptSecret(c, S, "u1:anthropic")).toThrow();
    expect(() => decryptSecret(c, `${S}x`, "u1:openai")).toThrow();
  });

  it("detect tampering", () => {
    const c = encryptSecret("sk-live-123", S, "ctx").split(".");
    c[3] = Buffer.from("garbage").toString("base64url");
    expect(() => decryptSecret(c.join("."), S, "ctx")).toThrow();
  });

  it("show only a hint", () => {
    expect(keyHint("sk-abcdefghijkl1234")).toBe("…1234");
    expect(keyHint("short")).toBe("…");
  });
});

describe("sessions", () => {
  const now = 1_800_000_000;
  it("verify until they expire", () => {
    const t = signSession({ sub: "owner", iat: now, exp: now + 60 }, S);
    expect(verifySession(t, S, now + 59)?.sub).toBe("owner");
    expect(verifySession(t, S, now + 60)).toBeNull();
  });

  it("reject tampering, another secret, and junk", () => {
    const t = signSession({ sub: "owner", iat: now, exp: now + 60 }, S);
    const [, mac] = t.split(".");
    const forged = `${Buffer.from(JSON.stringify({ sub: "someone", iat: now, exp: now + 60 })).toString("base64url")}.${mac}`;
    expect(verifySession(forged, S, now)).toBeNull();
    expect(verifySession(t, `${S}x`, now)).toBeNull();
    expect(verifySession("nope", S, now)).toBeNull();
    expect(verifySession(undefined, S, now)).toBeNull();
  });
});

it("compares passwords in constant time and makes unguessable device tokens", () => {
  expect(safeEqual("correct horse", "correct horse")).toBe(true);
  expect(safeEqual("correct horse", "correct horsf")).toBe(false);
  expect(safeEqual("a", "much longer string")).toBe(false);
  const t = newDeviceToken();
  expect(t).toMatch(/^pdt_[A-Za-z0-9_-]{43}$/);
  expect(newDeviceToken()).not.toBe(t);
});
