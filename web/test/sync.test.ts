import { describe, expect, it } from "vitest";

import { audioObjects, chunks, conversations, leases, transcripts } from "@/db/schema";
import { s3AudioStore, testAudioStore } from "@/lib/audio-store";
import { BadChunk, ingestChunk } from "@/lib/chunks";
import { getDay, listDays } from "@/lib/days";
import { setKey } from "@/lib/keys";
import { listLogs } from "@/lib/logs";
import {
  claimLease,
  groupChunks,
  MAX_ATTEMPTS,
  nextWorkAt,
  processUser,
  requestDaySummary,
  retranscribeDay,
  splitTitle,
  type ChunkRow,
} from "@/lib/processing";
import { dayEndMs } from "@/lib/time";
import { ensureOwner } from "@/lib/users";
import { json, migratedDb, mockFetch, SECRET } from "./helpers";

// 2026-12-05 12:00 in Prague (CET, UTC+1).
const NOW = Date.UTC(2026, 11, 5, 11, 0);
/** Epoch ms of a Prague wall-clock time on 2026-12-[day]. */
const prague = (day: number, h: number, m: number) => Date.UTC(2026, 11, day, h - 1, m);
const ogg = (n: number) => new Uint8Array(Buffer.concat([Buffer.from("OggS"), Buffer.alloc(60, n)]));
const meta = (startMs: number, endMs: number) => ({ startMs, endMs, frames: Math.round((endMs - startMs) / 20), audioMs: endMs - startMs });

/** OpenAI for both jobs: transcripts say which chunk they are; summaries are "Title\n\n- body". */
function openai() {
  let transcriptions = 0;
  let summaries = 0;
  const m = mockFetch(({ url, body }) => {
    if (url.endsWith("/audio/transcriptions")) {
      transcriptions++;
      const name = ((body as FormData).get("file") as File).name;
      return json({ text: `Řeč z ${name}`, languages: [{ code: "cs" }] });
    }
    if (url.endsWith("/responses")) {
      summaries++;
      const input = String((body as { input: string }).input);
      const kind = input.startsWith("2026-") ? "Den" : "Schůzka";
      return json({
        id: `r${summaries}`,
        object: "response",
        status: "completed",
        output: [{ type: "message", role: "assistant", content: [{ type: "output_text", text: `# ${kind} ${summaries}\n\n- obsah`, annotations: [] }] }],
        usage: { input_tokens: 10, output_tokens: 5 },
      });
    }
    return json({ error: { message: `unexpected ${url}` } }, 500);
  });
  return { ...m, counts: () => ({ transcriptions, summaries }) };
}

async function setup() {
  const { db, pg } = await migratedDb();
  const user = await ensureOwner(db);
  await setKey(db, SECRET, user.id, "openai", "sk-openai-key-0000");
  return { db, pg, user };
}

describe("chunk upload", () => {
  it("stores the audio, is idempotent, and lets a newer overlapping chunk replace older ones", async () => {
    const { db, pg, user } = await setup();
    const a = await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 10, 0), prague(4, 10, 2)), ogg(1), { nowMs: NOW });
    expect(a).toMatchObject({ status: "new", day: "2026-12-04", replaced: 0 });
    const again = await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 10, 0), prague(4, 10, 2)), ogg(1), { nowMs: NOW });
    expect(again).toMatchObject({ id: a.id, status: "exists" });

    // Late backlog filled a hole: the phone re-cut 09:59–10:02 as one chunk.
    const b = await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 9, 59), prague(4, 10, 2)), ogg(2), { nowMs: NOW });
    expect(b).toMatchObject({ status: "new", replaced: 1 });
    expect((await db.select().from(chunks)).map((c) => c.id)).toEqual([b.id]);
    expect(await db.select().from(audioObjects)).toHaveLength(1);
    expect((await pg.query("select dirty, version from days")).rows).toEqual([{ dirty: true, version: 1 }]);
  });

  it("puts a chunk on its local day in the user's time zone", async () => {
    const { db, user } = await setup();
    // 23:30 Prague on Dec 4 is 22:30 UTC: still Dec 4 locally.
    const r = await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 23, 30), prague(4, 23, 31)), ogg(1), { nowMs: NOW });
    expect(r.day).toBe("2026-12-04");
  });

  it("rejects what isn't a plausible chunk", async () => {
    const { db, user } = await setup();
    const ok = meta(prague(4, 10, 0), prague(4, 10, 1));
    await expect(ingestChunk(db, SECRET, user.id, null, ok, new Uint8Array([1, 2, 3, 4]), { nowMs: NOW })).rejects.toThrow(BadChunk);
    await expect(ingestChunk(db, SECRET, user.id, null, { ...ok, endMs: ok.startMs }, ogg(1), { nowMs: NOW })).rejects.toThrow(/after startMs/);
    await expect(ingestChunk(db, SECRET, user.id, null, { ...ok, startMs: NOW + 3_600_000, endMs: NOW + 3_660_000 }, ogg(1), { nowMs: NOW })).rejects.toThrow(/plausible/);
    await expect(ingestChunk(db, SECRET, user.id, null, { ...ok, audioMs: 10 * 60_000 }, ogg(1), { nowMs: NOW })).rejects.toThrow(/audioMs/);
  });
});

