import { and, count, eq, sql } from "drizzle-orm";

import { ActionForm } from "@/components/action-form";
import { chunks, providerKeys } from "@/db/schema";
import { adminContext } from "@/lib/admin";
import { getStorageConfig } from "@/lib/audio-store";
import { deleteStorageAction, saveStorageAction, testStorageAction } from "../actions";

export const instant = false;

export default async function StoragePage() {
  const { db, user, secret } = await adminContext();
  let config = null;
  let configError: string | null = null;
  try {
    config = await getStorageConfig(db, secret, user.id);
  } catch (e) {
    configError = e instanceof Error ? e.message : String(e);
  }
  const [hint] = await db
    .select({ hint: providerKeys.hint })
    .from(providerKeys)
    .where(and(eq(providerKeys.userId, user.id), eq(providerKeys.provider, "storage")));
  const usage = await db
    .select({ store: chunks.audioStore, n: count(), bytes: sql<number>`coalesce(sum(${chunks.bytes}), 0)`.mapWith(Number) })
    .from(chunks)
    .where(eq(chunks.userId, user.id))
    .groupBy(chunks.audioStore);
  const mb = (b: number) => `${(b / 1_000_000).toFixed(1)} MB`;
  return (
    <>
      <h1>Storage</h1>
      <p className="muted">
        Where the phone&apos;s audio is kept online. Until object storage is set up it goes into the database (about 8 MB per hour
        of speech), which works but fills Neon&apos;s database quota. Each piece remembers where it is, so switching moves nothing.
      </p>
      <section className="card">
        <h2 style={{ marginTop: 0 }}>Now</h2>
        <p>
          New audio goes to: <strong>{config ? `Neon Object Storage (${config.bucket})` : "the database"}</strong>
          {hint && <span className="muted"> · key {hint.hint}</span>}
        </p>
        {configError && <p className="bad">{configError}</p>}
        <table>
          <tbody>
            {usage.map((u) => (
              <tr key={u.store}>
                <td>{u.store === "s3" ? "Object storage" : "Database"}</td>
                <td>
                  {u.n} pieces, {mb(u.bytes)}
                </td>
              </tr>
            ))}
            {usage.length === 0 && (
              <tr>
                <td className="muted">No audio yet.</td>
              </tr>
            )}
          </tbody>
        </table>
        <div className="row">
          <ActionForm action={testStorageAction} submit="Test" variant="secondary" pendingText="Testing…" />
          {config && <ActionForm action={deleteStorageAction} submit="Remove object storage" variant="danger" confirmText="New audio will go to the database. Continue?" />}
        </div>
      </section>

      <section className="card">
        <h2 style={{ marginTop: 0 }}>Neon Object Storage</h2>
        <ol className="muted">
          <li>In the Neon Console, open this project → Storage, and create a bucket (e.g. <code>pendalt-audio</code>).</li>
          <li>
            Create a credential with the <code>storage:read</code> and <code>storage:write</code> scopes (Connect → Storage, or
            Settings → Credentials). Use the production branch.
          </li>
          <li>Copy the S3 endpoint, region, access key ID and secret here. They are checked (upload, read, delete) before saving.</li>
        </ol>
        <ActionForm action={saveStorageAction} submit="Check and save" pendingText="Checking…">
          <label htmlFor="endpoint">S3 endpoint</label>
          <input id="endpoint" name="endpoint" defaultValue={config?.endpoint} placeholder="https://br-….storage….aws.neon.tech" required />
          <div className="row">
            <div>
              <label htmlFor="region">Region</label>
              <input id="region" name="region" defaultValue={config?.region} placeholder="eu-central-1" required />
            </div>
            <div>
              <label htmlFor="bucket">Bucket</label>
              <input id="bucket" name="bucket" defaultValue={config?.bucket} placeholder="pendalt-audio" required />
            </div>
          </div>
          <label htmlFor="accessKeyId">Access key ID</label>
          <input id="accessKeyId" name="accessKeyId" placeholder="nak_live_…" autoComplete="off" required />
          <label htmlFor="secretAccessKey">Secret access key</label>
          <input id="secretAccessKey" name="secretAccessKey" type="password" placeholder="nsk_live_…" autoComplete="off" required />
        </ActionForm>
      </section>
    </>
  );
}
