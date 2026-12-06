import Link from "next/link";

import { ActionForm } from "@/components/action-form";
import { DayStatusPill, duration } from "@/components/day-ui";
import { adminContext } from "@/lib/admin";
import { listDays } from "@/lib/days";
import { clock } from "@/lib/time";
import { processNowAction, retryFailedAction } from "../actions";

export const instant = false;
export const maxDuration = 300;

export default async function DaysPage() {
  const { db, user } = await adminContext();
  const { timezone, days } = await listDays(db, user.id);
  return (
    <>
      <h1>Days</h1>
      <p className="muted">
        Audio from the phone, by local day ({timezone}). Processing runs after every phone sync; these buttons run it now. The app
        shows exactly these summaries.
      </p>
      <section className="card row">
        <ActionForm action={processNowAction} submit="Process now" pendingText="Processing…" />
        <ActionForm action={retryFailedAction} submit="Retry failed" variant="secondary" />
      </section>
      <section className="card">
        <table>
          <thead>
            <tr>
              <th>Day</th>
              <th>Summary</th>
              <th>Audio</th>
              <th>Conversations</th>
              <th>Status</th>
            </tr>
          </thead>
          <tbody>
            {days.length === 0 && (
              <tr>
                <td colSpan={5} className="muted">
                  Nothing uploaded yet. Connect the app on the Devices page.
                </td>
              </tr>
            )}
            {days.map((d) => (
              <tr key={d.day}>
                <td>
                  <Link href={`/admin/days/${d.day}`}>{d.day}</Link>
                  {d.startMs != null && d.endMs != null && (
                    <div className="muted">
                      {clock(d.startMs, timezone)}–{clock(d.endMs, timezone)}
                    </div>
                  )}
                </td>
                <td>{d.title ?? <span className="muted">—</span>}</td>
                <td>{duration(d.audioMs)}</td>
                <td>{d.conversationCount}</td>
                <td>
                  <DayStatusPill status={d.status} chunks={d.chunks} />
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </section>
    </>
  );
}
