import Link from "next/link";

import { logout } from "../login/actions";

export const instant = false;

export default function AdminLayout({ children }: { children: React.ReactNode }) {
  return (
    <>
      <header className="top">
        <strong>Pendalt</strong>
        <nav>
          <Link href="/admin">Overview</Link>
          <Link href="/admin/days">Days</Link>
          <Link href="/admin/keys">API keys</Link>
          <Link href="/admin/models">Models</Link>
          <Link href="/admin/playground">Playground</Link>
          <Link href="/admin/devices">Devices</Link>
          <Link href="/admin/storage">Storage</Link>
          <Link href="/admin/logs">Logs</Link>
        </nav>
        <form action={logout}>
          <button type="submit" className="secondary">
            Log out
          </button>
        </form>
      </header>
      <main>{children}</main>
    </>
  );
}
