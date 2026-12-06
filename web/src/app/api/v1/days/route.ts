import { listDays } from "@/lib/days";
import { deviceOr401, processAfterResponse, serverError } from "@/lib/device-api";

export const maxDuration = 300;

/** All days with audio, newest first: {timezone, days: [{day, title, status, …, updatedAt}]}. */
export async function GET(request: Request) {
  const auth = await deviceOr401(request);
  if (auth instanceof Response) return auth;
  try {
    const result = await listDays(auth.db, auth.device.userId);
    processAfterResponse(auth.device.userId);
    return Response.json(result);
  } catch (e) {
    return serverError("api/v1/days", e, auth.device.userId);
  }
}