describe("grouping into conversations", () => {
  const row = (id: string, startMin: number, endMin: number, status = "done", transcriptId: string | null = `t-${id}`): ChunkRow => ({
    id,
    startMs: startMin * 60_000,
    endMs: endMin * 60_000,
    status,
    attempts: 0,
    transcriptId,
  });

  it("starts a new conversation after a silence of at least the gap", () => {
    const g = groupChunks([row("a", 0, 2), row("b", 5, 7), row("c", 17, 18), row("d", 26, 27)], 10 * 60_000);
    expect(g.map((x) => x.chunkIds)).toEqual([["a", "b"], ["c", "d"]]);
    expect(g[0]).toMatchObject({ startMs: 0, endMs: 7 * 60_000, transcribed: true });
  });

  it("changes the hash when a transcript arrives, and counts given-up chunks as transcribed", () => {
    const before = groupChunks([row("a", 0, 2, "pending", null)], 600_000)[0];
    const after = groupChunks([row("a", 0, 2)], 600_000)[0];
    expect(before.transcribed).toBe(false);
    expect(after.transcribed).toBe(true);
    expect(after.contentHash).not.toBe(before.contentHash);
    const gaveUp = groupChunks([{ ...row("a", 0, 2, "failed", null), attempts: MAX_ATTEMPTS }], 600_000)[0];
    expect(gaveUp.transcribed).toBe(true);
  });

  it("reads the title line the way models write it", () => {
    expect(splitTitle("# Porada o rozpočtu\n\n- body")).toEqual({ title: "Porada o rozpočtu", body: "- body" });
    expect(splitTitle("**Oběd s Janou**\n- a")).toEqual({ title: "Oběd s Janou", body: "- a" });
    expect(splitTitle("Název: „Výlet“\n\ntext")).toEqual({ title: "Výlet", body: "text" });
    expect(splitTitle("jen jeden řádek")).toEqual({ title: null, body: "jen jeden řádek" });
  });
});

