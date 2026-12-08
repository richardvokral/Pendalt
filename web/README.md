# Pendalt web: backend and admin

Next.js on **Vercel** with **Neon** Postgres, through Drizzle, for one person
(more later). It covers:

- **Database**: shows which migrations are applied and applies new ones with a button.
- **API keys**: OpenAI, Anthropic and Soniox keys. They are stored encrypted in
  the database, never in env vars.
- **Models**: you choose the transcription model and the summary model, and you
  can change them at any time.
- **Playground**: upload an audio file, transcribe it, then summarize it with any
  model, to compare the providers.
- **Phone sync**: the app uploads its recordings; the server transcribes them,
  groups them into conversations and writes conversation and day summaries.
  **Days** shows them here, and the app shows the same text.
- **Storage**: where the phone's audio is kept (Neon Object Storage, or the
  database until that is set up).

## Environment variables (3)

| Name | What | How |
|---|---|---|
| `DATABASE_URL` | Neon connection string | Set for you by Vercel's Neon integration |
| `ADMIN_PASSWORD` | The admin login password, 12+ characters | You choose it |
| `APP_SECRET` | Signs the login cookie and encrypts the stored API keys, 32+ characters | `openssl rand -base64 48` |

⚠️ If you change `APP_SECRET`, everyone is logged out and the stored API keys
can no longer be read. Enter the keys again on the **API keys** page. Changing
`ADMIN_PASSWORD` only affects new logins.

## Deploy (Vercel + Neon)

1. **Vercel → Add New → Project →** import this GitHub repository.
   - **Root Directory: `web`** (important: the repository also holds the Flutter app).
   - Framework: Next.js (detected). Leave the build settings as they are.
2. In the project, open **Storage → Create Database → Neon** (or connect an
   existing Neon database) and connect it to the project. This sets `DATABASE_URL`.
3. Open **Settings → Environment Variables** and add `ADMIN_PASSWORD` and `APP_SECRET`
   (Production, and Preview if you use preview deployments).
4. **Deployments → Redeploy** so the new variables are used.
5. Open the site, log in, and work through the admin in this order:
   1. **Overview**: every variable should read `set` and the database should show a version.
      Click **Apply migrations**.
   2. **API keys**: paste your keys. **Test** lists the models each key can use.
   3. **Models**: choose the transcription and summary provider and model.
      The defaults are OpenAI `gpt-transcribe` (Czech + English) and OpenAI `gpt-6.2-sol`.
   4. **Playground**: upload a short recording (`.ogg` from the app's
      *Export & check* works) and compare the results.
   5. **Devices**: create a token for the phone and copy the **connection code**
      (`https://<host>#pdt_…`). In the app: **Settings → Add connection code**,
      paste, Save. The app checks it and starts uploading.
   6. Optional, **Storage**: Neon Object Storage for the audio (below). Without
      it the audio is kept in the database, which is fine to start with.

Each push to `main` redeploys. When a push adds a migration, the Overview page
lists it as pending until you click **Apply migrations**.

## Switching models

| Job | Providers | Notes |
|---|---|---|
| Transcription | **OpenAI** (`gpt-transcribe`) | Text and detected languages, with no speaker labels or timestamps. The language list, keywords and a context prompt help with Czech names. |
| | **Soniox** (`stt-async-v6`) | Speaker labels ("Speaker 1: …"), timestamps, and Czech/English switching within a sentence. Keywords go in as context terms. |
| Summary | **OpenAI** (`gpt-6.2-sol`, …) | Responses API. Effort maps to reasoning effort. |
| | **Anthropic** (`claude-sonnet-5-5`, `claude-opus-5-5`, …) | Messages API (streamed). Effort maps to output effort. |

Switching transcription applies to new audio. To compare on audio you already
have: **Days → a day → Transcribe again** redoes that day with the current
settings (its conversations and summaries follow). With Soniox speaker labels,
the numbers start again in each piece of audio (~10 min) and carry no names.

The **Models** page saves the default. On a transcript's page you can summarize
again with any provider or model, and every summary is kept next to the others
so you can compare them. Model names are free text, so a new model only needs
its name typed in, not a deploy. To add a **new provider**, write one file in
`src/providers/transcription/` or `src/providers/summary/` and list it in
`src/providers/registry.ts`.

## Phone sync

**What the phone does** (`app/lib/sync/`): it cuts its recordings into pieces of
up to ~10 minutes at pauses, drops live audio that the pendant's backlog
repeats, and uploads each piece once it is a few minutes old (newest day
first; it checks every 5 minutes while the app runs). Late backlog re-sends
only the pieces around it. It calls the server only with a reason: audio to
upload, the buttons, or the time the server gave as `nextCheckAt`. With
nothing new, the database (billed while awake) stays asleep.

**Device API** (all `Authorization: Bearer pdt_…`):

