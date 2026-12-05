import "server-only";

import { neon } from "@neondatabase/serverless";
import { drizzle } from "drizzle-orm/neon-http";

import { databaseUrl } from "@/lib/env";
import { appliedRowsQuery, type AppliedRow, type MigrationExecutor } from "./migrator";
import * as schema from "./schema";

import type { Db } from "./types";

let cached: { url: string; db: Db } | null = null;

function makeDb(url: string): Db {
  // NeonHttpDatabase is a PgDatabase; the shared Db type lets tests use PGlite.
  return drizzle(neon(url), { schema }) as unknown as Db;
}

/** Drizzle over Neon's HTTP driver: one HTTPS request per query, no pool to manage on Vercel. */
export function getDb(): Db {
  const url = databaseUrl();
  if (!cached || cached.url !== url) cached = { url, db: makeDb(url) };
  return cached.db;
}

/** Neon's HTTP driver runs a list of statements as one transaction. */
export function neonMigrationExecutor(): MigrationExecutor {
  const sql = neon(databaseUrl());
  return {
    exec: async (statement) => {
      await sql.query(statement);
    },
    appliedRows: async () => (await sql.query(appliedRowsQuery)) as AppliedRow[],
    transaction: async (statements) => {
      await sql.transaction(statements.map((s) => sql.query(s)));
    },
  };
}

export async function databaseInfo(): Promise<{ ok: true; version: string } | { ok: false; error: string }> {
  try {
    const sql = neon(databaseUrl());
    const rows = (await sql.query("select version() as version")) as { version: string }[];
    return { ok: true, version: rows[0]?.version ?? "?" };
  } catch (e) {
    return { ok: false, error: e instanceof Error ? e.message : String(e) };
  }
}
