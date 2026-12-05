"use server";

// Every action re-checks the session through adminContext()/requireSession():
// a page being protected doesn't protect the action behind its form.

import { refresh } from "next/cache";
import { redirect } from "next/navigation";

import type { ActionState } from "@/components/action-form";
import { neonMigrationExecutor } from "@/db";
import { migrations } from "@/db/migrations.generated";
import { applyMigrations } from "@/db/migrator";
import { adminContext, failure } from "@/lib/admin";
import { createDeviceToken, revokeDeviceToken } from "@/lib/devices";
import { deleteKey, requireKey, setKey } from "@/lib/keys";
import { summarizeAndStore, transcribeAndStore } from "@/lib/pipeline";
import { requireSession } from "@/lib/session";
import { getSettings, saveSettings, settingsSchema, splitList, type Settings } from "@/lib/settings";
import { KEY_PROVIDERS, summaryProvider, transcriptionProvider } from "@/providers/registry";
import { listModels } from "@/providers/list-models";
import type { KeyProvider } from "@/providers/types";

/** Upload limit: Vercel functions accept at most 4.5 MB per request, form overhead included. */
const MAX_AUDIO_BYTES = 4_300_000;

function keyProvider(formData: FormData): KeyProvider {
  const p = String(formData.get("provider") ?? "");
  const known = KEY_PROVIDERS.find((k) => k.id === p);
  if (!known) throw new Error(`unknown provider "${p}"`);
  return known.id;
}

export async function applyMigrationsAction(): Promise<ActionState> {
  await requireSession(); // works before the tables exist
  try {
    const applied = await applyMigrations(neonMigrationExecutor(), migrations);
    refresh();
    return { ok: applied.length ? `Applied ${applied.join(", ")}` : "Nothing to apply" };
  } catch (e) {
    return failure("Applying migrations", e);
  }
}

export async function saveKeyAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user, secret } = await adminContext();
    const provider = keyProvider(formData);
    await setKey(db, secret, user.id, provider, String(formData.get("apiKey") ?? ""));
    refresh();
    return { ok: "Saved" };
  } catch (e) {
    return failure("Saving the key", e);
  }
}

export async function deleteKeyAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user } = await adminContext();
    await deleteKey(db, user.id, keyProvider(formData));
    refresh();
    return { ok: "Deleted" };
  } catch (e) {
    return failure("Deleting the key", e);
  }
}

export async function testKeyAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user, secret } = await adminContext();
    const provider = keyProvider(formData);
    const models = await listModels(provider, await requireKey(db, secret, user.id, provider));
    return { ok: `Key works: ${models.length} models available`, list: models };
  } catch (e) {
    return failure("Testing the key", e);
  }
}

export async function saveSettingsAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user } = await adminContext();
    const s = String;
    const candidate = {
      transcription: {
        provider: s(formData.get("t.provider")),
        model: s(formData.get("t.model")),
        languages: splitList(s(formData.get("t.languages") ?? "")),
        keywords: splitList(s(formData.get("t.keywords") ?? "")),
        prompt: s(formData.get("t.prompt") ?? ""),
        diarization: formData.get("t.diarization") === "on",
      },
      summary: {
        provider: s(formData.get("s.provider")),
        model: s(formData.get("s.model")),
        instructions: s(formData.get("s.instructions") ?? ""),
        effort: s(formData.get("s.effort") ?? ""),
      },
    };
    const parsed = settingsSchema.safeParse(candidate);
    if (!parsed.success) {
      return { error: parsed.error.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ") };
    }
    await saveSettings(db, user.id, parsed.data);
    refresh();
    return { ok: "Saved" };
  } catch (e) {
    return failure("Saving settings", e);
  }
}

export async function createDeviceAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user } = await adminContext();
    const token = await createDeviceToken(db, user.id, String(formData.get("name") ?? ""));
    refresh();
    return { ok: "Token created", secret: token };
  } catch (e) {
    return failure("Creating the token", e);
  }
}

export async function revokeDeviceAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user } = await adminContext();
    await revokeDeviceToken(db, user.id, String(formData.get("id") ?? ""));
    refresh();
    return { ok: "Revoked" };
  } catch (e) {
    return failure("Revoking the token", e);
  }
}

/** Playground: transcribe an uploaded file (optionally with another provider/model), then summarize. */
export async function playgroundAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  let transcriptId: string;
  try {
    const { db, user, secret } = await adminContext();
    const file = formData.get("audio");
    if (!(file instanceof File) || file.size === 0) return { error: "Choose an audio file" };
    if (file.size > MAX_AUDIO_BYTES) {
      return { error: `The file is ${(file.size / 1e6).toFixed(1)} MB; the limit here is 4.3 MB (Vercel). Export a shorter part.` };
    }
    const settings = await getSettings(db, user.id);
    const provider = transcriptionProvider(String(formData.get("t.provider") || settings.transcription.provider));
    const model =
      String(formData.get("t.model") ?? "").trim() ||
      (provider.id === settings.transcription.provider ? settings.transcription.model : provider.defaultModel);
    const parsed: Settings["transcription"] = settingsSchema.shape.transcription.parse({
      ...settings.transcription,
      provider: provider.id,
      model,
    });
    transcriptId = await transcribeAndStore(
      db,
      secret,
      user.id,
      { bytes: new Uint8Array(await file.arrayBuffer()), filename: file.name || "audio.ogg", mimeType: file.type || "audio/ogg" },
      parsed,
      { source: "playground", sourceName: file.name },
    );
    if (formData.get("summarize") === "on") {
      try {
        await summarizeAndStore(db, secret, user.id, [transcriptId], settings.summary);
      } catch (e) {
        console.error("playground: summary failed after the transcript was saved:", e);
        // The transcript is saved; its page shows a summarize form to retry.
      }
    }
  } catch (e) {
    return failure("Transcription", e);
  }
  redirect(`/admin/playground/${transcriptId}`);
}

/** Summarize a stored transcript again, with any provider/model (to compare). */
export async function summarizeAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user, secret } = await adminContext();
    const settings = await getSettings(db, user.id);
    const provider = summaryProvider(String(formData.get("s.provider") || settings.summary.provider));
    const model =
      String(formData.get("s.model") ?? "").trim() ||
      (provider.id === settings.summary.provider ? settings.summary.model : provider.defaultModel);
    const summary = settingsSchema.shape.summary.parse({ ...settings.summary, provider: provider.id, model });
    await summarizeAndStore(db, secret, user.id, [String(formData.get("transcriptId"))], summary);
    refresh();
    return { ok: "Done" };
  } catch (e) {
    return failure("Summary", e);
  }
}
