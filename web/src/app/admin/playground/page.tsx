import Link from "next/link";

import { ActionForm } from "@/components/action-form";
import { adminContext } from "@/lib/admin";
import { recentTranscripts } from "@/lib/records";
import { getSettings } from "@/lib/settings";
import { transcriptionProviders } from "@/providers/registry";
import { playgroundAction } from "../actions";

export const instant = false;
// Transcription + summary can take a few minutes for a long file.
export const maxDuration = 300;

export default async function PlaygroundPage() {
  const { db, user } = await adminContext();
  const [settings, recent] = await Promise.all([getSettings(db, user.id), recentTranscripts(db, user.id)]);
  return (
    <>
      <h1>Playground</h1>
      <p className="muted">
        Try the models on real audio: upload a clip (e.g. an <code>.ogg</code> exported from the phone, up to 4.3 MB ≈ 30 min of speech).
        Run the same clip with different providers to compare.
      </p>
      <section className="card">
        <ActionForm action={playgroundAction} submit="Transcribe" pendingText="Transcribing… (can take a minute)">
          <label htmlFor="audio">Audio file</label>
          <input id="audio" name="audio" type="file" accept="audio/*,.ogg,.opus" required />
          <div className="row">
            <div>
              <label htmlFor="t.provider">Provider</label>
              <select id="t.provider" name="t.provider" defaultValue={settings.transcription.provider}>
                {transcriptionProviders.map((p) => (
                  <option key={p.id} value={p.id}>
                    {p.label}
                  </option>
                ))}
              </select>
            </div>
            <div>
              <label htmlFor="t.model">Model (empty: from Models)</label>
              <input id="t.model" name="t.model" placeholder={settings.transcription.model} />
            </div>
          </div>
          <label>
            <input type="checkbox" name="summarize" defaultChecked />
            Then summarize with {settings.summary.provider} / {settings.summary.model}
          </label>
        </ActionForm>
      </section>

      <h2>Recent transcripts</h2>
      <section className="card">
        <table>
          <thead>
            <tr>
              <th>When</th>
              <th>File</th>
              <th>Provider / model</th>
              <th>Took</th>
            </tr>
          </thead>
          <tbody>
            {recent.length === 0 && (
              <tr>
                <td colSpan={4} className="muted">
                  None yet.
                </td>
              </tr>
            )}
            {recent.map((t) => (
              <tr key={t.id}>
                <td>
                  <Link href={`/admin/playground/${t.id}`}>{t.createdAt.toISOString().slice(0, 16).replace("T", " ")}</Link>
                </td>
                <td>{t.sourceName ?? "-"}</td>
                <td>
                  {t.provider} / {t.model}
                </td>
                <td>{(t.elapsedMs / 1000).toFixed(1)} s</td>
              </tr>
            ))}
          </tbody>
        </table>
      </section>
    </>
  );
}
