import { describe, expect, it } from "vitest";

import { authenticateDevice, createDeviceToken, listDeviceTokens, revokeDeviceToken } from "@/lib/devices";
import { deleteKey, getKey, listKeys, setKey } from "@/lib/keys";
import { DEFAULT_SETTINGS, getSettings, parseSettings, saveSettings, settingsSchema, splitList } from "@/lib/settings";
import { ensureOwner, userForSession } from "@/lib/users";
import { migratedDb, SECRET } from "./helpers";

describe("owner user", () => {
  it("is created once, on first use", async () => {
    const { db } = await migratedDb();
    const a = await ensureOwner(db);
    const [b, c] = await Promise.all([ensureOwner(db), userForSession(db, "owner")]);
    expect(b.id).toBe(a.id);
    expect(c?.id).toBe(a.id);
    expect(a.role).toBe("owner");
    expect(await userForSession(db, "00000000-0000-0000-0000-000000000000")).toBeNull();
  });
});

describe("provider keys", () => {
  it("are stored encrypted, shown as a hint, replaced and deleted", async () => {
    const { db, pg } = await migratedDb();
    const u = await ensureOwner(db);
    await setKey(db, SECRET, u.id, "openai", "sk-first-key-0000");
    await setKey(db, SECRET, u.id, "openai", "sk-second-key-1111");
    expect(await getKey(db, SECRET, u.id, "openai")).toBe("sk-second-key-1111");
    expect((await listKeys(db, u.id)).map((k) => [k.provider, k.hint])).toEqual([["openai", "…1111"]]);
    const raw = (await pg.query<{ ciphertext: string }>("select ciphertext from provider_keys")).rows[0].ciphertext;
    expect(raw).not.toContain("sk-second");

    await expect(getKey(db, `${SECRET}-changed`, u.id, "openai")).rejects.toThrow(/APP_SECRET/);
    await deleteKey(db, u.id, "openai");
    expect(await getKey(db, SECRET, u.id, "openai")).toBeNull();
    await expect(setKey(db, SECRET, u.id, "openai", "has space in it")).rejects.toThrow();
  });
});

describe("settings", () => {
  it("default to OpenAI for both jobs and round-trip", async () => {
    const { db } = await migratedDb();
    const u = await ensureOwner(db);
    expect(await getSettings(db, u.id)).toEqual(DEFAULT_SETTINGS);
    const next = {
      ...DEFAULT_SETTINGS,
      transcription: { ...DEFAULT_SETTINGS.transcription, provider: "soniox" as const, model: "stt-async-v6" },
      summary: { ...DEFAULT_SETTINGS.summary, provider: "anthropic" as const, model: "claude-sonnet-5-5", effort: "low" as const },
    };
    await saveSettings(db, u.id, next);
    expect(await getSettings(db, u.id)).toEqual(next);
  });

  it("fall back per section when stored JSON doesn't fit any more", () => {
    const s = parseSettings({ transcription: { provider: "whisper" }, summary: { model: "gpt-6-luna" } });
    expect(s.transcription).toEqual(DEFAULT_SETTINGS.transcription);
    expect(s.summary.model).toBe("gpt-6-luna");
    expect(parseSettings(null)).toEqual(DEFAULT_SETTINGS);
  });

  it("reject keywords OpenAI would refuse, and bad language codes", () => {
    const bad = (patch: object) =>
      settingsSchema.safeParse({ ...DEFAULT_SETTINGS, transcription: { ...DEFAULT_SETTINGS.transcription, ...patch } }).success;
    expect(bad({ keywords: ["<b>"] })).toBe(false);
    expect(bad({ languages: ["czech"] })).toBe(false);
    expect(bad({ languages: ["cs", "zh-tw"] })).toBe(true);
    expect(splitList("Pavel, Brno\nPendalt,, ")).toEqual(["Pavel", "Brno", "Pendalt"]);
  });
});

describe("device tokens", () => {
  it("authenticate until revoked; only the hash is stored", async () => {
    const { db, pg } = await migratedDb();
    const u = await ensureOwner(db);
    const token = await createDeviceToken(db, u.id, "Pixel");
    expect(JSON.stringify((await pg.query("select * from device_tokens")).rows)).not.toContain(token);

    const who = await authenticateDevice(db, `Bearer ${token}`);
    expect(who?.userId).toBe(u.id);
    expect((await listDeviceTokens(db, u.id))[0].lastUsedAt).not.toBeNull();
    expect(await authenticateDevice(db, `Bearer ${token}x`)).toBeNull();
    expect(await authenticateDevice(db, token)).toBeNull();
    expect(await authenticateDevice(db, null)).toBeNull();

    await revokeDeviceToken(db, u.id, who!.tokenId);
    expect(await authenticateDevice(db, `Bearer ${token}`)).toBeNull();
  });
});
