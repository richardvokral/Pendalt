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
        Create a token for the phone, then paste the <strong>connection code</strong> it shows into the app (Settings →
        Server). Easiest: open this page on the phone and use Copy. The code is this server&apos;s address and the token
        (<code>Authorization: Bearer pdt_…</code>); only a hash of the token is stored. Revoking a token cuts the phone off.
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
