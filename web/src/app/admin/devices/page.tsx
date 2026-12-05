import { ActionForm } from "@/components/action-form";
import { adminContext } from "@/lib/admin";
import { listDeviceTokens } from "@/lib/devices";
import { createDeviceAction, revokeDeviceAction } from "../actions";

export const instant = false;

export default async function DevicesPage() {
  const { db, user } = await adminContext();
  const tokens = await listDeviceTokens(db, user.id);
  return (
    <>
      <h1>Devices</h1>
      <p className="muted">
        A token lets the phone app call this server (<code>Authorization: Bearer pdt_…</code>). Check one with{" "}
        <code>GET /api/v1/ping</code>. Only a hash is stored.
      </p>
      <section className="card">
        <ActionForm action={createDeviceAction} submit="Create token" pendingText="Creating…">
          <label htmlFor="name">Name</label>
          <input id="name" name="name" placeholder="Pixel 9" />
        </ActionForm>
      </section>
      <section className="card">
        <table>
          <thead>
            <tr>
              <th>Name</th>
              <th>Token</th>
              <th>Created</th>
              <th>Last used</th>
              <th />
            </tr>
          </thead>
          <tbody>
            {tokens.length === 0 && (
              <tr>
                <td colSpan={5} className="muted">
                  No tokens yet.
                </td>
              </tr>
            )}
            {tokens.map((t) => (
              <tr key={t.id}>
                <td>{t.name}</td>
                <td>
                  <code>{t.prefix}…</code>
                </td>
                <td>{t.createdAt.toISOString().slice(0, 16).replace("T", " ")}</td>
                <td>{t.lastUsedAt ? t.lastUsedAt.toISOString().slice(0, 16).replace("T", " ") : "never"}</td>
                <td>
                  {t.revokedAt ? (
                    <span className="pill bad">revoked</span>
                  ) : (
                    <ActionForm action={revokeDeviceAction} submit="Revoke" variant="danger" confirmText={`Revoke "${t.name}"?`}>
                      <input type="hidden" name="id" value={t.id} />
                    </ActionForm>
                  )}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </section>
    </>
  );
}
