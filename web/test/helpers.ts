import { PGlite } from "@electric-sql/pglite";
import { drizzle } from "drizzle-orm/pglite";

import { migrations } from "@/db/migrations.generated";
import { appliedRowsQuery, applyMigrations, type AppliedRow, type MigrationExecutor } from "@/db/migrator";
import * as schema from "@/db/schema";
import type { Db } from "@/db/types";

export function pgliteExecutor(pg: PGlite): MigrationExecutor {
  return {
    exec: async (s) => {
      await pg.exec(s);
    },
    appliedRows: async () => (await pg.query<AppliedRow>(appliedRowsQuery)).rows,
    transaction: async (statements) => {
      await pg.transaction(async (tx) => {
        for (const s of statements) await tx.exec(s);
      });
    },
  };
}

/** A fresh in-memory Postgres with all migrations applied. */
export async function migratedDb(): Promise<{ pg: PGlite; db: Db }> {
  const pg = new PGlite();
  await applyMigrations(pgliteExecutor(pg), migrations);
  return { pg, db: drizzle(pg, { schema }) as unknown as Db };
}

export const SECRET = "test-secret-that-is-long-enough-0123456789";

type Call = { url: string; method: string; headers: Headers; body: unknown };

/** A fetch that answers with [handler] and records every call (multipart and JSON bodies parsed). */
export function mockFetch(handler: (call: Call) => Response | Promise<Response>) {
  const calls: Call[] = [];
  const f = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    // The OpenAI SDK probes FormData support with fetch("data:,"); not an API call.
    if (url.startsWith("data:")) return fetch(input, init);
    const headers = new Headers(init?.headers ?? (input instanceof Request ? input.headers : undefined));
    const type = headers.get("content-type") ?? "";
    let body: unknown = init?.body ?? null;
    if (body instanceof FormData) {
      // as is
    } else if (body && type.includes("multipart/form-data")) {
      body = await new Response(body as BodyInit, { headers: { "content-type": type } }).formData();
    } else if (body && type.includes("json")) {
      body = JSON.parse(typeof body === "string" ? body : await new Response(body as BodyInit).text());
    }
    const method = init?.method ?? (input instanceof Request ? input.method : "GET");
    const call = { url, method: method.toUpperCase(), headers, body };
    calls.push(call);
    return handler(call);
  }) as typeof fetch;
  return { fetch: f, calls };
}

export const json = (data: unknown, status = 200) =>
  new Response(JSON.stringify(data), { status, headers: { "content-type": "application/json" } });
