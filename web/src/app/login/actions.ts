"use server";

import { redirect } from "next/navigation";

import type { ActionState } from "@/components/action-form";
import { safeEqual } from "@/lib/crypto";
import { adminPassword, appSecret } from "@/lib/env";
import { endSession, startSession } from "@/lib/session";

export async function login(_prev: ActionState, formData: FormData): Promise<ActionState> {
  let expected: string;
  try {
    expected = adminPassword();
    appSecret();
  } catch (e) {
    return { error: e instanceof Error ? e.message : String(e) };
  }
  const given = String(formData.get("password") ?? "");
  if (!safeEqual(given, expected)) {
    console.warn("login: wrong password");
    await new Promise((r) => setTimeout(r, 1000)); // slows guessing
    return { error: "Wrong password" };
  }
  // The ADMIN_PASSWORD login is the owner. More users would get their own login.
  await startSession("owner");
  redirect("/admin");
}

export async function logout(): Promise<void> {
  await endSession();
  redirect("/login");
}
