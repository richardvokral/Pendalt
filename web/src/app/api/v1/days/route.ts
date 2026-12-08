import { listDays } from "@/lib/days";
import { deviceOr401, processAfterResponse, serverError } from "@/lib/device-api";
import { nextWorkAt } from "@/lib/processing";

export const maxDuration = 300;

/**
 * All days with audio, newest first: {timezone, days: [{day, title, status, …, updatedAt}], nextCheckAt}.
 * nextCheckAt (epoch ms, or null): when the server next has work. At or before now, a
 * processing run starts after this response; later, the phone need not call before
 * then unless it has new audio; null, not until it has new audio.
 */
export async function GET(request: Request) {
  const auth = await deviceOr401(request);
  if (auth instanceof Response) return auth;
  try {
    const nowMs = Date.now();
    const result = await listDays(auth.db, auth.device.userId, nowMs);
    const nextCheckAt = await nextWorkAt(auth.db, auth.device.userId, nowMs);
    if (nextCheckAt !== null && nextCheckAt <= nowMs) processAfterResponse(auth.device.userId);
    return Response.json({ ...result, nextCheckAt });
  } catch (e) {
    return serverError("api/v1/days", e, auth.device.userId);
  }
}
