import { neonConfig } from "@neondatabase/serverless";
import { afterEach, describe, expect, it, vi } from "vitest";

import { neonMigrationExecutor } from "@/db";
import { json, mockFetch } from "./helpers";

// The admin page's "Apply migrations" runs on Neon's HTTP driver, which PGlite can't
// stand in for: check the wire shape instead (one POST /sql carrying every statement).
describe("Neon migration executor", () => {
  afterEach(() => {
    neonConfig.fetchFunction = undefined;
    vi.unstubAllEnvs();
  });

  it("sends a migration's statements as one transaction request", async () => {
    vi.stubEnv("DATABASE_URL", "postgresql://u:p@ep-test-123.eu-central-1.aws.neon.tech/db?sslmode=require");
    const result = { command: "CREATE", rowCount: 0, rows: [], fields: [], rowAsArray: true };
    // The driver posts JSON without a content-type header, so the body arrives as a string.
    const m = mockFetch(({ body }) => {
      const queries = (JSON.parse(body as string) as { queries?: unknown[] }).queries;
      return json(queries ? { results: queries.map(() => result) } : result);
    });
    neonConfig.fetchFunction = m.fetch;

    await neonMigrationExecutor().transaction(["create table a (id int)", "insert into b values (1)"]);

    expect(m.calls).toHaveLength(1);
    expect(m.calls[0].method).toBe("POST");
    expect(m.calls[0].url).toMatch(/^https:\/\/api\..*neon\.tech\/sql$/);
    expect(m.calls[0].headers.get("neon-connection-string")).toContain("ep-test-123");
    expect(JSON.parse(m.calls[0].body as string)).toEqual({
      queries: [
        { query: "create table a (id int)", params: [] },
        { query: "insert into b values (1)", params: [] },
      ],
    });
  });
});