| Request | What |
|---|---|
| `GET /api/v1/ping` | Checks the token → `{ok, device}` |
| `POST /api/v1/chunks?startMs&endMs&frames&audioMs` | Body: Ogg Opus (`audio/ogg`, ≤ 4 MB). → 201 `{id, status: "new", day, replaced}`, or 200 `exists` for audio the server already has. A chunk replaces every chunk whose times overlap it. |
| `GET /api/v1/days` | `{timezone, days: [{day, title, status, audioMs, conversationCount, chunks: {total, transcribed, pending, failed}, updatedAt, …}], nextCheckAt}`, newest first. `nextCheckAt` (epoch ms or null): when the server next has work. At or before now, it is working (a run starts after this response); later, no call is needed before then without new audio; null, none until there is new audio |
| `GET /api/v1/days/<yyyy-mm-dd>` | The day summary, conversations (summary + transcript pieces) and progress |
| `POST /api/v1/days/<yyyy-mm-dd>/summarize` | Summarize the day now instead of after midnight → 202 |
| `POST /api/v1/logs` | The phone's log lines: `{app?: {build, …}, entries: [{at, level, message, context?}]}` (≤ 500, info/warning/error/debug) → `{stored}` |

**Logs page**: problems and events from the server (failed requests and
processing, with stack and ids) and from the phone (its info, warning and error
lines, sent with every sync), newest first, filterable by source and level.
Kept 30 days. The same rows are in the `logs` table for SQL.

**Processing** runs after these requests return (Vercel `after()`, up to 300 s,
one run per user at a time), when there is something to do: after new audio,
or a day-list request while work is due. What doesn't finish continues on the
next such request: the app comes back 2 minutes later while the server says
it is working, and at `nextCheckAt` for work that waits (a conversation
closing, a retry, midnight). Order: transcribe
new chunks in time order (each with the end of the previous transcript as
context) → group the day into conversations (a pause of 10+ minutes starts a
new one) → summarize conversations that ended → summarize the day after
midnight in your time zone, or when asked. Failures retry with growing waits
(5 tries); **Days → Retry failed** starts them over.

**Settings** (Models page, "Days and conversations"): time zone (default
Europe/Prague), the pause that splits conversations, and the instructions for
conversation and day summaries. Changing the time zone or the pause rebuilds
the days. Summaries use the summary provider and model chosen above.

**Storage page**: Neon Console → your project → Object Storage → create a
bucket and an access key, then enter the endpoint, region, bucket and key
here. **Save** first writes, reads and deletes a test object, and only saves
working settings. New audio then goes to the bucket; audio already in the
database stays there and is still read from there.

## Limits of this version

- **Upload size**: Vercel accepts request bodies up to 4.5 MB, so the playground
  takes files up to 4.3 MB (roughly half an hour of the pendant's audio). The
  phone's pieces are ~1.4 MB at most, so they never hit it.
- **Duration**: playground transcription runs inside the request (`maxDuration`
  300 s). Phone audio is processed in the background in pieces.
- **No cron**: processing moves when the phone calls (or someone opens Days and
  clicks *Process now*). The phone calls at the times the server gives, so a
  day's summary is written soon after midnight, without a call every few
  minutes.
- **One user**: login is the single `ADMIN_PASSWORD`. Every table has a `user_id`
  and the session stores who is logged in, so adding more users later needs a
  login with a user name or email and a password hash (the `users` table already has
  those columns), not a data migration. A partial unique index allows only one
  `owner`.

## Development

```bash
cd web
npm install
cp .env.example .env.local      # then fill in the three variables
npm run dev                     # http://localhost:3000
npm test                        # vitest: in-memory Postgres (PGlite) + mocked provider APIs
npm run lint && npm run typecheck
```

**Changing the schema** (`src/db/schema.ts`):

```bash
npm run db:generate   # drizzle-kit writes drizzle/NNNN_*.sql, then it is bundled into src/db/migrations.generated.ts
```

Commit both. CI fails if the schema and the migrations disagree. Migrations
are bundled into the code so that the deployed app can apply them without reading
files. They are recorded in drizzle's own `drizzle.__drizzle_migrations` table,
with the same hashes, so `drizzle-kit migrate` and the admin button agree.

The tests make no network calls and need no keys or database. CI
(`.github/workflows/web.yml`) runs lint, types, tests, the migration check and
`next build` on every push that touches `web/`.

## Layout

```
src/
├── app/
│   ├── login/            # password form (server action)
│   ├── admin/            # Overview, API keys, Models, Days, Storage, Playground, Devices, Logs
│   └── api/v1/           # device API: ping, chunks, days, days/[day], days/[day]/summarize
├── db/                   # Drizzle schema, Neon client, bundled migrations + migrator
├── lib/                  # env, crypto, session, users, keys, settings, devices, records, pipeline,
│                         # chunks (upload), audio-store, processing, days (shared views), time
└── providers/            # transcription/{openai,soniox}, summary/{openai,anthropic}, registry
```
