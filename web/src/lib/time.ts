// Local dates and clock times in the user's time zone (IANA name, e.g. Europe/Prague).

const dayFormats = new Map<string, Intl.DateTimeFormat>();
const clockFormats = new Map<string, Intl.DateTimeFormat>();

function cached(map: Map<string, Intl.DateTimeFormat>, tz: string, make: () => Intl.DateTimeFormat) {
  let f = map.get(tz);
  if (!f) map.set(tz, (f = make()));
  return f;
}

/** yyyy-mm-dd of [ms] in [tz]. */
export function dayKey(ms: number, tz: string): string {
  const f = cached(dayFormats, tz, () => new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit" }));
  return f.format(new Date(ms));
}

/** HH:MM (24 h) of [ms] in [tz]. */
export function clock(ms: number, tz: string): string {
  const f = cached(clockFormats, tz, () => new Intl.DateTimeFormat("en-GB", { timeZone: tz, hour: "2-digit", minute: "2-digit", hourCycle: "h23" }));
  return f.format(new Date(ms));
}

/** The midnight that ends [day] (yyyy-mm-dd) in [tz]: the first epoch ms whose [dayKey] is later. */
export function dayEndMs(day: string, tz: string): number {
  const [y, m, d] = day.split("-").map(Number);
  const MIN = 60_000;
  // Local midnight lies within ±14 h of UTC midnight; search a minute-wide boundary around it.
  const utcMidnight = Date.UTC(y, m - 1, d + 1);
  let lo = Math.floor((utcMidnight - 15 * 3_600_000) / MIN); // still [day]
  let hi = Math.ceil((utcMidnight + 15 * 3_600_000) / MIN); // after it
  while (hi - lo > 1) {
    const mid = Math.floor((lo + hi) / 2);
    if (dayKey(mid * MIN, tz) > day) hi = mid;
    else lo = mid;
  }
  return hi * MIN;
}

export const DAY_RE = /^\d{4}-\d{2}-\d{2}$/;
