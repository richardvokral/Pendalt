import { ActionForm } from "@/components/action-form";
import { databaseInfo, neonMigrationExecutor } from "@/db";
import { migrations } from "@/db/migrations.generated";
import { migrationStatus, type MigrationReport } from "@/db/migrator";
import { checkEnv } from "@/lib/env";
import { requireSession } from "@/lib/session";
import { applyMigrationsAction } from "./actions";

export const instant = false;

export default async function OverviewPage() {
  await requireSession();
  const env = checkEnv();
  const db = env.find((e) => e.name === "DATABASE_URL")?.ok ? await databaseInfo() : null;
  let report: MigrationReport | null = null;
  let reportError: string | null = null;
  if (db?.ok) {
    try {
      report = await migrationStatus(neonMigrationExecutor(), migrations);
    } catch (e) {
      reportError = e instanceof Error ? e.message : String(e);
    }
  }

  return (
    <>
      <h1>Overview</h1>
      <section className="card">
        <h2 style={{ marginTop: 0 }}>Environment</h2>
        <table>
          <tbody>
            {env.map((e) => (
              <tr key={e.name}>
                <td>
                  <code>{e.name}</code>
                </td>
                <td className={e.ok ? "ok" : "bad"}>{e.ok ? "set" : e.problem}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </section>

      <section className="card">
        <h2 style={{ marginTop: 0 }}>Database</h2>
        {!db && <p className="bad">No DATABASE_URL.</p>}
        {db && !db.ok && <p className="bad">Can&apos;t connect: {db.error}</p>}
        {db?.ok && <p className="muted">{db.version}</p>}
        {reportError && <p className="bad">Migration status failed: {reportError}</p>}
        {report && (
          <>
            <table>
              <thead>
                <tr>
                  <th>Migration</th>
                  <th>Status</th>
                </tr>
              </thead>
              <tbody>
                {report.migrations.map((m) => (
                  <tr key={m.tag}>
                    <td>
                      <code>{m.tag}</code>
                    </td>
                    <td>
                      <span className={`pill ${m.applied ? "ok" : "bad"}`}>{m.applied ? "applied" : "pending"}</span>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
            {report.unknownApplied > 0 && (
              <p className="bad">
                The database has {report.unknownApplied} migration(s) this deploy doesn&apos;t know: a newer version ran them. Deploy the
                latest code.
              </p>
            )}
            {report.pending > 0 ? (
              <ActionForm
                action={applyMigrationsAction}
                submit={`Apply ${report.pending} pending migration${report.pending > 1 ? "s" : ""}`}
                pendingText="Applying…"
                confirmText="Apply the pending migrations to the database now?"
              />
            ) : (
              <p className="ok">Database is up to date.</p>
            )}
          </>
        )}
      </section>
    </>
  );
}