describe("processing", () => {
  it("transcribes, groups and summarizes a finished day; a second run does nothing", async () => {
    const { db, user } = await setup();
    for (const [h, m0, m1] of [
      [10, 0, 2],
      [10, 3, 5],
      [11, 0, 1],
    ]) {
      await ingestChunk(db, SECRET, user.id, null, meta(prague(4, h, m0), prague(4, h, m1)), ogg(m0 + h), { nowMs: NOW });
    }
    const api = openai();
    const report = await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => NOW });
    expect(report).toMatchObject({ transcribed: 3, failed: 0, conversations: 2, days: 1, errors: [] });

    const day = await getDay(db, user.id, "2026-12-04", NOW);
    expect(day).toMatchObject({ status: "done", title: "Den 3", summary: "- obsah", stale: false, conversationCount: 2, chunkCount: 3 });
    expect(day!.conversations.map((c) => [c.title, c.status, c.transcript.length])).toEqual([
      ["Schůzka 1", "done", 2],
      ["Schůzka 2", "done", 1],
    ]);
    // Times in the summary input are Prague wall-clock times.
    const first = api.calls.find((c) => c.url.endsWith("/responses"))!.body as { input: string; instructions: string };
    expect(first.input).toMatch(/^\[10:00\] Řeč z \d+\.ogg\n\[10:03\] Řeč z/);
    expect(first.instructions).toMatch(/one conversation/);
    // The second transcription got the first one's text as context.
    const prompts = api.calls.filter((c) => c.url.endsWith("/transcriptions")).map((c) => (c.body as FormData).get("prompt"));
    expect(prompts.filter(Boolean)).toHaveLength(1);

    const list = await listDays(db, user.id, NOW);
    expect(list.days).toMatchObject([
      { day: "2026-12-04", status: "done", title: "Den 3", chunks: { total: 3, transcribed: 3, pending: 0, failed: 0 } },
    ]);

    const before = api.counts();
    const idle = await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => NOW });
    expect(idle).toMatchObject({ transcribed: 0, conversations: 0, days: 0 });
    expect(api.counts()).toEqual(before);
  });

  it("transcribes a day again on request; conversations and the day summary follow", async () => {
    const { db, user } = await setup();
    await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 10, 0), prague(4, 10, 2)), ogg(1), { nowMs: NOW });
    await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 10, 3), prague(4, 10, 5)), ogg(2), { nowMs: NOW });
    const api = openai();
    await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => NOW });
    expect((await getDay(db, user.id, "2026-12-04", NOW))!.status).toBe("done");

    expect(await retranscribeDay(db, user.id, "2026-12-04")).toBe(2);
    expect(await retranscribeDay(db, user.id, "2026-12-03")).toBe(0);
    expect(await db.select().from(transcripts)).toHaveLength(0);
    const waiting = await listDays(db, user.id, NOW);
    expect(waiting.days[0]).toMatchObject({ status: "transcribing", chunks: { total: 2, transcribed: 0, pending: 2 } });

    const report = await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => NOW });
    expect(report).toMatchObject({ transcribed: 2, conversations: 1, days: 1 });
    const day = (await getDay(db, user.id, "2026-12-04", NOW))!;
    expect(day).toMatchObject({ status: "done", stale: false, chunks: { total: 2, transcribed: 2 } });
    expect(day.conversations).toHaveLength(1);
    expect(api.counts()).toEqual({ transcriptions: 4, summaries: 4 });
  });

  it("re-summarizes only what late audio changed, showing the old summary meanwhile", async () => {
    const { db, user } = await setup();
    await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 10, 0), prague(4, 10, 2)), ogg(1), { nowMs: NOW });
    await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 15, 0), prague(4, 15, 2)), ogg(2), { nowMs: NOW });
    const api = openai();
    await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => NOW });
    const updatedBefore = (await getDay(db, user.id, "2026-12-04", NOW))!.updatedAt;

    await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 10, 4), prague(4, 10, 6)), ogg(3), { nowMs: NOW });
    await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => NOW, budgetMs: -1 }); // no time: nothing runs
    let day = (await getDay(db, user.id, "2026-12-04", NOW))!;
    expect(day.status).toBe("transcribing");

    const summariesBefore = api.counts().summaries;
    await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => NOW });
    day = (await getDay(db, user.id, "2026-12-04", NOW))!;
    // One new conversation summary (10:00–10:06) and one new day summary; 15:00 untouched.
    expect(api.counts().summaries - summariesBefore).toBe(2);
    expect(day.conversations.map((c) => [c.transcript.length, c.status])).toEqual([
      [2, "done"],
      [1, "done"],
    ]);
    expect(day.updatedAt).not.toBe(updatedBefore);
  });

  it("keeps today's open conversation and the day summary waiting, unless asked", async () => {
    const { db, user } = await setup();
    // Ends at 11:55 Prague; now is 12:00 and the gap is 10 min: still open.
    await ingestChunk(db, SECRET, user.id, null, meta(prague(5, 11, 50), prague(5, 11, 55)), ogg(1), { nowMs: NOW });
    const api = openai();
    await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => NOW });
    let day = (await getDay(db, user.id, "2026-12-05", NOW))!;
    expect(day.conversations[0].status).toBe("open");
    expect(day.status).toBe("summarizing");

    // 20 minutes later the conversation is closed and summarized; the day waits for midnight.
    const later = NOW + 20 * 60_000;
    await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => later });
    day = (await getDay(db, user.id, "2026-12-05", later))!;
    expect(day.conversations[0].status).toBe("done");
    expect(day.status).toBe("collecting");
    expect(day.summary).toBeNull();

    expect(await requestDaySummary(db, user.id, "2026-12-05")).toBe(true);
    await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => later });
    day = (await getDay(db, user.id, "2026-12-05", later))!;
    expect(day).toMatchObject({ status: "done", summary: "- obsah" });
  });

  it("retries a failed transcription after a delay", async () => {
    const { db, user } = await setup();
    await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 10, 0), prague(4, 10, 2)), ogg(1), { nowMs: NOW });
    const down = mockFetch(() => json({ error: { message: "overloaded" } }, 503));
    const r1 = await processUser(db, SECRET, user.id, { deps: { fetch: down.fetch, sleep: async () => {} }, now: () => NOW });
    expect(r1.failed).toBe(1);
    expect(r1.errors[0]).toMatch(/overloaded/);
    // The failure is in the logs table too, with the chunk it was about.
    const [entry] = await listLogs(db, user.id, { source: "server", minLevel: "error" });
    expect(entry.message).toMatch(/^processing: transcribing chunk 2026-12-04 10:00 failed: .*overloaded/);
    expect(entry.context).toMatchObject({ attempt: 1, chunkId: expect.any(String) });
    expect((await getDay(db, user.id, "2026-12-04", NOW))!.status).toBe("transcribing");

    const api = openai();
    expect((await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => NOW + 60_000 })).transcribed).toBe(0);
    const r3 = await processUser(db, SECRET, user.id, { deps: { fetch: api.fetch }, now: () => NOW + 3 * 60_000 });
    expect(r3).toMatchObject({ transcribed: 1, days: 1 });
  });

  it("lets only one run work for a user at a time", async () => {
    const { db, user } = await setup();
    expect(await claimLease(db, user.id, "process", NOW)).toBe(true);
    expect(await claimLease(db, user.id, "process", NOW + 1000)).toBe(false);
    expect(await processUser(db, SECRET, user.id, { now: () => NOW })).toMatchObject({ busy: true });
    // An expired lease (a run that died) is taken over.
    expect(await claimLease(db, user.id, "process", NOW + 6 * 60_000)).toBe(true);
    await db.delete(leases);
  });
});

