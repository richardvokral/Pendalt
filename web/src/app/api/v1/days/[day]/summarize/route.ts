import { deviceOr401, processAfterResponse, serverError } from "@/lib/device-api";
import { requestDaySummary } from "@/lib/processing";
import { DAY_RE } from "@/lib/time";

export const maxDuration = 300;

/** Summarize this day now, without waiting for midnight. 202 {ok}; the app re-fetches the day. */
export async function POST(request: Request, { params }: { params: Promise<{ day: string }> }) {
  const auth = await deviceOr401(request);
  if (auth instanceof Response) return auth;
  const { day } = await params;
  if (!DAY_RE.test(day)) return Response.json({ error: "day must be yyyy-mm-dd" }, { status: 400 });
  try {
    if (!(await requestDaySummary(auth.db, auth.device.userId, day))) return Response.json({ error: "no audio for that day" }, { status: 404 });
    processAfterResponse(auth.device.userId);
    return Response.json({ ok: true }, { status: 202 });
  } catch (e) {
    return serverError("api/v1/days/[day]/summarize", e, auth.device.userId);
  }
}
