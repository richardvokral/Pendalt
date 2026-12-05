import { ActionForm } from "@/components/action-form";
import { adminContext } from "@/lib/admin";
import { getSettings } from "@/lib/settings";
import { summaryProviders, transcriptionProviders } from "@/providers/registry";
import { saveSettingsAction } from "../actions";

export const instant = false;

export default async function ModelsPage() {
  const { db, user } = await adminContext();
  const s = await getSettings(db, user.id);
  const tModels = transcriptionProviders.flatMap((p) => p.suggestedModels);
  const sModels = summaryProviders.flatMap((p) => p.suggestedModels);
  return (
    <>
      <h1>Models</h1>
      <p className="muted">
        Used for everything the phone sends and by the playground. Any model id the provider accepts works; the lists are suggestions
        (&quot;Test&quot; on the API keys page shows all ids your key can use).
      </p>
      <ActionForm action={saveSettingsAction} submit="Save" pendingText="Saving…">
        <section className="card">
          <h2 style={{ marginTop: 0 }}>Transcription</h2>
          <div className="row">
            <div>
              <label htmlFor="t.provider">Provider</label>
              <select id="t.provider" name="t.provider" defaultValue={s.transcription.provider}>
                {transcriptionProviders.map((p) => (
                  <option key={p.id} value={p.id}>
                    {p.label}
                    {p.supportsDiarization ? " (speaker labels)" : ""}
                  </option>
                ))}
              </select>
            </div>
            <div>
              <label htmlFor="t.model">Model</label>
              <input id="t.model" name="t.model" list="t-models" defaultValue={s.transcription.model} required />
              <datalist id="t-models">
                {tModels.map((m) => (
                  <option key={m} value={m} />
                ))}
              </datalist>
            </div>
          </div>
          <p className="muted">
            OpenAI: <code>gpt-transcribe</code> (text only). Soniox: <code>stt-async-v6</code> (speaker labels and word times).
          </p>
          <label htmlFor="t.languages">Languages (ISO codes, comma-separated)</label>
          <input id="t.languages" name="t.languages" defaultValue={s.transcription.languages.join(", ")} />
          <label htmlFor="t.keywords">Names and terms to spell right (comma or one per line)</label>
          <textarea id="t.keywords" name="t.keywords" defaultValue={s.transcription.keywords.join("\n")} style={{ minHeight: "4rem" }} />
          <label htmlFor="t.prompt">Context prompt (optional)</label>
          <input id="t.prompt" name="t.prompt" defaultValue={s.transcription.prompt} />
          <label>
            <input type="checkbox" name="t.diarization" defaultChecked={s.transcription.diarization} />
            Speaker labels (Soniox)
          </label>
        </section>

        <section className="card">
          <h2 style={{ marginTop: 0 }}>Summary</h2>
          <div className="row">
            <div>
              <label htmlFor="s.provider">Provider</label>
              <select id="s.provider" name="s.provider" defaultValue={s.summary.provider}>
                {summaryProviders.map((p) => (
                  <option key={p.id} value={p.id}>
                    {p.label}
                  </option>
                ))}
              </select>
            </div>
            <div>
              <label htmlFor="s.model">Model</label>
              <input id="s.model" name="s.model" list="s-models" defaultValue={s.summary.model} required />
              <datalist id="s-models">
                {sModels.map((m) => (
                  <option key={m} value={m} />
                ))}
              </datalist>
            </div>
            <div>
              <label htmlFor="s.effort">Effort</label>
              <select id="s.effort" name="s.effort" defaultValue={s.summary.effort}>
                <option value="">model default</option>
                <option value="low">low</option>
                <option value="medium">medium</option>
                <option value="high">high</option>
              </select>
            </div>
          </div>
          <p className="muted">
            OpenAI: {summaryProviders[0].suggestedModels.map((m) => m).join(", ")}. Claude: {summaryProviders[1].suggestedModels.join(", ")}.
          </p>
          <label htmlFor="s.instructions">Instructions</label>
          <textarea id="s.instructions" name="s.instructions" defaultValue={s.summary.instructions} style={{ minHeight: "12rem" }} />
        </section>
      </ActionForm>
    </>
  );
}
