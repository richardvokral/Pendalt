import { eq } from "drizzle-orm";

import type { Db } from "@/db/types";
import { users } from "@/db/schema";

export type AppUser = { id: string; name: string; role: string };

/**
 * The database user behind a session. The ADMIN_PASSWORD login is the
 * 'owner'; its row is created on first use. Later users would log in with
 * their own password and carry their id in the session.
 */
export async function userForSession(db: Db, sub: string): Promise<AppUser | null> {
  if (sub === "owner") return ensureOwner(db);
  const [u] = await db.select().from(users).where(eq(users.id, sub)).limit(1);
  return u ? { id: u.id, name: u.name, role: u.role } : null;
}

export async function ensureOwner(db: Db): Promise<AppUser> {
  const find = async () => (await db.select().from(users).where(eq(users.role, "owner")).limit(1))[0];
  let owner = await find();
  if (!owner) {
    await db.insert(users).values({ name: "Owner", role: "owner" }).onConflictDoNothing();
    owner = await find();
  }
  if (!owner) throw new Error("could not create the owner user");
  return { id: owner.id, name: owner.name, role: owner.role };
}
