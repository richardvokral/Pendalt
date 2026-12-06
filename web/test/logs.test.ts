import { describe, expect, it, vi } from "vitest";

import { logs } from "@/db/schema";
import { createDeviceToken, authenticateDevice } from "@/lib/devices";
import { BadLogs, errorDetails, ingestAppLogs, listLogs, logServer, MAX_LOG_MESSAGE, pruneLogs, writeLogs } from "@/lib/logs";
import { ensureOwner } from "@/lib/users";
import { migratedDb } from "./helpers";

const NOW = Date.UTC(2026, 11, 6, 9, 0);

async function setup() {
  const { db } = await migratedDb();
  const user = await ensureOwner(db);
  const token = await createDeviceToken(db, user.id, "Pixel");
  const device = (await authenticateDevice(db, `Bearer ${token}`))!;
  return { db, user, device };
}

describe("logs", () => {
  it("stores the phone's lines with its device, newest first, and filters by source and level", async () => {
    const { db, user, device } = await setup();
    const stored = await ingestAppLogs(
      db,
      user.id,
      device.tokenId,
      {
        app: { build: "abc123" },
        entries: [
          { at: NOW - 3000, level: "info", message: "SyncService: up to date" },
          { at: NOW - 2000, level: "warning", message: "SyncService: sync stopped: HTTP 500", context: { pass: 3 } },
          { at: NOW - 1000, level: "error", message: "x".repeat(MAX_LOG_MESSAGE + 50) },
        ],
      },
      NOW,
    );
    expect(stored).toBe(3);
    await logServer(db, user.id, "error", "api/v1/chunks failed", new Error("Object storage upload: HTTP 501", { cause: new Error("chunked") }));

    const all = await listLogs(db, user.id);
    expect(all.map((r) => r.level)).toEqual(["error", "error", "warning", "info"]);
    expect(all[0]).toMatchObject({ source: "server", message: "api/v1/chunks failed: Object storage upload: HTTP 501", deviceId: null });
    expect(all[0].context).toMatchObject({ cause: ["chunked"], stack: expect.stringContaining("Error: Object storage upload") });
    expect(all[1]).toMatchObject({ source: "app", deviceId: device.tokenId, at: new Date(NOW - 1000) });
    expect(all[1].message).toHaveLength(MAX_LOG_MESSAGE);
    expect(all[2].context).toEqual({ pass: 3, app: { build: "abc123" } });

    expect((await listLogs(db, user.id, { source: "app", minLevel: "warning" })).map((r) => r.level)).toEqual(["error", "warning"]);
    expect(await listLogs(db, user.id, { source: "server", minLevel: "info" })).toHaveLength(1);
  });

  it("rejects malformed batches and stores a line with an implausible time at the receive time", async () => {
    const { db, user, device } = await setup();
    await expect(ingestAppLogs(db, user.id, device.tokenId, { entries: [{ at: NOW, level: "loud", message: "?" }] }, NOW)).rejects.toThrow(BadLogs);
    await expect(ingestAppLogs(db, user.id, device.tokenId, { lines: [] }, NOW)).rejects.toThrow(BadLogs);
    const tooMany = { entries: Array.from({ length: 501 }, () => ({ at: NOW, level: "info", message: "m" })) };
    await expect(ingestAppLogs(db, user.id, device.tokenId, tooMany, NOW)).rejects.toThrow(BadLogs);

    await ingestAppLogs(db, user.id, device.tokenId, { entries: [{ at: 86_400_000, level: "info", message: "clock not set" }] }, NOW);
    const [row] = await listLogs(db, user.id);
    expect(row.at).toEqual(new Date(NOW));
    expect(row.context).toEqual({ phoneAt: 86_400_000 });
  });

  it("deletes entries older than 30 days", async () => {
    const { db, user } = await setup();
    await writeLogs(db, user.id, [
      { source: "server", level: "info", message: "old", at: new Date(NOW - 31 * 24 * 3600 * 1000) },
      { source: "server", level: "info", message: "recent", at: new Date(NOW - 29 * 24 * 3600 * 1000) },
    ]);
    expect(await pruneLogs(db, user.id, NOW)).toBe(1);
    expect((await db.select().from(logs)).map((r) => r.message)).toEqual(["recent"]);
  });

  it("logServer without a user writes to the owner's log, and never throws", async () => {
    const { db, user } = await setup();
    const quiet = vi.spyOn(console, "error").mockImplementation(() => {});
    await logServer(db, null, "error", "admin: Saving the key failed", new Error("bad key"));
    expect((await listLogs(db, user.id))[0].message).toBe("admin: Saving the key failed: bad key");
    const broken = { select: () => { throw new Error("db down"); } } as unknown as typeof db;
    await expect(logServer(broken, null, "error", "x", new Error("y"))).resolves.toBeUndefined();
    expect(quiet).toHaveBeenCalledWith("logs: could not record a server log entry:", expect.any(Error));
    quiet.mockRestore();
  });

  it("errorDetails handles non-errors", () => {
    expect(errorDetails("plain")).toEqual({ message: "plain", context: {} });
  });
});
