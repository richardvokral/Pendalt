import { ActionForm } from "@/components/action-form";
import { adminContext } from "@/lib/admin";
import { listKeys } from "@/lib/keys";
import { KEY_PROVIDERS } from "@/providers/registry";
import { deleteKeyAction, saveKeyAction, testKeyAction } from "../actions";

export const instant = false;

export default async function KeysPage() {
  const { db, user } = await adminContext();
  const keys = await listKeys(db, user.id);
  return (
    <>
      <h1>API keys</h1>
      <p className="muted">
        Stored encrypted with <code>APP_SECRET</code>; only the last 4 characters are shown. Changing <code>APP_SECRET</code> makes them
        unreadable: enter them again.
      </p>
      {KEY_PROVIDERS.map((p) => {
        const k = keys.find((x) => x.provider === p.id);
        return (
          <section className="card" key={p.id}>
            <h2 style={{ marginTop: 0 }}>
              {p.label}{" "}
              <span className={`pill ${k ? "ok" : ""}`}>{k ? `set ${k.hint}, ${k.updatedAt.toISOString().slice(0, 10)}` : "not set"}</span>
            </h2>
            <p className="muted">Used for {p.usedFor}.</p>
            <ActionForm action={saveKeyAction} submit={k ? "Replace" : "Save"} pendingText="Saving…">
              <input type="hidden" name="provider" value={p.id} />
              <label htmlFor={`key-${p.id}`}>New key</label>
              <input id={`key-${p.id}`} name="apiKey" type="password" autoComplete="off" required />
            </ActionForm>
            {k && (
              <div className="row">
                <ActionForm action={testKeyAction} submit="Test" variant="secondary" pendingText="Testing…">
                  <input type="hidden" name="provider" value={p.id} />
                </ActionForm>
                <ActionForm action={deleteKeyAction} submit="Delete" variant="danger" confirmText={`Delete the ${p.label} key?`}>
                  <input type="hidden" name="provider" value={p.id} />
                </ActionForm>
              </div>
            )}
          </section>
        );
      })}
    </>
  );
}
