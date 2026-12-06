import Link from "next/link";

import { adminContext } from "@/lib/admin";
import { listDeviceTokens } from "@/lib/devices";
import { LOG_KEEP_DAYS, LOG_LEVELS, listLogs, pruneLogs, type LogLevel, type LogSource } from "@/lib/logs";
import { getSettings } from "@/lib/settings";

export const instant = false;

const SOURCES: LogSource[] = ["server", "app"];
const PILL: Record<string, string> = { error: "bad", warning: "wait", info: "", debug: "" };

function when(at: Date, tz: string): string {
  return new Intl.DateTimeFormat("en-CA", {
    timeZone: tz,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hourCycle: "h23",
  })
    .format(at)
    .replace(",", "");
}

export default async function LogsPage({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const { db, user } = await adminContext();
  const q = await searchParams;
  const source = SOURCES.includes(q.source as LogSource) ? (q.source as LogSource) : undefined;
  const minLevel = LOG_LEVELS.includes(q.level as LogLevel) ? (q.level as LogLevel) : undefined;
  await pruneLogs(db, user.id);
  const [rows, settings, devices] = await Promise.all([
    listLogs(db, user.id, { source, minLevel, limit: 300 }),
    getSettings(db, user.id),
    listDeviceTokens(db, user.id),
  ]);
  const tz = settings.days.timezone;
  const deviceName = new Map(devices.map((d) => [d.id, d.name]));
  const href = (s?: string, l?: string) => {
    const p = new URLSearchParams();
    if (s) p.set("source", s);
    if (l) p.set("level", l);
    const qs = p.toString();
    return qs ? `/admin/logs?${qs}` : "/admin/logs";
  };
  return (
    <>
      <h1>Logs</h1>
      <p className="muted">
        Problems and events from the server and the phone (the phone sends its info, warning and error lines when it syncs), newest
        first, in {tz}. Kept for {LOG_KEEP_DAYS} days.
      </p>
      <section className="card">
        <p style={{ display: "flex", gap: "0.75rem", flexWrap: "wrap", margin: 0 }}>
          <span className="muted">Source</span>
          <Link href={href(undefined, minLevel)}>{source ? "all" : <strong>all</strong>}</Link>
          {SOURCES.map((s) => (
            <Link key={s} href={href(s, minLevel)}>
              {source === s ? <strong>{s}</strong> : s}
            </Link>
          ))}
          <span className="muted">· At least</span>
          <Link href={href(source, undefined)}>{minLevel ? "any" : <strong>any</strong>}</Link>
          {LOG_LEVELS.slice(1).map((l) => (
            <Link key={l} href={href(source, l)}>
              {minLevel === l ? <strong>{l}</strong> : l}
            </Link>
          ))}
        </p>
      </section>
      <section className="card">
        <table>
          <thead>
            <tr>
              <th>When</th>
              <th>From</th>
              <th>Level</th>
              <th>Message</th>
            </tr>
          </thead>
          <tbody>
            {rows.length === 0 && (
              <tr>
                <td colSpan={4} className="muted">
                  Nothing logged{source || minLevel ? " with these filters" : " yet"}.
                </td>
              </tr>
            )}
            {rows.map((r) => (
              <tr key={r.id}>
                <td>
                  <code>{when(r.at, tz)}</code>
                </td>
                <td>{r.source === "app" ? `app${r.deviceId && deviceName.has(r.deviceId) ? ` · ${deviceName.get(r.deviceId)}` : ""}` : "server"}</td>
                <td>
                  <span className={`pill ${PILL[r.level] ?? ""}`}>{r.level}</span>
                </td>
                <td style={{ whiteSpace: "pre-wrap", wordBreak: "break-word" }}>
                  {r.message}
                  {r.context ? (
                    <details>
                      <summary className="muted">details</summary>
                      <pre style={{ whiteSpace: "pre-wrap" }}>{JSON.stringify(r.context, null, 2)}</pre>
                    </details>
                  ) : null}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </section>
    </>
  );
}
