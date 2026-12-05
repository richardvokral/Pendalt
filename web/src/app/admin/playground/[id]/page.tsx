import Link from "next/link";
import { notFound } from "next/navigation";

import { ActionForm } from "@/components/action-form";
import { adminContext } from "@/lib/admin";
import { getTranscript, summariesOf } from "@/lib/records";
import { getSettings } from "@/lib/settings";
import { summaryProviders } from "@/providers/registry";
import { summarizeAction } from "../../actions";

export const instant = false;
export const maxDuration = 300;

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export default async function TranscriptPage({ params }: { params: Promise<{ id: string }> }) {
  const { id } = await params;
  if (!UUID.test(id)) notFound();
  const { db, user } = await adminContext();
  const t = await getTranscript(db, user.id, id);
  if (!t) notFound();
  const [summaries, settings] = await Promise.all([summariesOf(db, user.id, id), getSettings(db, user.id)]);
  const sModels = summaryProviders.flatMap((p) => p.suggestedModels);

  return (
    <>
      <p>
        <Link href="/admin/playground">← Playground</Link>
      </p>
      <h1>{t.sourceName ?? "Transcript"}</h1>
      <p className="muted">
        {t.provider} / {t.model} · {(t.elapsedMs / 1000).toFixed(1)} s
        {t.audioBytes ? ` · ${(t.audioBytes / 1024).toFixed(0)} KB` : ""}
        {t.audioMs ? ` · ${(t.audioMs / 60000).toFixed(1)} min of audio` : ""}
        {t.languages.length ? ` · languages: ${t.languages.join(", ")}` : ""}
      </p>
      <div className="transcript">{t.text || <span className="muted">(empty)</span>}</div>

      <h2>Summaries</h2>
      {summaries.length === 0 && <p className="muted">None yet.</p>}
      {summaries.map((s) => (
        <section className="card" key={s.id}>
          <p className="muted">
            {s.provider} / {s.model} · {(s.elapsedMs / 1000).toFixed(1)} s · {s.createdAt.toISOString().slice(0, 16).replace("T", " ")}
          </p>
          <div className="transcript">{s.text}</div>
        </section>
      ))}

      <section className="card">
        <ActionForm action={summarizeAction} submit="Summarize" pendingText="Summarizing…">
          <input type="hidden" name="transcriptId" value={t.id} />
          <div className="row">
            <div>
              <label htmlFor="s.provider">Provider</label>
              <select id="s.provider" name="s.provider" defaultValue={settings.summary.provider}>
                {summaryProviders.map((p) => (
                  <option key={p.id} value={p.id}>
                    {p.label}
                  </option>
                ))}
              </select>
            </div>
            <div>
              <label htmlFor="s.model">Model (empty: from Models)</label>
              <input id="s.model" name="s.model" list="s-models" placeholder={settings.summary.model} />
              <datalist id="s-models">
                {sModels.map((m) => (
                  <option key={m} value={m} />
                ))}
              </datalist>
            </div>
          </div>
        </ActionForm>
      </section>
    </>
  );
}
