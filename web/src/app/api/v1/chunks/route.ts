import { BadChunk, ingestChunk, MAX_CHUNK_BYTES } from "@/lib/chunks";
import { deviceOr401, processAfterResponse, serverError } from "@/lib/device-api";
import { appSecret } from "@/lib/env";

/** Processing runs after the response, within this function's time. */
export const maxDuration = 300;

/**
 * The phone uploads one chunk: body = Ogg Opus bytes (Content-Type: audio/ogg),
 * query = startMs, endMs, frames, audioMs (epoch ms / counts).
 * 201 {id, status: "new", day, replaced} or 200 {…, status: "exists"} for a retried upload.
 */
export async function POST(request: Request) {
  const auth = await deviceOr401(request);
  if (auth instanceof Response) return auth;
  const { db, device } = auth;
  const length = Number(request.headers.get("content-length") ?? 0);
  if (length > MAX_CHUNK_BYTES) return Response.json({ error: `the audio is larger than ${MAX_CHUNK_BYTES} bytes` }, { status: 413 });
  const q = new URL(request.url).searchParams;
  const meta = {
    startMs: Number(q.get("startMs")),
    endMs: Number(q.get("endMs")),
    frames: Number(q.get("frames")),
    audioMs: Number(q.get("audioMs")),
  };
  try {
    const bytes = new Uint8Array(await request.arrayBuffer());
    const result = await ingestChunk(db, appSecret(), device.userId, device.tokenId, meta, bytes);
    // A retried upload brings nothing new; its first upload started the work.
    if (result.status === "new") processAfterResponse(device.userId);
    return Response.json(result, { status: result.status === "new" ? 201 : 200 });
  } catch (e) {
    if (e instanceof BadChunk) return Response.json({ error: e.message }, { status: 400 });
    return serverError("api/v1/chunks", e, device.userId);
  }
}
