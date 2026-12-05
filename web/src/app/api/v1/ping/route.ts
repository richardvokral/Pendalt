import { getDb } from "@/db";
import { authenticateDevice } from "@/lib/devices";

/** For the phone app: checks a device token. `Authorization: Bearer pdt_…` → 200 {ok, device} or 401. */
export async function GET(request: Request) {
  const authorization = request.headers.get("authorization");
  if (!authorization) return Response.json({ ok: false, error: "missing Authorization: Bearer token" }, { status: 401 });
  try {
    const who = await authenticateDevice(getDb(), authorization);
    if (!who) return Response.json({ ok: false, error: "invalid or revoked token" }, { status: 401 });
    return Response.json({ ok: true, device: who.name });
  } catch (e) {
    console.error("api/v1/ping failed:", e);
    return Response.json({ ok: false, error: "server error" }, { status: 500 });
  }
}
