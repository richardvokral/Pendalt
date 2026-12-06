"use server";

// Every action re-checks the session through adminContext()/requireSession():
// a page being protected doesn't protect the action behind its form.

import { refresh } from "next/cache";
import { headers } from "next/headers";
import { redirect } from "next/navigation";
import { after } from "next/server";

import type { ActionState } from "@/components/action-form";
import { neonMigrationExecutor } from "@/db";
import { migrations } from "@/db/migrations.generated";
import { applyMigrations } from "@/db/migrator";
import { adminContext, failure } from "@/lib/admin";
import { currentAudioStore, deleteStorageConfig, s3AudioStore, setStorageConfig, storageConfigSchema, testAudioStore } from "@/lib/audio-store";
import { createDeviceToken, revokeDeviceToken } from "@/lib/devices";
import { deleteKey, requireKey, setKey } from "@/lib/keys";
import { summarizeAndStore, transcribeAndStore } from "@/lib/pipeline";
import { processUser, rebuildAll, requestDaySummary, retranscribeDay, retryFailed } from "@/lib/processing";
import { requireSession } from "@/lib/session";
import { getSettings, saveSettings, settingsSchema, splitList, type Settings } from "@/lib/settings";
import { DAY_RE } from "@/lib/time";
import { KEY_PROVIDERS, summaryProvider, summaryProviders, transcriptionProvider, transcriptionProviders } from "@/providers/registry";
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
      days: {
        timezone: s(formData.get("d.timezone") ?? ""),
        conversationGapMinutes: Number(formData.get("d.gap")),
        conversationInstructions: s(formData.get("d.conversationInstructions") ?? ""),
        dayInstructions: s(formData.get("d.dayInstructions") ?? ""),
      },
    };
    const before = await getSettings(db, user.id);
    // A new provider with the old provider's model left in the field: use the new provider's default model.
    if (candidate.transcription.provider !== before.transcription.provider && candidate.transcription.model === before.transcription.model) {
      const p = transcriptionProviders.find((x) => x.id === candidate.transcription.provider);
      if (p) candidate.transcription.model = p.defaultModel;
    }
    if (candidate.summary.provider !== before.summary.provider && candidate.summary.model === before.summary.model) {
      const p = summaryProviders.find((x) => x.id === candidate.summary.provider);
      if (p) candidate.summary.model = p.defaultModel;
    }
    const parsed = settingsSchema.safeParse(candidate);
    if (!parsed.success) {
      return { error: parsed.error.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ") };
    }
    await saveSettings(db, user.id, parsed.data);
    // New days or conversation boundaries: recompute and rebuild (summaries follow on the next run).
    const regroup =
      before.days.timezone !== parsed.data.days.timezone || before.days.conversationGapMinutes !== parsed.data.days.conversationGapMinutes;
    if (regroup) await rebuildAll(db, user.id, parsed.data.days.timezone);
    refresh();
    return { ok: regroup ? "Saved. Days and conversations are being rebuilt." : "Saved" };
  } catch (e) {
    return failure("Saving settings", e);
  }
}

export async function createDeviceAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user } = await adminContext();
    const token = await createDeviceToken(db, user.id, String(formData.get("name") ?? ""));
    const h = await headers();
    const host = h.get("x-forwarded-host") ?? h.get("host") ?? "localhost:3000";
    const proto = h.get("x-forwarded-proto") ?? (host.startsWith("localhost") ? "http" : "https");
    refresh();
    // One string for the app: server address and token.
    return { ok: "Created. Paste this connection code into the app (Settings → Server).", secret: `${proto}://${host}#${token}` };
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

// --- Storage ----------------------------------------------------------------

export async function saveStorageAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user, secret } = await adminContext();
    const parsed = storageConfigSchema.safeParse({
      endpoint: formData.get("endpoint"),
      region: formData.get("region"),
      bucket: formData.get("bucket"),
      accessKeyId: formData.get("accessKeyId"),
      secretAccessKey: formData.get("secretAccessKey"),
    });
    if (!parsed.success) return { error: parsed.error.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ") };
    await testAudioStore(s3AudioStore(parsed.data)); // upload, read back, delete: saved only if it works
    await setStorageConfig(db, secret, user.id, parsed.data);
    refresh();
    return { ok: "Works and saved. New audio goes to object storage." };
  } catch (e) {
    return failure("Checking the storage", e);
  }
}

export async function testStorageAction(): Promise<ActionState> {
  try {
    const { db, user, secret } = await adminContext();
    const store = await currentAudioStore(db, secret, user.id);
    await testAudioStore(store);
    return { ok: store.kind === "s3" ? "Object storage works" : "Database storage works" };
  } catch (e) {
    return failure("Checking the storage", e);
  }
}

export async function deleteStorageAction(): Promise<ActionState> {
  try {
    const { db, user } = await adminContext();
    await deleteStorageConfig(db, user.id);
    refresh();
    return { ok: "Removed. New audio goes to the database; audio already in object storage stays there but can't be read until it is set up again." };
  } catch (e) {
    return failure("Removing the storage settings", e);
  }
}

// --- Days -------------------------------------------------------------------

/** Runs processing inside the request (up to ~50 s), so the page shows the result. */
export async function processNowAction(): Promise<ActionState> {
  try {
    const { db, user, secret } = await adminContext();
    const r = await processUser(db, secret, user.id, { budgetMs: 50_000 });
    refresh();
    if (r.busy) return { ok: "Another run is processing right now; reload in a minute." };
    const did = `${r.transcribed} transcribed, ${r.conversations} conversations and ${r.days} days summarized`;
    return r.errors.length ? { error: `${did}; ${r.errors.length} failed: ${r.errors.slice(0, 3).join(" | ")}` } : { ok: did };
  } catch (e) {
    return failure("Processing", e);
  }
}

export async function summarizeDayNowAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user, secret } = await adminContext();
    const day = String(formData.get("day") ?? "");
    if (!DAY_RE.test(day) || !(await requestDaySummary(db, user.id, day))) return { error: "no such day" };
    after(() => processUser(db, secret, user.id).catch((e) => console.error("processing after summarize-now failed:", e)));
    return { ok: "Requested. Reload in a minute." };
  } catch (e) {
    return failure("Requesting the day summary", e);
  }
}

export async function retranscribeDayAction(_prev: ActionState, formData: FormData): Promise<ActionState> {
  try {
    const { db, user, secret } = await adminContext();
    const day = String(formData.get("day") ?? "");
    if (!DAY_RE.test(day)) return { error: "no such day" };
    const n = await retranscribeDay(db, user.id, day);
    if (!n) return { error: "no audio for that day" };
    const { transcription } = await getSettings(db, user.id);
    after(() => processUser(db, secret, user.id).catch((e) => console.error("processing after re-transcribe failed:", e)));
    refresh();
    return { ok: `${n} pieces are being transcribed again with ${transcription.provider} · ${transcription.model}. Reload in a minute or two.` };
  } catch (e) {
    return failure("Transcribing the day again", e);
  }
}

export async function retryFailedAction(): Promise<ActionState> {
  try {
    const { db, user, secret } = await adminContext();
    await retryFailed(db, user.id);
    after(() => processUser(db, secret, user.id).catch((e) => console.error("processing after retry failed:", e)));
    refresh();
    return { ok: "Everything that failed will be tried again. Reload in a minute." };
  } catch (e) {
    return failure("Retrying", e);
  }
}