describe("when the phone should call again", () => {
  const run = (db: Awaited<ReturnType<typeof setup>>["db"], userId: string, api: ReturnType<typeof openai>, at: number) =>
    processUser(db, SECRET, userId, { deps: { fetch: api.fetch }, now: () => at });

  it("ends a day at its local midnight, also across daylight saving changes", () => {
    expect(dayEndMs("2026-12-05", "Europe/Prague")).toBe(Date.UTC(2026, 11, 5, 23, 0));
    expect(dayEndMs("2026-03-29", "Europe/Prague")).toBe(Date.UTC(2026, 2, 29, 22, 0)); // CET → CEST that night
    expect(dayEndMs("2026-10-25", "Europe/Prague")).toBe(Date.UTC(2026, 9, 25, 23, 0)); // CEST → CET
    expect(dayEndMs("2026-12-31", "America/Los_Angeles")).toBe(Date.UTC(2027, 0, 1, 8, 0));
    expect(dayEndMs("2026-12-05", "Pacific/Kiritimati")).toBe(Date.UTC(2026, 11, 5, 10, 0));
  });

  it("follows a day: new audio now, an open conversation when it closes, the day at midnight, then nothing", async () => {
    const { db, user } = await setup();
    expect(await nextWorkAt(db, user.id, NOW)).toBeNull();

    // Ends at 11:55 Prague; now is 12:00 and the gap is 10 min.
    const endMs = prague(5, 11, 55);
    await ingestChunk(db, SECRET, user.id, null, meta(prague(5, 11, 50), endMs), ogg(1), { nowMs: NOW });
    expect(await nextWorkAt(db, user.id, NOW)).toBe(NOW);

    const api = openai();
    await run(db, user.id, api, NOW);
    const closes = endMs + 10 * 60_000 + 1;
    expect(await nextWorkAt(db, user.id, NOW)).toBe(closes);
    expect(await nextWorkAt(db, user.id, closes)).toBe(closes);

    // Summarized once closed; the day waits for midnight.
    await run(db, user.id, api, closes);
    const midnight = Date.UTC(2026, 11, 5, 23, 0);
    expect(await nextWorkAt(db, user.id, closes)).toBe(midnight);
    expect((await getDay(db, user.id, "2026-12-05", closes))!.summary).toBeNull();

    await run(db, user.id, api, midnight);
    expect((await getDay(db, user.id, "2026-12-05", midnight))!.status).toBe("done");
    expect(await nextWorkAt(db, user.id, midnight)).toBeNull();
    expect(api.counts()).toEqual({ transcriptions: 1, summaries: 2 });
  });

  it("asks for a summary now, and comes back when a failure is due again", async () => {
    const { db, user } = await setup();
    await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 10, 0), prague(4, 10, 2)), ogg(1), { nowMs: NOW });
    const down = mockFetch(() => json({ error: { message: "overloaded" } }, 503));
    await processUser(db, SECRET, user.id, { deps: { fetch: down.fetch, sleep: async () => {} }, now: () => NOW });
    expect(await nextWorkAt(db, user.id, NOW)).toBe(NOW + 2 * 60_000);

    const api = openai();
    await run(db, user.id, api, NOW + 2 * 60_000);
    expect(await nextWorkAt(db, user.id, NOW + 2 * 60_000)).toBeNull(); // yesterday: all done in that run
  });

  it("does not send the phone back for work that gave up for good", async () => {
    const { db, user } = await setup();
    await ingestChunk(db, SECRET, user.id, null, meta(prague(4, 10, 0), prague(4, 10, 2)), ogg(1), { nowMs: NOW });
    await run(db, user.id, openai(), NOW);
    expect(await nextWorkAt(db, user.id, NOW)).toBeNull();

    // The conversation's summary failed every try: neither it nor its day is due again.
    await db.update(conversations).set({ summarizedHash: null, attempts: MAX_ATTEMPTS });
    expect(await nextWorkAt(db, user.id, NOW + 24 * 3600_000)).toBeNull();
    const report = await run(db, user.id, openai(), NOW + 24 * 3600_000);
    expect(report).toMatchObject({ transcribed: 0, conversations: 0, days: 0 });
  });

  it("a day asked for now is due at once, even before midnight", async () => {
    const { db, user } = await setup();
    await ingestChunk(db, SECRET, user.id, null, meta(prague(5, 11, 50), prague(5, 11, 55)), ogg(1), { nowMs: NOW });
    const api = openai();
    await run(db, user.id, api, NOW);
    expect(await nextWorkAt(db, user.id, NOW)).toBeGreaterThan(NOW); // the conversation is still open
    await requestDaySummary(db, user.id, "2026-12-05");
    expect(await nextWorkAt(db, user.id, NOW)).toBe(NOW);
    await run(db, user.id, api, NOW);
    expect((await getDay(db, user.id, "2026-12-05", NOW))!.status).toBe("done");
    expect(await nextWorkAt(db, user.id, NOW)).toBeNull();
  });
});

