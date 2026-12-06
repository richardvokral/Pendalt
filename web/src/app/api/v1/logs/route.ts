import { deviceOr401, serverError } from "@/lib/device-api";
import { BadLogs, ingestAppLogs } from "@/lib/logs";

const MAX_BODY_BYTES = 1_000_000;

/**
 * The phone sends its log lines (info and above):
 * {app?: {build, …}, entries: [{at: epoch ms, level: "info"|"warning"|"error"|"debug", message, context?}]}
 * (at most 500). 200 {stored}. Entries go to the logs table (admin → Logs) and
 * are kept for 30 days.
 */
export async function POST(request: Request) {
  const auth = await deviceOr401(request);
  if (auth instanceof Response) return auth;
  const { db, device } = auth;
  if (Number(request.headers.get("content-length") ?? 0) > MAX_BODY_BYTES) {
    return Response.json({ error: `the batch is larger than ${MAX_BODY_BYTES} bytes` }, { status: 413 });
  }
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return Response.json({ error: "the body is not JSON" }, { status: 400 });
  }
  try {
    const stored = await ingestAppLogs(db, device.userId, device.tokenId, body);
    return Response.json({ stored });
  } catch (e) {
    if (e instanceof BadLogs) return Response.json({ error: e.message }, { status: 400 });
    return serverError("api/v1/logs", e, device.userId);
  }
}
