import { getDay } from "@/lib/days";
import { deviceOr401, serverError } from "@/lib/device-api";
import { DAY_RE } from "@/lib/time";

/** One day: its summary, conversations (summaries + transcript pieces) and progress. */
export async function GET(request: Request, { params }: { params: Promise<{ day: string }> }) {
  const auth = await deviceOr401(request);
  if (auth instanceof Response) return auth;
  const { day } = await params;
  if (!DAY_RE.test(day)) return Response.json({ error: "day must be yyyy-mm-dd" }, { status: 400 });
  try {
    const detail = await getDay(auth.db, auth.device.userId, day);
    if (!detail) return Response.json({ error: "no audio for that day" }, { status: 404 });
    return Response.json(detail);
  } catch (e) {
    return serverError("api/v1/days/[day]", e, auth.device.userId);
  }
}
