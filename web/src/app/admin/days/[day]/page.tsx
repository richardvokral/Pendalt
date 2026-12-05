import Link from "next/link";
import { notFound } from "next/navigation";

import { ActionForm } from "@/components/action-form";
import { ConversationStatusPill, DayStatusPill, duration } from "@/components/day-ui";
import { adminContext } from "@/lib/admin";
import { getDay } from "@/lib/days";
import { clock, DAY_RE } from "@/lib/time";
import { processNowAction, summarizeDayNowAction } from "../../actions";

export const instant = false;
export const maxDuration = 300;

export default async function DayPage({ params }: { params: Promise<{ day: string }> }) {
  const { day } = await params;
  if (!DAY_RE.test(day)) notFound();
  const { db, user } = await adminContext();
  const d = await getDay(db, user.id, day);
  if (!d) notFound();
  const tz = d.timezone;
  return (
    <>
      <p>
        <Link href="/admin/days">← Days</Link>
      </p>
      <h1>
        {d.day} {d.title && <>· {d.title}</>}
      </h1>
      <p className="muted">
        <DayStatusPill status={d.status} /> {duration(d.audioMs)} of audio in {d.chunks.total} pieces ({d.chunks.transcribed}{" "}
        transcribed{d.chunks.pending ? `, ${d.chunks.pending} waiting` : ""}
        {d.chunks.failed ? `, ${d.chunks.failed} failed` : ""}), {d.conversations.length} conversations
      </p>
      {d.error && <p className="bad">{d.error}</p>}

      <section className="card">
        <h2 style={{ marginTop: 0 }}>Day summary</h2>
        {d.summary ? (
          <>
            {d.stale && <p className="muted">Being updated: the day changed since this was written.</p>}
            <div className="summary">{d.summary}</div>
            <p className="muted">
              {d.provider} · {d.model}
            </p>
          </>
        ) : (
          <p className="muted">Not written yet.</p>
        )}
        <div className="row">
          <ActionForm action={summarizeDayNowAction} submit="Summarize the day now" variant="secondary">
            <input type="hidden" name="day" value={d.day} />
          </ActionForm>
          <ActionForm action={processNowAction} submit="Process now" variant="secondary" pendingText="Processing…" />
        </div>
      </section>

      <section className="card">
        <h2 style={{ marginTop: 0 }}>Conversations</h2>
        {d.conversations.map((c) => (
          <div className="conv" key={c.id}>
            <h3>
              {clock(c.startMs, tz)}–{clock(c.endMs, tz)} {c.title ?? ""} <ConversationStatusPill status={c.status} />
            </h3>
            {c.error && <p className="bad">{c.error}</p>}
            {c.summary && (
              <>
                {c.stale && <p className="muted">Being updated.</p>}
                <div className="summary">{c.summary}</div>
              </>
            )}
            <details>
              <summary className="muted">Transcript ({c.transcript.length} pieces)</summary>
              <div className="transcript">
                {c.transcript.map((t) => `[${clock(t.startMs, tz)}] ${t.text ?? `(${t.status})`}`).join("\n")}
              </div>
            </details>
          </div>
        ))}
      </section>
    </>
  );
}
