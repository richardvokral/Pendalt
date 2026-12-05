import { ActionForm } from "@/components/action-form";
import { checkEnv } from "@/lib/env";
import { login } from "./actions";

export const instant = false;

export default function LoginPage() {
  const problems = checkEnv().filter((c) => !c.ok);
  return (
    <main className="login">
      <h1>Pendalt</h1>
      {problems.length > 0 && (
        <section className="card">
          <p className="bad">Environment variables to fix (Vercel → Project → Settings → Environment Variables, then redeploy):</p>
          <ul>
            {problems.map((p) => (
              <li key={p.name}>
                <code>{p.name}</code>: {p.problem}
              </li>
            ))}
          </ul>
        </section>
      )}
      <section className="card">
        <ActionForm action={login} submit="Log in" pendingText="Checking…">
          <label htmlFor="password">Password</label>
          <input id="password" name="password" type="password" autoComplete="current-password" required autoFocus />
        </ActionForm>
      </section>
    </main>
  );
}
