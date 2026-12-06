import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

import { PGlite } from "@electric-sql/pglite";
import { describe, expect, it } from "vitest";

import { migrations } from "@/db/migrations.generated";
import { applyMigrations, migrationStatus, type BundledMigration } from "@/db/migrator";
import { pgliteExecutor } from "./helpers";

describe("migrations", () => {
  it("the bundled copy matches ./drizzle (run `npm run db:generate` after schema changes)", () => {
    const dir = path.join(__dirname, "..", "drizzle");
    const journal = JSON.parse(fs.readFileSync(path.join(dir, "meta/_journal.json"), "utf8")) as {
      entries: { tag: string; when: number }[];
    };
    expect(migrations.map((m) => m.tag)).toEqual(journal.entries.map((e) => e.tag));
    for (const [i, e] of journal.entries.entries()) {
      const sql = fs.readFileSync(path.join(dir, `${e.tag}.sql`), "utf8");
      expect(migrations[i].hash).toBe(crypto.createHash("sha256").update(sql).digest("hex"));
      expect(migrations[i].folderMillis).toBe(e.when);
    }
  });

  it("apply to an empty database once; a second run does nothing", async () => {
    const pg = new PGlite();
    const ex = pgliteExecutor(pg);
    expect((await migrationStatus(ex, migrations)).pending).toBe(migrations.length);

    expect(await applyMigrations(ex, migrations)).toEqual(migrations.map((m) => m.tag));
    const tables = (await pg.query<{ tablename: string }>("select tablename from pg_tables where schemaname = 'public' order by 1")).rows.map(
      (r) => r.tablename,
    );
    expect(tables).toEqual([
      "audio_objects", "chunks", "conversations", "days", "device_tokens", "leases", "logs",
      "provider_keys", "summaries", "transcripts", "user_settings", "users",
    ]);

    expect(await applyMigrations(ex, migrations)).toEqual([]);
    const report = await migrationStatus(ex, migrations);
    expect(report.pending).toBe(0);
    expect(report.unknownApplied).toBe(0);
  });

  it("a failing migration is rolled back whole and reported; later ones wait", async () => {
    const pg = new PGlite();
    const ex = pgliteExecutor(pg);
    await applyMigrations(ex, migrations);
    const last = migrations[migrations.length - 1].folderMillis;
    const extra: BundledMigration[] = [
      { tag: "9998_bad", folderMillis: last + 1, hash: "h1", statements: ["CREATE TABLE half_done (id int)", "SELECT * FROM no_such_table"] },
      { tag: "9999_next", folderMillis: last + 2, hash: "h2", statements: ["CREATE TABLE later (id int)"] },
    ];
    await expect(applyMigrations(ex, [...migrations, ...extra])).rejects.toThrow(/9998_bad failed and was rolled back/);
    const exists = async (t: string) => (await pg.query(`select 1 from pg_tables where tablename = '${t}'`)).rows.length > 0;
    expect(await exists("half_done")).toBe(false);
    expect(await exists("later")).toBe(false);
    expect((await migrationStatus(ex, [...migrations, ...extra])).pending).toBe(2);
  });

  it("rows from a newer deploy are reported, not re-run", async () => {
    const pg = new PGlite();
    const ex = pgliteExecutor(pg);
    const newer: BundledMigration = { tag: "9999_newer", folderMillis: Date.now() + 1e9, hash: "newer", statements: ["SELECT 1"] };
    await applyMigrations(ex, [...migrations, newer]);
    const report = await migrationStatus(ex, migrations);
    expect(report.unknownApplied).toBe(1);
    expect(report.pending).toBe(0);
  });
});
