// Applies the bundled drizzle migrations. Compatible with drizzle-orm's own
// migrator (same drizzle.__drizzle_migrations table, hash and created_at),
// but each migration runs in one transaction, so a failing statement leaves
// the database as it was.

export type BundledMigration = {
  tag: string;
  /** drizzle's journal `when`; stored as created_at. */
  folderMillis: number;
  /** sha256 of the .sql file. */
  hash: string;
  statements: string[];
};

export type AppliedRow = { hash: string; created_at: number | string | null };

/** What the migrator needs from a database connection. */
export interface MigrationExecutor {
  /** Runs one statement outside a transaction (bookkeeping table setup). */
  exec(statement: string): Promise<void>;
  /** Rows of drizzle.__drizzle_migrations. */
  appliedRows(): Promise<AppliedRow[]>;
  /** Runs the statements in one transaction. */
  transaction(statements: string[]): Promise<void>;
}

export type MigrationStatus = {
  tag: string;
  hash: string;
  createdAt: number;
  applied: boolean;
};

export type MigrationReport = {
  migrations: MigrationStatus[];
  pending: number;
  /** Rows in the database that this build of the app doesn't know (a newer deploy ran them). */
  unknownApplied: number;
};

const SCHEMA = "drizzle";
const TABLE = "__drizzle_migrations";

export const setupStatements = [
  `CREATE SCHEMA IF NOT EXISTS "${SCHEMA}"`,
  `CREATE TABLE IF NOT EXISTS "${SCHEMA}"."${TABLE}" (id SERIAL PRIMARY KEY, hash text NOT NULL, created_at bigint)`,
];

export const appliedRowsQuery = `SELECT hash, created_at FROM "${SCHEMA}"."${TABLE}" ORDER BY created_at`;

function lastAppliedMillis(rows: AppliedRow[]): number | null {
  let last: number | null = null;
  for (const r of rows) {
    const v = r.created_at == null ? null : Number(r.created_at);
    if (v != null && (last == null || v > last)) last = v;
  }
  return last;
}

/**
 * drizzle's rule: a migration is pending when it is newer than the newest
 * applied one. Hashes are compared too, to report rows from other builds.
 */
export async function migrationStatus(
  ex: MigrationExecutor,
  bundled: BundledMigration[],
): Promise<MigrationReport> {
  for (const s of setupStatements) await ex.exec(s);
  const rows = await ex.appliedRows();
  const last = lastAppliedMillis(rows);
  const hashes = new Set(rows.map((r) => r.hash));
  const migrations = bundled.map((m) => ({
    tag: m.tag,
    hash: m.hash,
    createdAt: m.folderMillis,
    applied: hashes.has(m.hash) || (last != null && m.folderMillis <= last),
  }));
  const known = new Set(bundled.map((m) => m.hash));
  return {
    migrations,
    pending: migrations.filter((m) => !m.applied).length,
    unknownApplied: rows.filter((r) => !known.has(r.hash)).length,
  };
}

/** Applies pending migrations in order, each in its own transaction. Returns the tags applied. */
export async function applyMigrations(ex: MigrationExecutor, bundled: BundledMigration[]): Promise<string[]> {
  const report = await migrationStatus(ex, bundled);
  const applied: string[] = [];
  for (const m of bundled) {
    const status = report.migrations.find((s) => s.tag === m.tag);
    if (status?.applied) continue;
    const statements = m.statements.map((s) => s.trim()).filter((s) => s.length > 0);
    const record = `INSERT INTO "${SCHEMA}"."${TABLE}" ("hash", "created_at") VALUES ('${m.hash}', ${Number(m.folderMillis)})`;
    try {
      await ex.transaction([...statements, record]);
    } catch (e) {
      throw new Error(`Migration ${m.tag} failed and was rolled back: ${e instanceof Error ? e.message : String(e)}`, {
        cause: e,
      });
    }
    applied.push(m.tag);
  }
  return applied;
}
