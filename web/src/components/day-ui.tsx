import type { ChunkProgress, ConversationStatus, DayStatus } from "@/lib/days";

const DAY_LABELS: Record<DayStatus, string> = {
  transcribing: "transcribing",
  summarizing: "summarizing",
  collecting: "day summary after midnight",
  done: "done",
  failed: "failed",
};

const CONV_LABELS: Record<ConversationStatus, string> = {
  transcribing: "transcribing",
  open: "may continue",
  summarizing: "summarizing",
  done: "done",
  empty: "no speech",
  failed: "failed",
};

const cls = (s: string) => (s === "done" ? "pill ok" : s === "failed" ? "pill bad" : "pill wait");

/** While transcribing: how far, e.g. "transcribing 40 %". */
export function dayStatusLabel(status: DayStatus, chunks?: ChunkProgress): string {
  if (status === "transcribing" && chunks && chunks.total > 0) {
    return `${DAY_LABELS[status]} ${Math.floor((100 * chunks.transcribed) / chunks.total)} %`;
  }
  return DAY_LABELS[status];
}

export const DayStatusPill = ({ status, chunks }: { status: DayStatus; chunks?: ChunkProgress }) => (
  <span className={cls(status)}>{dayStatusLabel(status, chunks)}</span>
);
export const ConversationStatusPill = ({ status }: { status: ConversationStatus }) => (
  <span className={cls(status)}>{CONV_LABELS[status]}</span>
);

export function duration(ms: number): string {
  const min = Math.round(ms / 60_000);
  return min < 60 ? `${min} min` : `${Math.floor(min / 60)} h ${min % 60} min`;
}
