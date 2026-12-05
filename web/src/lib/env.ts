import "server-only";

// The whole configuration: three environment variables. On Vercel, the Neon
// integration sets DATABASE_URL; the other two are set by hand. API keys and
// model choices live in the database and are set on the admin pages.

export const MIN_PASSWORD_LENGTH = 12;
export const MIN_SECRET_LENGTH = 32;

export type EnvCheck = { name: string; ok: boolean; problem?: string };

export function checkEnv(): EnvCheck[] {
  const pw = process.env.ADMIN_PASSWORD ?? "";
  const secret = process.env.APP_SECRET ?? "";
  return [
    {
      name: "DATABASE_URL",
      ok: Boolean(process.env.DATABASE_URL),
      problem: "not set (the Vercel ↔ Neon integration sets it)",
    },
    {
      name: "ADMIN_PASSWORD",
      ok: pw.length >= MIN_PASSWORD_LENGTH,
      problem: pw ? `shorter than ${MIN_PASSWORD_LENGTH} characters` : "not set",
    },
    {
      name: "APP_SECRET",
      ok: secret.length >= MIN_SECRET_LENGTH,
      problem: secret ? `shorter than ${MIN_SECRET_LENGTH} characters` : "not set (e.g. `openssl rand -base64 48`)",
    },
  ].map((c) => (c.ok ? { name: c.name, ok: true } : c));
}

function required(name: string, min = 1): string {
  const v = process.env[name] ?? "";
  if (v.length < min) throw new Error(`${name} is not set or too short; see the admin login page`);
  return v;
}

export const databaseUrl = () => required("DATABASE_URL");
export const adminPassword = () => required("ADMIN_PASSWORD", MIN_PASSWORD_LENGTH);
/** Signs sessions and encrypts stored API keys. Changing it logs everyone out and makes stored keys unreadable (re-enter them). */
export const appSecret = () => required("APP_SECRET", MIN_SECRET_LENGTH);