describe("object storage", () => {
  it("signs path-style S3 requests, sends bytes (not a stream) and checks the round trip", async () => {
    const objects = new Map<string, Uint8Array>();
    const inputs: unknown[] = [];
    const m = mockFetch(async ({ url, method, headers, body }) => {
      expect(headers.get("authorization")).toMatch(/^AWS4-HMAC-SHA256 Credential=nak_live_test\/\d{8}\/eu-central-1\/s3\/aws4_request/);
      expect(headers.get("x-amz-content-sha256")).toBe("UNSIGNED-PAYLOAD");
      const key = new URL(url).pathname;
      if (method === "PUT") {
        // A byte body goes out with Content-Length; a stream would go out chunked (Neon: 501).
        expect(body).toBeInstanceOf(Uint8Array);
        objects.set(key, body as Uint8Array);
        return new Response(null, { status: 200 });
      }
      if (method === "GET") return objects.has(key) ? new Response(Buffer.from(objects.get(key)!)) : new Response("NoSuchKey", { status: 404 });
      if (method === "DELETE") return new Response(null, { status: 204 });
      return new Response(null, { status: 405 });
    });
    const recording = (async (input: RequestInfo | URL, init?: RequestInit) => {
      inputs.push(input);
      return m.fetch(input, init);
    }) as typeof fetch;
    const store = s3AudioStore(
      { endpoint: "https://br-test.storage.c-2.eu-central-1.aws.neon.tech", region: "eu-central-1", bucket: "pendalt-audio", accessKeyId: "nak_live_test", secretAccessKey: "nsk_live_secret" },
      recording,
    );
    await testAudioStore(store);
    expect(m.calls.map((c) => c.method)).toEqual(["PUT", "GET", "DELETE"]);
    expect(m.calls[0].url).toMatch(/^https:\/\/br-test\.storage\.c-2\.eu-central-1\.aws\.neon\.tech\/pendalt-audio\/pendalt-check\/[0-9a-f-]+\.txt$/);
    expect(m.calls[0].headers.get("content-type")).toBe("text/plain");
    // Never a Request object: Next.js would rebuild it from its body stream.
    expect(inputs.every((i) => typeof i === "string")).toBe(true);
  });
});
